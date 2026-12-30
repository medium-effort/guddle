"""CPU tests for the C++ front end's C++20 requires/concepts syntax.

Preprocesses cxx/tests_cxx20/*.cpp with cl /std:c++20 /EP, translates with
build/front.cpu.exe, builds with gpu2exe, and compares output with cl /std:c++20.

    python cxx/test_cxx20.py
    python cxx/test_cxx20.py --cpu --order 1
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
WORK = BUILD / "cxx20"
TESTS = HERE / "tests_cxx20"
sys.path.insert(0, str(ROOT / "scripts"))
import toolchain_paths


def msvc_env():
    vswhere = Path(os.environ["ProgramFiles(x86)"]) / "Microsoft Visual Studio/Installer/vswhere.exe"
    vs = subprocess.run([vswhere, "-latest", "-products", "*", "-property", "installationPath"],
                        capture_output=True, text=True, timeout=30).stdout.strip()
    out = subprocess.run(f'"{vs}\\VC\\Auxiliary\\Build\\vcvars64.bat" >nul 2>&1 && set',
                         shell=True, capture_output=True, text=True, timeout=30).stdout
    return dict(l.split("=", 1) for l in out.splitlines() if "=" in l)


def run(cmd, env=None, timeout=45):
    try:
        p = subprocess.run([str(c) for c in cmd], cwd=WORK, env=env, capture_output=True, timeout=timeout)
        return p.returncode, p.stdout.replace(b"\r\n", b"\n"), p.stderr.replace(b"\r\n", b"\n")
    except subprocess.TimeoutExpired:
        return -1, b"", f"no result after {timeout} s".encode()


def reference(src, env):
    key = WORK / f"{src.stem}.{hashlib.sha1(src.read_bytes()).hexdigest()[:12]}.ref"
    if not key.exists():
        exe = WORK / f"{src.stem}.ref.exe"
        exe.unlink(missing_ok=True)
        code, out, err = run(["cl", "/nologo", "/std:c++20", "/EHsc", "/w", "/Od", src,
                              f"/Fo{src.stem}.ref.obj", f"/Fe{exe.name}"], env)
        if exe.exists():
            rc, sout, serr = run([exe])
            key.write_bytes(b"ok\n" + b"%d\n" % rc + sout)
        else:
            key.write_bytes(b"rejected\n" + out + err)
    head, _, rest = key.read_bytes().partition(b"\n")
    return rest.decode("utf-8", "replace") if head == b"ok" else None


def ours(src, front, flags, env):
    name = src.stem + (f".order{flags[-1]}" if "--order" in flags else "")
    pre, c, exe = WORK / f"{name}.i", WORK / f"{name}.c", WORK / f"{name}.exe"
    for p in (c, exe):
        p.unlink(missing_ok=True)
    code, out, err = run(["cl", "/nologo", "/std:c++20", "/D_HAS_EXCEPTIONS=0", "/E", src], env)
    pre.write_bytes(out)
    code, out, err = run([front, *flags, pre, c])
    if code or not c.exists():
        return None, (out + err).decode("utf-8", "replace").strip()[:300]
    code, out, err = run([toolchain_paths.exe_path(BUILD), c, "-o", exe, "-llibcpmt"], env)
    if not exe.exists():
        return None, "gpu2exe: " + (out + err).decode("utf-8", "replace").strip()[:300]
    rc, sout, serr = run([exe])
    return "%d\n%s" % (rc, sout.decode("utf-8", "replace")), (out + err).decode("utf-8", "replace").strip()[:200]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("names", nargs="*")
    ap.add_argument("--cpu", action="store_true")
    ap.add_argument("--order", default="0", choices=["0", "1", "2"])
    a = ap.parse_args()
    flags = (["--cpu"] if a.cpu else []) + (["--order", a.order] if a.order != "0" else [])
    WORK.mkdir(parents=True, exist_ok=True)
    front = BUILD / "front.cpu.exe" if a.cpu else BUILD / "front.exe"
    if not front.exists():
        print("missing " + front.name + "; run cxx\\build.ps1 -HostOnly first" if a.cpu else "missing " + front.name, file=sys.stderr)
        return 2
    print(f"testing {front.name} (C++20)")
    tests = [t for t in sorted(TESTS.glob("*.cpp")) if not a.names or any(n in t.stem for n in a.names)]
    if not tests:
        print("no C++20 tests found", file=sys.stderr)
        return 2
    env = msvc_env()
    os.environ["PATH"] = env.get("Path", env.get("PATH", ""))
    with cf.ThreadPoolExecutor(4) as pool:
        refs = {t: pool.submit(reference, t, env) for t in tests}
        mine = {t: pool.submit(ours, t, front, flags, env) for t in tests}
    bad = 0
    for t in tests:
        want, (got, info) = refs[t].result(), mine[t].result()
        ok = want is not None and want == got
        bad += not ok
        print(("ok    " if ok else "FAIL  ") + t.stem + ("" if ok else ": " + info))
        if not ok and got is not None:
            print(f"  cl:   {want!r:.200}\n  ours: {got!r:.200}")
    print(f"{len(tests) - bad} of {len(tests)} passed")
    return bad > 0


if __name__ == "__main__":
    sys.exit(main())
