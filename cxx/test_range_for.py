"""CPU-only frontend regression tests for range-for, out-of-class member templates,
pointer-returning declarators, function template arguments, explicit member pointer
casts, and explicit copy constructors in synthesized copies.

Preprocesses cxx/tests_range_for/*.cpp with cl /std:c++20 /EP, runs
build/front.cpu.exe --all, and checks that each TU produces non-empty C.

    python cxx/test_range_for.py
"""
import argparse
import os
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
BUILD = HERE.parent / "build"
WORK = BUILD / "range_for_work"
TESTS = HERE / "tests_range_for"


def msvc_env():
    vswhere = Path(os.environ["ProgramFiles(x86)"]) / "Microsoft Visual Studio/Installer/vswhere.exe"
    vs = subprocess.run([vswhere, "-latest", "-products", "*", "-property", "installationPath"],
                        capture_output=True, text=True, timeout=30).stdout.strip()
    out = subprocess.run(f'"{vs}\\VC\\Auxiliary\\Build\\vcvars64.bat" >nul 2>&1 && set',
                         shell=True, capture_output=True, text=True, timeout=30).stdout
    return dict(l.split("=", 1) for l in out.splitlines() if "=" in l)


def run(cmd, cwd, env=None, timeout=45):
    try:
        p = subprocess.run([str(c) for c in cmd], cwd=cwd, env=env, capture_output=True, timeout=timeout)
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired:
        return -1, b"", f"timed out after {timeout} s".encode()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("names", nargs="*")
    a = ap.parse_args()
    front = BUILD / "front.cpu.exe"
    if not front.exists():
        print("missing build/front.cpu.exe; run cxx\\build.ps1 -HostOnly first", file=sys.stderr)
        return 2
    WORK.mkdir(parents=True, exist_ok=True)
    env = msvc_env()
    os.environ["PATH"] = env.get("Path", env.get("PATH", "")) + os.pathsep + os.environ.get("PATH", "")
    tests = [t for t in sorted(TESTS.glob("*.cpp")) if not a.names or any(n in t.stem for n in a.names)]
    if not tests:
        print("no regression tests found", file=sys.stderr)
        return 2
    bad = 0
    for test in tests:
        pre, c = WORK / (test.stem + ".i"), WORK / (test.stem + ".c")
        for p in (pre, c):
            p.unlink(missing_ok=True)
        code, out, err = run(["cl", "/nologo", "/std:c++20", "/D_HAS_EXCEPTIONS=0", "/EP", test], WORK, env, timeout=60)
        info = err.decode("utf-8", "replace").strip()[:300]
        ok = code == 0 and bool(out)
        if ok:
            pre.write_bytes(out)
            code, out, err = run([front, "--all", pre, c], WORK, env)
            info = (err or out).decode("utf-8", "replace").strip()[:300]
            ok = code == 0 and c.exists() and c.stat().st_size > 0
            if not ok:
                info = f"front exit {code}: {info}" if code != 0 else "empty C output"
        print(("ok    " if ok else "FAIL  ") + test.stem + ("" if ok else ": " + info))
        bad += not ok
        for p in (pre, c):
            p.unlink(missing_ok=True)
    print(f"{len(tests) - bad} of {len(tests)} passed")
    return bad > 0


if __name__ == "__main__":
    sys.exit(main())
