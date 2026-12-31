"""Cross-ABI checks for MSVC x64 sret lowering of C++ class returns.

    python tests/win64/test_msvc_sret.py

Builds one TU through the GPU C++ front end / gpu2exe and one TU with cl.exe,
links them in both directions, and runs the result. Covers non-static members,
static members, and free functions returning a 24-byte trivial struct and an
8-byte non-trivial class with user constructor/destructor.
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


HEADER = r'''#ifndef MSVC_SRET_SHARED_H
#define MSVC_SRET_SHARED_H
struct S24 { long long a; long long b; long long c; };
struct GpuSmall8 {
    int v; int w;
    GpuSmall8();
    explicit GpuSmall8(int x);
    GpuSmall8(const GpuSmall8& o);
    ~GpuSmall8();
    int get() const;
};
struct MsvcSmall8 {
    int v; int w;
    MsvcSmall8();
    explicit MsvcSmall8(int x);
    MsvcSmall8(const MsvcSmall8& o);
    ~MsvcSmall8();
    int get() const;
};
struct Ctor8 {
    long long x;
    Ctor8() = default;
    template <class T>
    Ctor8(T v) : x((long long)v) {}
};
struct GpuMaker {
    int base;
    explicit GpuMaker(int b);
    S24 make24(int x) const;
    GpuSmall8 make8(int x) const;
    static S24 stat24(int x);
};
struct MsvcMaker {
    int base;
    explicit MsvcMaker(int b);
    S24 make24(int x) const;
    MsvcSmall8 make8(int x) const;
    static S24 stat24(int x);
};
S24 gpu_free24(int x);
S24 msvc_free24(int x);
Ctor8 gpu_make_ctor8(long long x);
Ctor8 msvc_make_ctor8(long long x);
extern "C" int gpu_dtor_sink();
extern "C" long long gpu_call_msvc(int mb, int x);
extern "C" long long gpu_read_msvc_ctor8(long long x);
#endif
'''

GPU_SIDE = r'''#include "shared.h"
static int gpu_dtors = 0;
GpuSmall8::GpuSmall8() : v(11), w(22) {}
GpuSmall8::GpuSmall8(int x) : v(x), w(x * 2 + 1) {}
GpuSmall8::GpuSmall8(const GpuSmall8& o) : v(o.v), w(o.w) {}
GpuSmall8::~GpuSmall8() { gpu_dtors += 1; }
int GpuSmall8::get() const { return v * 3 + w; }
GpuMaker::GpuMaker(int b) : base(b) {}
S24 GpuMaker::make24(int x) const { S24 r{ base + x, base * 2 + x * 3, base * 5 - x }; return r; }
GpuSmall8 GpuMaker::make8(int x) const { return GpuSmall8(base * 10 + x); }
S24 GpuMaker::stat24(int x) { S24 r{ x + 100, x + 200, x + 300 }; return r; }
S24 gpu_free24(int x) { S24 r{ x - 1000, x * 2 - 2000, x * 3 - 3000 }; return r; }
Ctor8 gpu_make_ctor8(long long x) { return Ctor8(x + 3); }
extern "C" long long gpu_read_msvc_ctor8(long long x) {
    Ctor8 v = msvc_make_ctor8(x);
    return v.x;
}
extern "C" int gpu_dtor_sink() { return gpu_dtors; }
extern "C" long long gpu_call_msvc(int mb, int x) {
    MsvcMaker m(mb);
    S24 a = m.make24(x);
    S24 b = MsvcMaker::stat24(x);
    S24 c = msvc_free24(x);
    long long sum = a.a + a.b * 2 + a.c * 3 + b.a * 4 + b.b * 5 + b.c * 6 + c.a * 7 + c.b * 8 + c.c * 9;
    {
        MsvcSmall8 t = m.make8(x);
        sum = sum * 10 + t.get();
    }
    {
        MsvcSmall8 q(mb + x);
        sum = sum * 10 + q.get();
    }
    return sum;
}
'''

MSVC_SIDE = r'''#include "shared.h"
extern "C" int printf(const char*, ...);
MsvcSmall8::MsvcSmall8() : v(7), w(9) {}
MsvcSmall8::MsvcSmall8(int x) : v(x + 1), w(x + 2) {}
MsvcSmall8::MsvcSmall8(const MsvcSmall8& o) : v(o.v), w(o.w) {}
MsvcSmall8::~MsvcSmall8() {}
int MsvcSmall8::get() const { return v * 5 + w; }
MsvcMaker::MsvcMaker(int b) : base(b) {}
S24 MsvcMaker::make24(int x) const { S24 r{ base + x, base * 2 + x * 3, base * 5 - x }; return r; }
MsvcSmall8 MsvcMaker::make8(int x) const { return MsvcSmall8(base * 10 + x); }
S24 MsvcMaker::stat24(int x) { S24 r{ x + 50, x + 60, x + 70 }; return r; }
S24 msvc_free24(int x) { S24 r{ x - 10, x * 2 - 20, x * 3 - 30 }; return r; }
Ctor8 msvc_make_ctor8(long long x) { return Ctor8(x * 4 + 1); }
int main() {
    int fails = 0, checks = 0;
    #define CHECK(e) do { checks++; if (!(e)) { printf("FAIL line %d: %s\n", __LINE__, #e); fails++; } } while (0)
    CHECK(sizeof(S24) == 24);
    CHECK(sizeof(GpuSmall8) == 8);
    CHECK(sizeof(MsvcSmall8) == 8);
    int d0 = gpu_dtor_sink();
    {
        GpuMaker gm(3);
        S24 a = gm.make24(5);
        CHECK(a.a == 8 && a.b == 21 && a.c == 10);
        GpuSmall8 g = gm.make8(7);
        CHECK(g.v == 37 && g.w == 75 && g.get() == 186);
        S24 st = GpuMaker::stat24(4);
        CHECK(st.a == 104 && st.b == 204 && st.c == 304);
        S24 fr = gpu_free24(4);
        CHECK(fr.a == -996 && fr.b == -1992 && fr.c == -2988);
        Ctor8 gc = gpu_make_ctor8(5);
        CHECK(gc.x == 8);
    }
    CHECK(gpu_dtor_sink() == d0 + 1);
    CHECK(gpu_read_msvc_ctor8(6) == 25);
    CHECK(gpu_call_msvc(4, 6) == 94297);
    printf(fails ? "%d of %d checks failed\n" : "all %d checks passed\n", fails ? fails : checks);
    return fails ? 1 : 0;
}
'''


def main():
    if not FRONT.is_file() or not GPU2EXE.is_file():
        print("missing build/front.cpu.exe or build/gpu2exe.exe", file=sys.stderr)
        return 2
    results = []
    with tempfile.TemporaryDirectory(prefix="g2e_msvc_sret_") as temp:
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
        results.append(("GPU TU lowers to C", r.returncode == 0 and c_path.is_file(),
                        (r.returncode, r.stderr.decode("utf-8", "replace")[:300])))
        if r.returncode != 0 or not c_path.is_file():
            return report(results)

        with gpu_guard.acquire("gpu", workspace=ROOT, label="test_msvc_sret.py"):
            r = subprocess.run([str(GPU2EXE), "-c", str(c_path), "-o", str(gpu_obj)],
                               cwd=str(work), env=env, capture_output=True, timeout=90)
        results.append(("GPU TU compiles to COFF", r.returncode == 0 and gpu_obj.is_file()
                        and gpu_obj.stat().st_size >= 20,
                        (r.returncode, r.stderr.decode("utf-8", "replace")[:300])))
        if r.returncode != 0 or not gpu_obj.is_file():
            return report(results)

        msvc_obj = work / "msvc_side.obj"
        exe = work / "msvc_sret.exe"
        r = subprocess.run([cl, "/nologo", "/std:c++17", "/D_HAS_EXCEPTIONS=0", "/Od", "/c",
                            str(msvc_src), f"/Fo{msvc_obj}"],
                           cwd=str(work), env=env, capture_output=True, timeout=60)
        results.append(("MSVC TU compiles", r.returncode == 0 and msvc_obj.is_file(),
                        (r.returncode, (r.stdout + r.stderr).decode("utf-8", "replace")[:500])))
        if r.returncode != 0 or not msvc_obj.is_file():
            return report(results)

        r = subprocess.run([cl, "/nologo", f"/Fe{exe}", str(msvc_obj), str(gpu_obj)],
                           cwd=str(work), env=env, capture_output=True, timeout=60)
        results.append(("MSVC and GPU objects link in both directions",
                        r.returncode == 0 and exe.is_file(),
                        (r.returncode, (r.stdout + r.stderr).decode("utf-8", "replace")[:800])))
        if r.returncode != 0 or not exe.is_file():
            return report(results)

        r = subprocess.run([str(exe)], cwd=str(work), env=env, capture_output=True, timeout=30)
        out = (r.stdout + r.stderr).decode("utf-8", "replace")
        results.append(("linked executable passes all cross-ABI checks",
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
