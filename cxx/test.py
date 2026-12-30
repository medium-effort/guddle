"""Tests the C++ front end: C++ -> C on the GPU, C -> .exe with gpu2exe, output compared with Microsoft's cl.

    python cxx/test.py                    all tests on the GPU
    python cxx/test.py --cpu templates    tests with "templates" in the name, front end on the CPU
    python cxx/test.py --cpu --order 1    the CPU does the work backwards (2: mixed), as a GPU might

Files named x_* are not valid C++: both compilers must reject them.
"""
import argparse, concurrent.futures as cf, hashlib, os, subprocess, sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
BUILD = ROOT / "build"
WORK = BUILD / "cxx"
sys.path.insert(0, str(ROOT / "scripts"))
import gpu_guard
import toolchain_paths


def gpu_memory_mib():
    """Free and total VRAM of the first GPU in MiB, or (None, None) when nvidia-smi cannot answer."""
    try:
        r = subprocess.run(["nvidia-smi", "--query-gpu=memory.free,memory.total", "--format=csv,noheader,nounits"],
                           capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        return None, None
    if r.returncode != 0:
        return None, None
    for line in r.stdout.splitlines():
        parts = [p.strip() for p in line.split(",")]
        if len(parts) >= 2:
            try:
                return float(parts[0]), float(parts[1])
            except ValueError:
                continue
    return None, None


def gpu_job_count(override=None):
    """GPU workers for the front end: each run reserves over a gigabyte of VRAM."""
    if override is not None:
        return max(1, override)
    free, total = gpu_memory_mib()
    # One worker when the card is small or free VRAM is tight; two otherwise.
    if free is not None and total is not None and (free < 3.5 * 1024 or total <= 6 * 1024):
        return 1
    return 2


def msvc_env():
    vswhere = Path(os.environ["ProgramFiles(x86)"]) / "Microsoft Visual Studio/Installer/vswhere.exe"
    vs = subprocess.run([vswhere, "-latest", "-products", "*", "-property", "installationPath"], capture_output=True, text=True).stdout.strip()
    out = subprocess.run(f'"{vs}\\VC\\Auxiliary\\Build\\vcvars64.bat" >nul 2>&1 && set', shell=True, capture_output=True, text=True).stdout
    return dict(l.split("=", 1) for l in out.splitlines() if "=" in l)


def run(cmd, env=None, timeout=60):
    try:
        p = subprocess.run([str(c) for c in cmd], cwd=WORK, env=env, capture_output=True, timeout=timeout)
        return p.returncode, (p.stdout + p.stderr).replace(b"\r\n", b"\n").decode("utf-8", "replace")
    except subprocess.TimeoutExpired:
        return -1, f"no result after {timeout} s"


def reference(src, env):
    """Output of the program built with cl, or None if cl rejects it. Kept until the source changes."""
    key = WORK / f"{src.stem}.{hashlib.sha1(src.read_bytes()).hexdigest()[:12]}.ref"
    if not key.exists():
        exe = WORK / f"{src.stem}.ref.exe"
        exe.unlink(missing_ok=True)
        code, log = run(["cl", "/nologo", "/std:c++17", "/EHsc", "/w", "/Od", src, f"/Fo{src.stem}.ref.obj", f"/Fe{exe.name}"], env)
        key.write_text("ok\n" + "%d\n%s" % run([exe]) if exe.exists() else "rejected\n" + log, encoding="utf-8")
    head, _, rest = key.read_text(encoding="utf-8").partition("\n")
    return rest if head == "ok" else None


def ours(src, front, flags, env):
    name = src.stem + (f".order{flags[-1]}" if "--order" in flags else "")
    c, exe = WORK / f"{name}.c", WORK / f"{name}.exe"
    c.unlink(missing_ok=True), exe.unlink(missing_ok=True)
    if front.stem.startswith("front"):  # the new front end reads Microsoft's headers, after cl has preprocessed them
        pre = WORK / f"{name}.i"
        p = subprocess.run(["cl", "/nologo", "/std:c++17", "/D_HAS_EXCEPTIONS=0", "/EP", str(src)], cwd=WORK, env=env, capture_output=True, timeout=60)
        pre.write_bytes(p.stdout)
        src = pre
    code, info = run([front, *flags, src, c])
    if code or not c.exists():
        return None, info.strip()
    code, log = run([toolchain_paths.exe_path(BUILD), c, "-o", exe, *(["-llibcpmt"] if front.stem.startswith("front") else [])])
    if not exe.exists():
        return None, "gpu2exe: " + log.strip()
    return "%d\n%s" % run([exe]), info.strip()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("names", nargs="*")
    ap.add_argument("--cpu", action="store_true", help="run the front end on the CPU")
    ap.add_argument("--front", default="front", help="prototype: the first, small front end")
    ap.add_argument("--order", default="0", choices=["0", "1", "2"], help="with --cpu: 1 does the work backwards, 2 mixed")
    ap.add_argument("--gpu-jobs", type=int, default=None, help="GPU worker count (default: from nvidia-smi free/total VRAM)")
    ap.add_argument("--no-global-guard", action="store_true", help="skip the machine-wide GPU guard mutex")
    a = ap.parse_args()
    flags = (["--cpu"] if a.cpu else []) + (["--order", a.order] if a.order != "0" else [])
    WORK.mkdir(parents=True, exist_ok=True)
    front = BUILD / f"{a.front}.exe"
    if a.cpu and (BUILD / f"{a.front}.cpu.exe").exists():
        front = BUILD / f"{a.front}.cpu.exe"
    print(f"testing {front.name}{' --cpu' if a.cpu and not front.stem.endswith('.cpu') else ''}")
    tests = [t for t in sorted((HERE / "tests").glob("*.cpp")) if not a.names or any(n in t.stem for n in a.names)]
    if a.front == "prototype" and not a.names:  # it can only do a_* to g_*
        tests = [t for t in tests if t.stem[1] == "_" and (t.stem[0] < "h" or t.stem[0] == "x")]
    env = msvc_env()
    os.environ["PATH"] = env.get("Path", env.get("PATH", ""))
    # Two at a time on a roomy GPU, one when free VRAM is tight: each run reserves over a gigabyte.
    with gpu_guard.acquire("gpu", workspace=ROOT, no_global_guard=a.no_global_guard, label="cxx/test.py"):
        with cf.ThreadPoolExecutor(5) as cpu, cf.ThreadPoolExecutor(gpu_job_count(a.gpu_jobs)) as gpu:
            refs = {t: cpu.submit(reference, t, env) for t in tests}
            mine = {t: gpu.submit(ours, t, front, flags, env) for t in tests}
    bad = 0
    for t in tests:
        want, (got, info) = refs[t].result(), mine[t].result()
        ok = want == got and (want is None) == t.stem.startswith("x_")
        bad += not ok
        print(("ok    " if ok else "FAIL  ") + t.stem + ("" if ok and want is not None else ": " + info[:300]))
        if not ok and got is not None:
            print(f"  cl:   {want!r:.300}\n  ours: {got!r:.300}")
        elif not ok and want is None:
            print("  cl rejects this program")
    print(f"{len(tests) - bad} of {len(tests)} passed")
    return bad > 0


if __name__ == "__main__":
    sys.exit(main())
