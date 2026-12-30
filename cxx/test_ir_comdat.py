"""Multi-TU direct C++ IR COMDAT test: inline/template functions and inline data.

    python cxx/test_ir_comdat.py

Compiles two translation units that define the same inline function, function
template specialization, and inline variable through front --ir-bundle and
gpu2exe --from-ir -c, links both objects (with lld-link when available), and
checks the program exit code.
"""
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parent
BUILD = ROOT / "build"
sys.path.insert(0, str(ROOT / "scripts"))
import toolchain_paths


def msvc_env():
    vswhere = pathlib.Path(os.environ["ProgramFiles(x86)"]) / "Microsoft Visual Studio/Installer/vswhere.exe"
    vs = subprocess.run([str(vswhere), "-latest", "-products", "*", "-property", "installationPath"],
                        capture_output=True, text=True).stdout.strip()
    out = subprocess.run(f'"{vs}\\VC\\Auxiliary\\Build\\vcvars64.bat" >nul 2>&1 && set',
                         shell=True, capture_output=True, text=True).stdout
    env = dict(l.split("=", 1) for l in out.splitlines() if "=" in l)
    for k, v in os.environ.items():
        if k.lower() not in {x.lower() for x in env}:
            env[k] = v
    return env


def run(cmd, env, cwd, timeout=60):
    p = subprocess.run([str(c) for c in cmd], cwd=str(cwd), env=env, capture_output=True, timeout=timeout)
    return p.returncode, (p.stdout + p.stderr).replace(b"\r\n", b"\n").decode("utf-8", "replace")


TU_A = """inline int twice(int x) { return x * 2; }
template<class T> T add(T a, T b) { return a + b; }
inline int shared_data = 40;
int main() { int r = twice(7) + add(2, 3) + shared_data; return r == 59 ? 0 : 1; }
"""

TU_B = """inline int twice(int x) { return x * 2; }
template<class T> T add(T a, T b) { return a + b; }
inline int shared_data = 40;
int other() { return twice(3) + add(1, 3) + shared_data; }
"""


def main():
    front = BUILD / "front.cpu.exe"
    gpu2exe = toolchain_paths.exe_path(BUILD)
    for f in (front, gpu2exe):
        if not f.exists():
            print("missing %s" % f, file=sys.stderr)
            return 2
    env = msvc_env()
    cl = shutil.which("cl.exe", path=env.get("PATH") or env.get("Path")) or "cl.exe"
    lld = shutil.which("lld-link.exe") or shutil.which("lld-link")
    guard = None
    if "--no-global-guard" not in sys.argv:
        try:
            import gpu_guard
            guard = gpu_guard.acquire("gpu", workspace=ROOT, label="cxx/test_ir_comdat.py")
            guard.__enter__()
        except Exception:
            guard = None
    try:
        with tempfile.TemporaryDirectory(prefix="g2e_ir_comdat_") as td:
            work = pathlib.Path(td)
            objs = []
            for name, text in (("a", TU_A), ("b", TU_B)):
                src = work / (name + ".cpp")
                src.write_text(text, encoding="utf-8")
                pre = work / (name + ".i")
                p = subprocess.run([cl, "/nologo", "/std:c++17", "/D_HAS_EXCEPTIONS=0", "/EP", str(src)],
                                   cwd=str(work), env=env, capture_output=True, timeout=60)
                if p.returncode != 0 or not p.stdout:
                    print("FAIL cl /EP %s: %s" % (name, p.stderr.decode("utf-8", "replace")[:300]))
                    return 1
                pre.write_bytes(p.stdout)
                bundle = work / (name + ".gxir")
                obj = work / (name + ".obj")
                rc, log = run([front, "--cpu", "--ir-bundle", bundle, pre], env, work)
                if rc != 0 or not bundle.exists():
                    print("FAIL front --ir-bundle %s (%d): %s" % (name, rc, log[:300]))
                    return 1
                rc, log = run([gpu2exe, "-c", "--from-ir", bundle, "-o", obj], env, work)
                if rc != 0 or not obj.exists():
                    print("FAIL gpu2exe --from-ir -c %s (%d): %s" % (name, rc, log[:300]))
                    return 1
                objs.append(obj)
            exe = work / "ir_comdat.exe"
            if lld:
                libpaths = ["/LIBPATH:" + p for p in (env.get("LIB") or env.get("Lib") or "").split(";") if p]
                rc, log = run([lld, "/nologo", "/subsystem:console", "/entry:mainCRTStartup",
                               "/out:" + str(exe), *objs, "libcmt.lib", *libpaths], env, work)
                linker = "lld-link"
            else:
                rc, log = run([gpu2exe, *objs, "-o", exe, "-llibcpmt"], env, work)
                linker = "gpu2exe"
            if rc != 0 or not exe.exists():
                print("FAIL link (%s, %d): %s" % (linker, rc, log[:400]))
                return 1
            rc, out = run([exe], env, work)
            ok = rc == 0
            print(("ok    " if ok else "FAIL  ") + "multi-TU inline/template/inline-var COMDAT (%s) rc=%d" % (linker, rc))
            return 0 if ok else 1
    finally:
        if guard is not None:
            guard.__exit__(None, None, None)


if __name__ == "__main__":
    sys.exit(main())
