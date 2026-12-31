"""Placement-new allocator ABI test for the GPU C++ front end.

    python tests/win64/test_operator_new.py

The GPU TU calls `new (Tag{}) T(...)`. The MSVC TU provides the matching
placement `operator new` and a tagged release helper that rejects pointers
that were not produced by that operator new. This catches a front that
silently falls back to C malloc and then frees through the paired allocator.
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
                        capture_output=True, text=True).stdout.strip()
    out = subprocess.run(f'"{vs}\\VC\\Auxiliary\\Build\\vcvars64.bat" >nul 2>&1 && set',
                         shell=True, capture_output=True, text=True).stdout
    env = dict(line.split("=", 1) for line in out.splitlines() if "=" in line)
    env["TEMP"] = os.environ.get("TEMP", tempfile.gettempdir())
    env["TMP"] = os.environ.get("TMP", tempfile.gettempdir())
    return env


HEADER = r'''#ifndef GPU_OPERATOR_NEW_H
#define GPU_OPERATOR_NEW_H
#include <cstddef>
struct Tag {};
void *operator new(std::size_t size, Tag tag);
void release_tagged(void *p);
extern "C" long long alloc_count;
extern "C" long long free_count;
extern "C" int gpu_placement_new_test();
#endif
'''

GPU_SIDE = r'''#include "shared.h"
struct Widget {
    int v;
    explicit Widget(int x) : v(x) {}
    int get() const { return v; }
};
struct Pair {
    int a;
    int b;
    Pair(int x, int y) : a(x), b(y) {}
};
extern "C" int gpu_placement_new_test() {
    Widget *w = new (Tag{}) Widget(7);
    int v = w->get();
    release_tagged(w);
    Pair *p = new (Tag{}) Pair(70, 57);
    int s = p->a + p->b;
    release_tagged(p);
    return v + s + 1100;
}
'''

MSVC_SIDE = r'''#include "shared.h"
#include <cstdio>
#include <cstdlib>
static const unsigned long long MAGIC = 0x474F44544E45574DULL;
long long alloc_count = 0;
long long free_count = 0;
void *operator new(std::size_t size, Tag) {
    void *raw = std::malloc(size + 16);
    if (raw == nullptr) std::abort();
    *static_cast<unsigned long long *>(raw) = MAGIC;
    ++alloc_count;
    return static_cast<char *>(raw) + 16;
}
void release_tagged(void *p) {
    if (p == nullptr) return;
    void *raw = static_cast<char *>(p) - 16;
    if (*static_cast<unsigned long long *>(raw) != MAGIC) std::abort();
    *static_cast<unsigned long long *>(raw) = 0;
    ++free_count;
    std::free(raw);
}
int main() {
    int fails = 0;
    int checks = 0;
    #define CHECK(e) do { checks++; if (!(e)) { printf("FAIL line %d: %s\n", __LINE__, #e); fails++; } } while (0)
    CHECK(alloc_count == 0);
    CHECK(free_count == 0);
    CHECK(gpu_placement_new_test() == 1234);
    CHECK(alloc_count == 2);
    CHECK(free_count == 2);
    printf(fails ? "%d of %d checks failed\n" : "all %d checks passed\n", fails ? fails : checks);
    return fails ? 1 : 0;
}
'''


def main():
    if not FRONT.is_file() or not GPU2EXE.is_file():
        print("missing build/front.cpu.exe or build/gpu2exe.exe", file=sys.stderr)
        return 2
    results = []
    with tempfile.TemporaryDirectory(prefix="g2e_operator_new_") as temp:
        work = pathlib.Path(temp)
        env = msvc_env()
        cl = shutil.which("cl.exe", path=env.get("Path") or env.get("PATH")) or "cl.exe"
        (work / "shared.h").write_text(HEADER, encoding="utf-8")
        gpu_src = work / "gpu_side.cpp"
        msvc_src = work / "msvc_side.cpp"
        gpu_src.write_text(GPU_SIDE, encoding="utf-8")
        msvc_src.write_text(MSVC_SIDE, encoding="utf-8")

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
        results.append(("GPU TU lowers placement new to operator new",
                        r.returncode == 0 and "__asm__(\"??2@" in c_text and c_text.count("malloc(") == 1,
                        (r.returncode, r.stderr.decode("utf-8", "replace")[:300])))
        if r.returncode != 0 or not c_path.is_file():
            return report(results)

        with gpu_guard.acquire("gpu", workspace=ROOT, label="test_operator_new.py"):
            r = subprocess.run([str(GPU2EXE), "-c", str(c_path), "-o", str(gpu_obj)],
                               cwd=str(work), env=env, capture_output=True, timeout=90)
        results.append(("GPU TU compiles to COFF", r.returncode == 0 and gpu_obj.is_file()
                        and gpu_obj.stat().st_size >= 20,
                        (r.returncode, r.stderr.decode("utf-8", "replace")[:300])))
        if r.returncode != 0 or not gpu_obj.is_file():
            return report(results)

        msvc_obj = work / "msvc_side.obj"
        exe = work / "operator_new.exe"
        r = subprocess.run([cl, "/nologo", "/std:c++17", "/D_HAS_EXCEPTIONS=0", "/Od", "/c",
                            str(msvc_src), f"/Fo{msvc_obj}"],
                           cwd=str(work), env=env, capture_output=True, timeout=60)
        results.append(("MSVC TU preprocesses", r.returncode == 0 and msvc_obj.is_file(),
                        (r.returncode, (r.stdout + r.stderr).decode("utf-8", "replace")[:500])))
        if r.returncode != 0 or not msvc_obj.is_file():
            return report(results)

        r = subprocess.run([cl, "/nologo", f"/Fe{exe}", str(msvc_obj), str(gpu_obj)],
                           cwd=str(work), env=env, capture_output=True, timeout=60)
        results.append(("MSVC and GPU objects link", r.returncode == 0 and exe.is_file(),
                        (r.returncode, (r.stdout + r.stderr).decode("utf-8", "replace")[:500])))
        if r.returncode != 0 or not exe.is_file():
            return report(results)

        r = subprocess.run([str(exe)], cwd=str(work), env=env, capture_output=True, timeout=30)
        out = (r.stdout + r.stderr).decode("utf-8", "replace")
        results.append(("linked executable passes placement new checks",
                        r.returncode == 0 and "FAIL" not in out and "all " in out,
                        (r.returncode, out[:300])))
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
