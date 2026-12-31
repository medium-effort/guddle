"""Checks that C emission registers global constructors with the C runtime.

    python tests/win64/test_crt_xcu.py

Compiles a small C++ TU with a global std::unordered_map through the GPU C
emission path, verifies the generated C has a .CRT$XCU entry, and verifies
the produced COFF object keeps that section with its function pointer.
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


def find_section(data, wanted):
    if len(data) < 20 or int.from_bytes(data[0:2], "little") != 0x8664:
        return None
    count = int.from_bytes(data[2:4], "little")
    if len(data) < 20 + 40 * count:
        return None
    for i in range(count):
        sh = data[20 + 40 * i:20 + 40 * (i + 1)]
        name = sh[0:8].split(b"\0", 1)[0]
        if name == wanted:
            return int.from_bytes(sh[16:20], "little"), int.from_bytes(sh[20:24], "little")
    return None


def main():
    if not FRONT.is_file() or not GPU2EXE.is_file():
        print("missing build/front.cpu.exe or build/gpu2exe.exe", file=sys.stderr)
        return 2
    results = []
    with tempfile.TemporaryDirectory(prefix="g2e_crt_xcu_") as temp:
        work = pathlib.Path(temp)
        env = msvc_env()
        cl = shutil.which("cl.exe", path=env.get("Path") or env.get("PATH")) or "cl.exe"
        src = work / "map_global.cpp"
        pre = work / "map_global.i"
        c_path = work / "map_global.c"
        obj = work / "map_global.obj"
        src.write_text(
            "#include <unordered_map>\n"
            "struct VBase { virtual ~VBase() {} virtual int vf() { return 3; } };\n"
            "struct VDerived : VBase { ~VDerived(); int vf() override { return 4; } };\n"
            "VDerived::~VDerived() {}\n"
            "static std::unordered_map<int, int> g_map;\n"
            "extern \"C\" __declspec(dllexport) int map_put(int k) { VDerived d; g_map[k] = d.vf(); return (int)g_map.size(); }\n",
            encoding="utf-8")
        r = subprocess.run([cl, "/nologo", "/std:c++17", "/D_HAS_EXCEPTIONS=0", "/EP", str(src)],
                           cwd=str(work), env=env, capture_output=True, timeout=60)
        results.append(("preprocess succeeds", r.returncode == 0 and bool(r.stdout),
                        (r.returncode, r.stderr.decode("utf-8", "replace")[:300])))
        if r.returncode == 0 and r.stdout:
            pre.write_bytes(r.stdout)
            r = subprocess.run([str(FRONT), "--cpu", "--all", "--export-all", str(pre), str(c_path)],
                               cwd=str(work), env=env, capture_output=True, timeout=60)
            text = c_path.read_text(encoding="utf-8", errors="replace") if c_path.is_file() else ""
            results.append(("front emits .CRT$XCU registry and start_",
                            r.returncode == 0 and ".CRT$XCU" in text and "start_;" in text
                            and "atexit(" in text,
                            (r.returncode, r.stderr.decode("utf-8", "replace")[:300])))
            results.append(("front writes runtime globals to .data and preserves dllexport",
                            r.returncode == 0 and 'section(".data")' in text
                            and '__asm__("map_put")' in text and "__attribute__((dllexport))" in text,
                            (r.returncode, r.stderr.decode("utf-8", "replace")[:300])))
            results.append(("front emits virtual-class vtable table",
                            r.returncode == 0 and "static void* g" in text and "d.vp" not in text,
                            (r.returncode, r.stderr.decode("utf-8", "replace")[:300])))
            results.append(("front mangles implicit virtual destructor as UEAA",
                            r.returncode == 0 and "??1VDerived@@UEAA@XZ" in text
                            and "??1VDerived@@QEAA@XZ" not in text,
                            (r.returncode, r.stderr.decode("utf-8", "replace")[:300])))
            if r.returncode == 0 and c_path.is_file():
                with gpu_guard.acquire("gpu", workspace=ROOT, label="test_crt_xcu.py"):
                    r = subprocess.run([str(GPU2EXE), "-c", str(c_path), "-o", str(obj)],
                                       cwd=str(work), env=env, capture_output=True, timeout=90)
                data = obj.read_bytes() if obj.is_file() else b""
                sec = find_section(data, b".CRT$XCU")
                results.append(("COFF object keeps .CRT$XCU pointer section",
                                r.returncode == 0 and sec is not None and sec[0] >= 8,
                                (r.returncode, sec, r.stderr.decode("utf-8", "replace")[:300])))
                drect = find_section(data, b".drectve")
                directives = data[drect[1]:drect[1] + drect[0]].decode("latin1", "replace") if drect else ""
                results.append(("COFF .drectve exports map_put",
                                r.returncode == 0 and "/EXPORT:map_put" in directives,
                                (r.returncode, directives, r.stderr.decode("utf-8", "replace")[:300])))

    failed = 0
    for name, ok, detail in results:
        print(f"ok      {name}" if ok else f"FAILED  {name}\n        {detail}")
        if not ok:
            failed += 1
    print(f"{len(results) - failed} of {len(results)} checks passed")
    return 0 if failed == 0 and results else 1


if __name__ == "__main__":
    sys.exit(main())
