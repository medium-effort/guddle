"""Weak-reference regression for library-mode C++ front output.

    python tests/win64/test_weak_ref.py

A declaration-only out-of-line member function must be a strong external
reference in the generated C. Marking it weak makes the compiler emit an
undefined STB_WEAK symbol, which host_coff turns into a COFF WeakExternal
alias to absolute 0. Windows linkers then do not pull the defining member
from a static library and calls jump to an invalid address.

The GPU-side object calls a declaration-only member function whose definition
lives only in a static library, plus an in-class inline member that must stay
weak for COMDAT deduplication. The executable verifies both calls.
"""

import ctypes
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
BUILD = ROOT / "build"
sys.path.insert(0, str(ROOT / "scripts"))
import gpu_guard  # noqa: E402
import toolchain_paths  # noqa: E402

FRONT = BUILD / "front.cpu.exe"
GPU2EXE = toolchain_paths.exe_path(BUILD)
RT_LIB = toolchain_paths.rt_lib_path(BUILD)

try:
    ctypes.windll.kernel32.SetErrorMode(3)
except Exception:
    pass


def msvc_env():
    vswhere = pathlib.Path(os.environ["ProgramFiles(x86)"]) / "Microsoft Visual Studio/Installer/vswhere.exe"
    vs = subprocess.run([str(vswhere), "-latest", "-products", "*", "-property", "installationPath"],
                        capture_output=True, text=True, timeout=30).stdout.strip()
    out = subprocess.run(f'"{vs}\\VC\\Auxiliary\\Build\\vcvars64.bat" >nul 2>&1 && set',
                         shell=True, capture_output=True, text=True, timeout=180).stdout
    env = dict(line.split("=", 1) for line in out.splitlines() if "=" in line)
    env["TEMP"] = os.environ.get("TEMP", tempfile.gettempdir())
    env["TMP"] = os.environ.get("TMP", tempfile.gettempdir())
    return env


HEADER = r'''#ifndef WEAK_REF_SHARED_H
#define WEAK_REF_SHARED_H
struct Worker {
    int base;
    int compute(int x) const;
    int inline_add(int x) const { return base + x; }
};
extern "C" int gpu_call_worker(const Worker *w, int x);
#endif
'''

GPU_SIDE = r'''#include "shared.h"
extern "C" int gpu_call_worker(const Worker *w, int x) {
    return w->compute(x) + w->inline_add(x);
}
'''

MSVC_LIB = r'''#include "shared.h"
int Worker::compute(int x) const {
    return base * 100 + x;
}
'''

MSVC_MAIN = r'''#include "shared.h"
extern "C" int printf(const char *, ...);
int main() {
    int fails = 0;
    int checks = 0;
    #define CHECK(e) do { checks++; if (!(e)) { printf("FAIL line %d: %s\n", __LINE__, #e); fails++; } } while (0)
    Worker w;
    w.base = 4;
    CHECK(gpu_call_worker(&w, 5) == 414);
    printf(fails ? "%d of %d checks failed\n" : "all %d checks passed\n", fails ? fails : checks);
    return fails ? 1 : 0;
}
'''


