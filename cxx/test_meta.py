"""Tests what the front end knows about types: python cxx/test_meta.py [--cpu | --gpu]
Every file in tests/meta, and Microsoft's own <type_traits> on thousands of questions whose answers come from cl.
Files named x_* must be rejected with a message."""
import contextlib, re, subprocess, sys, time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from test import msvc_env

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
OUT = ROOT / "build" / "cxx"
sys.path.insert(0, str(ROOT / "scripts"))
import gpu_guard


def traits():
    OUT.mkdir(parents=True, exist_ok=True)
    src, pre, bad = OUT / "traits.cpp", OUT / "traits.i", OUT / "x_flipped.i"
    if not bad.exists() or bad.stat().st_mtime < (HERE / "gen_traits.py").stat().st_mtime:
        subprocess.run([sys.executable, str(HERE / "gen_traits.py"), str(src)], check=True, cwd=HERE)
        r = subprocess.run(["cl", "/nologo", "/std:c++17", "/D_HAS_EXCEPTIONS=0", "/EP", str(src)], env=msvc_env(), capture_output=True, shell=True, check=True)
        text = r.stdout.decode().replace("\r\n", "\n"); pre.write_text(text)
        # Every answer wrong: nothing may pass.
        bad.write_text(re.sub(r"(?m)^(static_assert\(.*) == (\d+)\);$", lambda m: f"{m[1]} == {int(m[2] == '0')});", text))
    return [pre, bad]


def run(exe, f):
    t = time.time()
    try:
        r = subprocess.run([str(exe), str(f)], capture_output=True, text=True, timeout=30)
    except subprocess.TimeoutExpired:
        return False, "takes too long"
    last = (r.stdout.strip().splitlines() or ["no output"])[-1]; n = re.match(r"(\d+) static_asserts hold, (\d+) fail, (\d+) not understood", last)
    if not n:
        return False, f"exit {r.returncode}: " + (r.stderr.strip().splitlines() or [last])[-1][:150]
    good, wrong, unknown = map(int, n.groups())
    ok = (good == 0 and wrong + unknown > 0 and r.returncode == 1) if f.name.startswith("x_") else (wrong + unknown == 0 and good > 0 and r.returncode == 0)
    return ok, last


def main():
    no_global = "--no-global-guard" in sys.argv
    files = sorted((HERE / "tests" / "meta").glob("*.cpp")) + traits(); bad = 0
    for gpu in ([False] if "--cpu" in sys.argv else [True] if "--gpu" in sys.argv else [False, True]):
        exe = ROOT / "build" / ("front.exe" if gpu else "front.cpu.exe")
        guard = (gpu_guard.acquire("gpu", workspace=ROOT, no_global_guard=no_global, label="cxx/test_meta.py")
                 if gpu else contextlib.nullcontext())
        with guard:
            with ThreadPoolExecutor(2 if gpu else 5) as pool:
                for f, (ok, text) in zip(files, pool.map(lambda f: run(exe, f), files)):
                    bad += not ok; print("GPU" if gpu else "CPU", "ok  " if ok else "FAIL", f.name, "|", text)
    print("all passed" if not bad else f"{bad} failed"); return bad != 0


if __name__ == "__main__":
    sys.exit(main())
