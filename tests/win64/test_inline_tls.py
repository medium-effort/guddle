"""Cross-TU check for header inline functions with thread_local local statics.

    python tests/win64/test_inline_tls.py

A header in another directory defines an inline function with a thread_local
local static. The MSVC-compiled side inlines the accessor into a direct TLS
load, while the GPU-compiled side calls the setter. If the GPU object emits a
plain-global copy of the inline function, it shadows the MSVC definition and
the two sides no longer share the same thread-local storage.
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


HEADER = r'''#ifndef INLINE_TLS_SHARED_H
#define INLINE_TLS_SHARED_H
struct TlsInfo {
    int *p;
};
inline TlsInfo &tls_info() {
    static thread_local TlsInfo info;
    return info;
}
inline void tls_set(int *p) {
    tls_info().p = p;
}
#endif
'''

GPU_SIDE = r'''#include "include/shared.h"
extern "C" void gpu_tls_set(int *p) {
    tls_set(p);
}
'''

MSVC_SIDE = r'''#include "include/shared.h"
extern "C" int printf(const char *, ...);
TlsInfo &(*volatile keep_tls_fn)() = &tls_info;
extern "C" int msvc_tls_get(void) {
    return tls_info().p ? *tls_info().p : -1;
}
extern "C" void gpu_tls_set(int *p);
int main() {
    int value = 42;
    gpu_tls_set(&value);
    int got = msvc_tls_get();
    printf("%d\n", got);
    return got == 42 ? 0 : 1;
}
'''


def main():
    if not FRONT.is_file() or not GPU2EXE.is_file():
        print("missing build/front.cpu.exe or build/gpu2exe.exe", file=sys.stderr)
        return 2
    results = []
    with tempfile.TemporaryDirectory(prefix="g2e_inline_tls_") as temp:
        work = pathlib.Path(temp)
        env = msvc_env()
        cl = shutil.which("cl.exe", path=env.get("Path") or env.get("PATH")) or "cl.exe"
        (work / "include").mkdir()
        (work / "include" / "shared.h").write_text(HEADER, encoding="utf-8")
        gpu_src = work / "gpu_side.cpp"
        msvc_src = work / "msvc_side.cpp"
        gpu_src.write_text(GPU_SIDE, encoding="utf-8")
        msvc_src.write_text(MSVC_SIDE, encoding="utf-8")

        r = subprocess.run([cl, "/nologo", "/std:c++17", "/D_HAS_EXCEPTIONS=0", "/E", str(gpu_src)],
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
        results.append(("GPU TU references external inline TLS function without defining it",
                        r.returncode == 0 and "tls_info" in c_text
                        and "static struct" not in c_text,
                        (r.returncode, r.stderr.decode("utf-8", "replace")[:300])))
        if r.returncode != 0 or not c_path.is_file():
            return report(results)

        with gpu_guard.acquire("gpu", workspace=ROOT, label="test_inline_tls.py"):
            r = subprocess.run([str(GPU2EXE), "-c", str(c_path), "-o", str(gpu_obj)],
                               cwd=str(work), env=env, capture_output=True, timeout=90)
        results.append(("GPU TU compiles to COFF", r.returncode == 0 and gpu_obj.is_file()
                        and gpu_obj.stat().st_size >= 20,
                        (r.returncode, r.stderr.decode("utf-8", "replace")[:300])))
        if r.returncode != 0 or not gpu_obj.is_file():
            return report(results)

        msvc_obj = work / "msvc_side.obj"
        exe = work / "inline_tls.exe"
        r = subprocess.run([cl, "/nologo", "/std:c++17", "/D_HAS_EXCEPTIONS=0", "/O2", "/c",
                            str(msvc_src), f"/Fo{msvc_obj}"],
                           cwd=str(work), env=env, capture_output=True, timeout=60)
        results.append(("MSVC TU compiles", r.returncode == 0 and msvc_obj.is_file(),
                        (r.returncode, (r.stdout + r.stderr).decode("utf-8", "replace")[:500])))
        if r.returncode != 0 or not msvc_obj.is_file():
            return report(results)

        r = subprocess.run([cl, "/nologo", f"/Fe{exe}", str(gpu_obj), str(msvc_obj)],
                           cwd=str(work), env=env, capture_output=True, timeout=60)
        results.append(("GPU and MSVC objects link", r.returncode == 0 and exe.is_file(),
                        (r.returncode, (r.stdout + r.stderr).decode("utf-8", "replace")[:800])))
        if r.returncode != 0 or not exe.is_file():
            return report(results)

        r = subprocess.run([str(exe)], cwd=str(work), env=env, capture_output=True, timeout=30)
        out = (r.stdout + r.stderr).decode("utf-8", "replace")
        results.append(("linked executable shares inline thread_local state",
                        r.returncode == 0 and out.strip() == "42", (r.returncode, out[:500])))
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