def main():
    if not FRONT.is_file() or not GPU2EXE.is_file():
        print("missing build/front.cpu.exe or build/gpu2exe.exe", file=sys.stderr)
        return 2
    results = []
    with tempfile.TemporaryDirectory(prefix="g2e_weak_ref_") as temp:
        work = pathlib.Path(temp)
        env = msvc_env()
        cl = shutil.which("cl.exe", path=env.get("Path") or env.get("PATH")) or "cl.exe"
        lib = shutil.which("lib.exe", path=env.get("Path") or env.get("PATH")) or "lib.exe"
        (work / "shared.h").write_text(HEADER, encoding="utf-8")
        gpu_src = work / "gpu_side.cpp"
        msvc_lib_src = work / "worker.cpp"
        msvc_main_src = work / "main.cpp"
        gpu_src.write_text(GPU_SIDE, encoding="utf-8")
        msvc_lib_src.write_text(MSVC_LIB, encoding="utf-8")
        msvc_main_src.write_text(MSVC_MAIN, encoding="utf-8")

        r = subprocess.run([cl, "/nologo", "/std:c++17", "/D_HAS_EXCEPTIONS=0", "/EP", str(gpu_src)],
                           cwd=str(work), env=env, capture_output=True, timeout=60)
        results.append(("GPU TU preprocesses", r.returncode == 0 and bool(r.stdout),
                        (r.returncode, r.stderr.decode("utf-8", "replace")[:300])))
        if r.returncode != 0 or not r.stdout:
            return report(results)
        pre = work / "gpu_side.i"
        c_path = work / "gpu_side.c"
        gpu_obj = work / "gpu_side.obj"
        pre.write_bytes(r.stdout)
        r = subprocess.run([str(FRONT), "--cpu", "--all", "--export-all", str(pre), str(c_path)],
                           cwd=str(work), env=env, capture_output=True, timeout=60)
        c_text = c_path.read_text(encoding="utf-8", errors="replace") if c_path.is_file() else ""
        decl_line = next((ln for ln in c_text.splitlines() if "?compute@Worker@@QEBAHH@Z" in ln), "")
        inline_line = next((ln for ln in c_text.splitlines() if "?inline_add@Worker@@QEBAHH@Z" in ln), "")
        results.append(("declaration-only member is not weak",
                        r.returncode == 0 and bool(decl_line) and "__attribute__((weak))" not in decl_line,
                        decl_line[:300]))
        results.append(("in-class inline member stays weak",
                        r.returncode == 0 and bool(inline_line) and "__attribute__((weak))" in inline_line,
                        inline_line[:300]))
        if r.returncode != 0 or not c_path.is_file():
            return report(results)

        with gpu_guard.acquire("gpu", workspace=ROOT, label="test_weak_ref.py"):
            r = subprocess.run([str(GPU2EXE), "-c", str(c_path), "-o", str(gpu_obj)],
                               cwd=str(work), env=env, capture_output=True, timeout=90)
        results.append(("GPU TU compiles to COFF", r.returncode == 0 and gpu_obj.is_file()
                        and gpu_obj.stat().st_size >= 20,
                        (r.returncode, r.stderr.decode("utf-8", "replace")[:300])))
        if r.returncode != 0 or not gpu_obj.is_file():
            return report(results)

        msvc_lib_obj = work / "worker.obj"
        r = subprocess.run([cl, "/nologo", "/std:c++17", "/D_HAS_EXCEPTIONS=0", "/Od", "/c",
                            str(msvc_lib_src), f"/Fo{msvc_lib_obj}"],
                           cwd=str(work), env=env, capture_output=True, timeout=60)
        results.append(("MSVC library TU compiles", r.returncode == 0 and msvc_lib_obj.is_file(),
                        (r.returncode, (r.stdout + r.stderr).decode("utf-8", "replace")[:500])))
        if r.returncode != 0 or not msvc_lib_obj.is_file():
            return report(results)

        worker_lib = work / "worker.lib"
        r = subprocess.run([lib, "/nologo", f"/OUT:{worker_lib}", str(msvc_lib_obj)],
                           cwd=str(work), env=env, capture_output=True, timeout=60)
        results.append(("static library is created", r.returncode == 0 and worker_lib.is_file(),
                        (r.returncode, (r.stdout + r.stderr).decode("utf-8", "replace")[:500])))
        if r.returncode != 0 or not worker_lib.is_file():
            return report(results)

        msvc_main_obj = work / "main.obj"
        r = subprocess.run([cl, "/nologo", "/std:c++17", "/D_HAS_EXCEPTIONS=0", "/Od", "/c",
                            str(msvc_main_src), f"/Fo{msvc_main_obj}"],
                           cwd=str(work), env=env, capture_output=True, timeout=60)
        results.append(("MSVC main TU compiles", r.returncode == 0 and msvc_main_obj.is_file(),
                        (r.returncode, (r.stdout + r.stderr).decode("utf-8", "replace")[:500])))
        if r.returncode != 0 or not msvc_main_obj.is_file():
            return report(results)

        exe = work / "weak_ref.exe"
        link_cmd = [cl, "/nologo", f"/Fe{exe}", str(msvc_main_obj), str(gpu_obj), str(worker_lib)]
        if RT_LIB.is_file():
            link_cmd.append(str(RT_LIB))
        r = subprocess.run(link_cmd, cwd=str(work), env=env, capture_output=True, timeout=60)
        results.append(("objects link with static library", r.returncode == 0 and exe.is_file(),
                        (r.returncode, (r.stdout + r.stderr).decode("utf-8", "replace")[:800])))
        if r.returncode != 0 or not exe.is_file():
            return report(results)

        r = subprocess.run([str(exe)], cwd=str(work), env=env, capture_output=True, timeout=30)
        out = (r.stdout + r.stderr).decode("utf-8", "replace")
        results.append(("linked executable calls library member and inline member",
                        r.returncode == 0 and "FAIL" not in out and "all " in out,
                        (r.returncode, out[:500])))
    return report(results)


def report(results):
    failed = 0
    for name, ok, detail in results:
        print(f"ok      {name}" if ok else f"FAILED  {name}\n        {detail}")
        if not ok:
            failed += 1
    print(f"{len(results) - failed} of {len(results)} checks passed")
    return 0 if failed == 0 and results else 1


if __name__ == "__main__":
    sys.exit(main())
