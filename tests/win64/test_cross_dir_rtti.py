"""Cross-directory RTTI check for a header class whose vtable is emitted in a consuming TU.

    python tests/win64/test_cross_dir_rtti.py

The class definition lives in an `include/` subdirectory while the GPU-compiled
TU and MSVC-compiled TU are in the work directory. Before the fix, the GPU TU
emitted a static vtable without a complete object locator because the header was
not in the TU directory, so dynamic_cast from the vtable crashed on vptr[-8].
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


HEADER = r'''#ifndef CROSS_DIR_RTTI_SHARED_H
#define CROSS_DIR_RTTI_SHARED_H
struct Base {
    int base;
    Base();
    virtual ~Base();
    virtual int kind() const;
};
struct Other : Base {
    int other;
    Other();
    ~Other() override;
    int kind() const override;
};
struct CrossObj : Base {
    int value;
    CrossObj();
    ~CrossObj() override;
    int kind() const override;
    int compute() const;
};
extern "C" Base *gpu_make_cross();
#endif
'''

GPU_SIDE = r'''#include "include/shared.h"
CrossObj::CrossObj() : Base(), value(43) {}
CrossObj::~CrossObj() {}
int CrossObj::kind() const { return 9; }
int CrossObj::compute() const { return base * 100 + value; }
extern "C" Base *gpu_make_cross() { return new CrossObj(); }
'''

MSVC_SIDE = r'''#include "include/shared.h"
extern "C" int printf(const char *, ...);
Base::Base() : base(10) {}
Base::~Base() {}
int Base::kind() const { return 2; }
Other::Other() : Base(), other(5) {}
Other::~Other() {}
int Other::kind() const { return 3; }
int main() {
    int fails = 0, checks = 0;
    #define CHECK(e) do { checks++; if (!(e)) { printf("FAIL line %d: %s\n", __LINE__, #e); fails++; } } while (0)
    Base *b = gpu_make_cross();
    CHECK(b != 0 && b->kind() == 9);
    CrossObj *back = dynamic_cast<CrossObj *>(b);
    CHECK(back != 0 && back->compute() == 1043);
    Other *wrong = dynamic_cast<Other *>(b);
    CHECK(wrong == 0);
    Base *same = dynamic_cast<Base *>(b);
    CHECK(same == b);
    delete b;
    printf(fails ? "%d of %d checks failed\n" : "all %d checks passed\n", fails ? fails : checks);
    return fails ? 1 : 0;
}
'''


def main():
    if not FRONT.is_file() or not GPU2EXE.is_file():
        print("missing build/front.cpu.exe or build/gpu2exe.exe", file=sys.stderr)
        return 2
    results = []
    with tempfile.TemporaryDirectory(prefix="g2e_cross_dir_rtti_") as temp:
        work = pathlib.Path(temp)
        env = msvc_env()
        cl = shutil.which("cl.exe", path=env.get("Path") or env.get("PATH")) or "cl.exe"
        (work / "include").mkdir()
        (work / "include" / "shared.h").write_text(HEADER, encoding="utf-8")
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
        results.append(("cross-dir GPU TU emits RTTI COL and vtable COL pointer",
                        r.returncode == 0 and "__asm__(\"??_R4CrossObj@@6B@\")" in c_text
                        and "&__rtti_col_" in c_text,
                        (r.returncode, r.stderr.decode("utf-8", "replace")[:300])))
        if r.returncode != 0 or not c_path.is_file():
            return report(results)

        with gpu_guard.acquire("gpu", workspace=ROOT, label="test_cross_dir_rtti.py"):
            r = subprocess.run([str(GPU2EXE), "-c", str(c_path), "-o", str(gpu_obj)],
                               cwd=str(work), env=env, capture_output=True, timeout=90)
        results.append(("GPU TU compiles to COFF", r.returncode == 0 and gpu_obj.is_file()
                        and gpu_obj.stat().st_size >= 20,
                        (r.returncode, r.stderr.decode("utf-8", "replace")[:300])))
        if r.returncode != 0 or not gpu_obj.is_file():
            return report(results)

        msvc_obj = work / "msvc_side.obj"
        exe = work / "cross_dir_rtti.exe"
        r = subprocess.run([cl, "/nologo", "/std:c++17", "/D_HAS_EXCEPTIONS=0", "/Od", "/c",
                            str(msvc_src), f"/Fo{msvc_obj}"],
                           cwd=str(work), env=env, capture_output=True, timeout=60)
        results.append(("MSVC TU compiles", r.returncode == 0 and msvc_obj.is_file(),
                        (r.returncode, (r.stdout + r.stderr).decode("utf-8", "replace")[:500])))
        if r.returncode != 0 or not msvc_obj.is_file():
            return report(results)

        r = subprocess.run([cl, "/nologo", f"/Fe{exe}", str(msvc_obj), str(gpu_obj)],
                           cwd=str(work), env=env, capture_output=True, timeout=60)
        results.append(("MSVC and GPU objects link", r.returncode == 0 and exe.is_file(),
                        (r.returncode, (r.stdout + r.stderr).decode("utf-8", "replace")[:800])))
        if r.returncode != 0 or not exe.is_file():
            return report(results)

        r = subprocess.run([str(exe)], cwd=str(work), env=env, capture_output=True, timeout=30)
        out = (r.stdout + r.stderr).decode("utf-8", "replace")
        results.append(("linked executable passes cross-dir dynamic_cast checks",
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
