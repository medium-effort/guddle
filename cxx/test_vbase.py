"""Tests virtual base classes and diamond inheritance: C++ -> C -> .exe, compared with MSVC cl.

    python cxx/test_vbase.py                 all virtual base tests

Uses build/front.cpu.exe --cpu --all and build/gpu2exe.exe.
"""
import argparse
import concurrent.futures as cf
import hashlib
import os
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
BUILD = ROOT / "build"
WORK = BUILD / "vbase"
sys.path.insert(0, str(ROOT / "scripts"))
import toolchain_paths


def msvc_env():
    vswhere = Path(os.environ["ProgramFiles(x86)"]) / "Microsoft Visual Studio/Installer/vswhere.exe"
    vs = subprocess.run([vswhere, "-latest", "-products", "*", "-property", "installationPath"],
                        capture_output=True, text=True).stdout.strip()
    out = subprocess.run(f'"{vs}\\VC\\Auxiliary\\Build\\vcvars64.bat" >nul 2>&1 && set',
                         shell=True, capture_output=True, text=True).stdout
    return dict(l.split("=", 1) for l in out.splitlines() if "=" in l)


def run(cmd, env=None, timeout=60):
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
    if head == "ok " + h:
        return rest
    exe = WORK / f"{src.stem}.ref.exe"
    exe.unlink(missing_ok=True)
    code, log = run(["cl", "/nologo", "/std:c++17", "/EHsc", "/w", "/Od", src, f"/Fo{src.stem}.ref.obj", f"/Fe{exe.name}"], env, 60)
    if not exe.exists():
        return None
    rc, out = run([exe], env, 30)
    text = f"ok {h}\n%d\n%s" % (rc, out)
    key.write_text(text, encoding="utf-8")
    return "%d\n%s" % (rc, out)


def ours(src, env):
    front = BUILD / "front.cpu.exe"
    gpu2exe = toolchain_paths.exe_path(BUILD)
    pre = WORK / f"{src.stem}.i"
    c = WORK / f"{src.stem}.c"
    exe = WORK / f"{src.stem}.exe"
    c.unlink(missing_ok=True)
    exe.unlink(missing_ok=True)
    p = subprocess.run(["cl", "/nologo", "/std:c++17", "/D_HAS_EXCEPTIONS=0", "/EP", str(src)],
                       cwd=WORK, env=env, capture_output=True, timeout=60)
    if p.returncode != 0 or not p.stdout:
        return None, "cl /EP failed: " + p.stderr.decode("utf-8", "replace")[:200]
    pre.write_bytes(p.stdout)
    code, log = run([front, "--cpu", "--all", pre, c], env, 45)
    if code != 0 or not c.exists():
        return None, "front failed (%d): %s" % (code, log.strip()[:300])
    code, log = run([gpu2exe, c, "-o", exe, "-llibcpmt"], env, 45)
    if code != 0 or not exe.exists():
        return None, "gpu2exe failed (%d): %s" % (code, log.strip()[:300])
    rc, out = run([exe], env, 30)
    return "%d\n%s" % (rc, out), ""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("names", nargs="*")
    a = ap.parse_args()
    for f in (BUILD / "front.cpu.exe", toolchain_paths.exe_path(BUILD)):
        if not f.exists():
            print("missing %s" % f, file=sys.stderr)
            return 2
    WORK.mkdir(parents=True, exist_ok=True)
    env = msvc_env()
    os.environ["PATH"] = env.get("Path", env.get("PATH", ""))
    tests = sorted((HERE / "tests_vbase").glob("*.cpp"))
    if a.names:
        tests = [t for t in tests if any(n in t.stem for n in a.names)]
    print("testing virtual base classes (%d tests)" % len(tests))
    passed = 0
    with cf.ThreadPoolExecutor(2) as pool:
        mine = {t: pool.submit(ours, t, env) for t in tests}
        refs = {t: reference(t, env) for t in tests}
    for t in tests:
        want = refs[t]
        got, info = mine[t].result()
        ok = want is not None and want == got
        passed += ok
        print(("ok    " if ok else "FAIL  ") + t.stem + ("" if ok else ": " + info[:300]))
        if not ok and got is not None and want is not None:
            print("  want:", want[:200].replace("\n", " | "))
            print("  got :", got[:200].replace("\n", " | "))
    print("%d of %d passed" % (passed, len(tests)))
    return 0 if passed == len(tests) else 1


if __name__ == "__main__":
    sys.exit(main())
