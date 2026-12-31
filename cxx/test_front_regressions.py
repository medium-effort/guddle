"""CPU-only front-end regression tests for large vtables and conversion/template SFINAE.

    python cxx/test_front_regressions.py
    python cxx/test_front_regressions.py virtual slots

Each fixture in tests_front is preprocessed with cl /EP, translated by build/front.cpu.exe
to C, and checked for success. No GPU backend or gpu2exe.exe run is required.
"""
import argparse
import os
import re
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
BUILD = ROOT / "build"
WORK = BUILD / "front_regressions"
sys.path.insert(0, str(HERE))
from test import msvc_env


def run(cmd, cwd, env, timeout):
    try:
        p = subprocess.run([str(c) for c in cmd], cwd=cwd, env=env, capture_output=True, timeout=timeout)
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired:
        return -1, b"", b"timed out after %d s" % timeout


def check(front, src, env):
    WORK.mkdir(parents=True, exist_ok=True)
    pre = WORK / (src.stem + ".i")
    out = WORK / (src.stem + ".c")
    out.unlink(missing_ok=True)
    code, data, err = run(["cl", "/nologo", "/std:c++17", "/D_HAS_EXCEPTIONS=0", "/EP", str(src)], WORK, env, 60)
    if code != 0 or not data:
        return False, "cl /EP failed: " + err.decode("utf-8", "replace")[:240]
    pre.write_bytes(data)
    code, data, err = run([front, "--cpu", "--all", "--export-all", pre, out], WORK, env, 90)
    text = (data + err).decode("utf-8", "replace")
    if code != 0 or not out.exists() or out.stat().st_size == 0:
        last = text.strip().splitlines()[-1] if text.strip() else "no diagnostic"
        return False, last[:300]
    ctext = out.read_text(encoding="utf-8", errors="replace")
    if src.stem == "virtual_function_slots":
        sizes = [int(m.group(1)) for m in re.finditer(r"static void\* g\d+\[(\d+)\]", ctext)]
        if not sizes or max(sizes) < 650:
            return False, "expected a vtable with at least 650 entries, got %s" % (max(sizes) if sizes else 0)
    return True, "%d bytes of C" % out.stat().st_size


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("names", nargs="*")
    a = ap.parse_args()
    front = BUILD / "front.cpu.exe"
    if not front.exists():
        print("missing build/front.cpu.exe; run cxx\\build.ps1 -HostOnly first", file=sys.stderr)
        return 2
    tests = sorted((HERE / "tests_front").glob("*.cpp"))
    if a.names:
        tests = [t for t in tests if any(n in t.stem for n in a.names)]
    if not tests:
        print("no matching tests", file=sys.stderr)
        return 2
    env = msvc_env()
    os.environ["PATH"] = env.get("Path", env.get("PATH", "")) + os.pathsep + os.environ.get("PATH", "")
    env["PATH"] = env.get("Path", env.get("PATH", "")) + os.pathsep + env.get("PATH", "")
    bad = 0
    for t in tests:
        t0 = time.time()
        ok, info = check(front, t, env)
        bad += not ok
        print(("ok    " if ok else "FAIL  ") + t.stem + " | " + info + " (%.1f s)" % (time.time() - t0))
    print("all passed" if not bad else "%d failed" % bad)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
