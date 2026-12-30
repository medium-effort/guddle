"""Direct C++ IR pipeline tests: C++ -> IrOp bundle -> GPU optimize/lower -> COFF -> .exe, compared with MSVC.

    python cxx/test_ir.py                     focused default subset
    python cxx/test_ir.py a_overload b_class  tests whose stem matches
    python cxx/test_ir.py --all               all non-x_ tests (experimental)

Uses build/front.cpu.exe --ir-bundle and build/gpu2exe.exe --from-ir. No C text is emitted.
"""
import argparse
import concurrent.futures as cf
import ctypes
import hashlib
import os
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
BUILD = ROOT / "build"
WORK = BUILD / "cxx_ir"
sys.path.insert(0, str(ROOT / "scripts"))
import gpu_guard
import toolchain_paths
DEFAULT_TESTS = ["a_overload", "b_class", "c_raii", "e_template", "f_smart", "g_gen20", "u_arrays", "zb_win_abi"]


def msvc_env():
    vswhere = Path(os.environ["ProgramFiles(x86)"]) / "Microsoft Visual Studio/Installer/vswhere.exe"
    vs = subprocess.run([vswhere, "-latest", "-products", "*", "-property", "installationPath"],
                        capture_output=True, text=True).stdout.strip()
    out = subprocess.run(f'"{vs}\\VC\\Auxiliary\\Build\\vcvars64.bat" >nul 2>&1 && set',
                         shell=True, capture_output=True, text=True).stdout
    return dict(l.split("=", 1) for l in out.splitlines() if "=" in l)


def run(cmd, env=None, timeout=45):
    try:
        p = subprocess.run([str(c) for c in cmd], cwd=WORK, env=env, capture_output=True, timeout=timeout)
        return p.returncode, (p.stdout + p.stderr).replace(b"\r\n", b"\n").decode("utf-8", "replace")
    except subprocess.TimeoutExpired:
        return -1, f"no result after {timeout} s"


def reference(src, env):
    key = WORK / f"{src.stem}.ref"
    h = hashlib.sha1(src.read_bytes()).hexdigest()[:12]
    cached = key.read_text(encoding="utf-8") if key.exists() else ""
    head, _, rest = cached.partition("\n")
    if head == "ok " + h or head == "rejected " + h:
        return rest if head.startswith("ok") else None
    exe = WORK / f"{src.stem}.ref.exe"
    exe.unlink(missing_ok=True)
    code, log = run(["cl", "/nologo", "/std:c++17", "/EHsc", "/w", "/Od", src, f"/Fo{src.stem}.ref.obj", f"/Fe{exe.name}"], env, 60)
    if exe.exists():
        rc, out = run([exe], env, 30)
        text = f"ok {h}\n%d\n%s" % (rc, out)
        key.write_text(text, encoding="utf-8")
        return "%d\n%s" % (rc, out)
    text = f"rejected {h}\n{log}"
    key.write_text(text, encoding="utf-8")
    return None


def ours(src, env):
    front = BUILD / "front.cpu.exe"
    gpu2exe = toolchain_paths.exe_path(BUILD)
    for suffix in (".i", ".gxir", ".ir.exe", ".ir.obj"):
        (WORK / f"{src.stem}{suffix}").unlink(missing_ok=True)
    pre = WORK / f"{src.stem}.i"
    bundle = WORK / f"{src.stem}.gxir"
    exe = WORK / f"{src.stem}.ir.exe"
    obj = WORK / f"{src.stem}.ir.obj"
    p = subprocess.run(["cl", "/nologo", "/std:c++17", "/D_HAS_EXCEPTIONS=0", "/EP", str(src)],
                       cwd=WORK, env=env, capture_output=True, timeout=60)
    if p.returncode != 0 or not p.stdout:
        return None, "cl /EP failed: " + p.stderr.decode("utf-8", "replace")[:200], None
    pre.write_bytes(p.stdout)
    code, log = run([front, "--cpu", "--ir-bundle", bundle, pre], env, 45)
    if code != 0 or not bundle.exists():
        return None, "front --ir-bundle failed (%d): %s" % (code, log.strip()[:240]), None
    code, log = run([gpu2exe, "-c", "--from-ir", bundle, "-o", obj], env, 45)
    oinfo = None
    if code == 0 and obj.exists() and obj.stat().st_size >= 20 and obj.read_bytes()[:2] == b"\x64\x86":
        oinfo = obj.stat().st_size
    else:
        return None, "gpu2exe --from-ir -c failed (%d): %s" % (code, log.strip()[:240]), None
    code, log = run([gpu2exe, "--from-ir", bundle, "-o", exe, "-llibcpmt"], env, 45)
    if code != 0 or not exe.exists():
        return None, "gpu2exe --from-ir link failed (%d): %s" % (code, log.strip()[:240]), oinfo
    rc, out = run([exe], env, 30)
    return "%d\n%s" % (rc, out), log.strip(), oinfo


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("names", nargs="*")
    ap.add_argument("--all", action="store_true", help="run every non-x_ test (experimental)")
    ap.add_argument("--no-global-guard", action="store_true", help="skip the machine-wide GPU guard mutex")
    a = ap.parse_args()
    for f in (BUILD / "front.cpu.exe", toolchain_paths.exe_path(BUILD)):
        if not f.exists():
            print("missing %s" % f, file=sys.stderr)
            return 2
    WORK.mkdir(parents=True, exist_ok=True)
    if os.name == "nt":
        ctypes.windll.kernel32.SetErrorMode(0x0001 | 0x0002)  # no crash dialog for failing test exes
    env = msvc_env()
    os.environ["PATH"] = env.get("Path", env.get("PATH", ""))
    tests = [t for t in sorted((HERE / "tests").glob("*.cpp")) if not t.stem.startswith("x_")]
    if a.names:
        tests = [t for t in tests if any(n in t.stem for n in a.names)]
    elif not a.all:
        tests = [t for t in tests if t.stem in DEFAULT_TESTS]
    print("testing direct C++ IR pipeline (%d tests)" % len(tests))
    passed = 0
    with gpu_guard.acquire("gpu", workspace=ROOT, no_global_guard=a.no_global_guard, label="cxx/test_ir.py"):
        with cf.ThreadPoolExecutor(1) as pool:
            ours_res = {t: pool.submit(ours, t, env) for t in tests}
            refs = {t: reference(t, env) for t in tests}
    for t in tests:
        want = refs[t]
        got, info, objsz = ours_res[t].result()
        ok = want is not None and want == got
        passed += ok
        extra = "" if objsz is None else " obj=%d" % objsz
        print(("ok    " if ok else "FAIL  ") + t.stem + extra + ("" if ok else ": " + str(info)[:300]))
    print("%d of %d passed" % (passed, len(tests)))
    return 0 if passed == len(tests) else 1


if __name__ == "__main__":
    sys.exit(main())
