"""Direct-IR dllexport regression: a direct-IR object with a dllexport symbol
must carry a COFF .drectve /EXPORT directive, so linking needs no extra /EXPORT.

    python cxx/test_directir_dllexport.py
"""
import os
import pathlib
import subprocess
import sys

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parent
BUILD = ROOT / "build"
WORK = BUILD / "directir_dllexport"
sys.path.insert(0, str(ROOT / "scripts"))
import toolchain_paths


def msvc_env():
    vswhere = pathlib.Path(os.environ["ProgramFiles(x86)"]) / "Microsoft Visual Studio/Installer/vswhere.exe"
    vs = subprocess.run([str(vswhere), "-latest", "-products", "*", "-property", "installationPath"],
                        capture_output=True, text=True).stdout.strip()
    out = subprocess.run(f'"{vs}\\VC\\Auxiliary\\Build\\vcvars64.bat" >nul 2>&1 && set',
                         shell=True, capture_output=True, text=True).stdout
    return dict(l.split("=", 1) for l in out.splitlines() if "=" in l)


def run(cmd, env, cwd, timeout=60):
    p = subprocess.run([str(c) for c in cmd], cwd=str(cwd), env=env, capture_output=True, timeout=timeout)
    return p.returncode, (p.stdout + p.stderr).decode("utf-8", "replace")


def main():
    front = BUILD / "front.cpu.exe"
    gpu2exe = toolchain_paths.exe_path(BUILD)
    for f in (front, gpu2exe):
        if not f.exists():
            print("missing %s" % f, file=sys.stderr)
            return 2
    WORK.mkdir(parents=True, exist_ok=True)
    env = msvc_env()
    os.environ["PATH"] = env.get("Path", env.get("PATH", ""))
    src = WORK / "dllexport.cpp"
    src.write_text("__declspec(dllexport) int add(int a, int b) { return a + b; }\n", encoding="utf-8")
    pre = WORK / "dllexport.i"
    bundle = WORK / "dllexport.gxir"
    obj = WORK / "dllexport.obj"
    p = subprocess.run(["cl", "/nologo", "/std:c++17", "/D_HAS_EXCEPTIONS=0", "/EP", str(src)],
                       cwd=str(WORK), env=env, capture_output=True, timeout=60)
    if p.returncode != 0 or not p.stdout:
        print("cl /EP failed: " + p.stderr.decode("utf-8", "replace")[:200])
        return 1
    pre.write_bytes(p.stdout)
    rc, log = run([front, "--cpu", "--ir-bundle", bundle, pre], env, WORK, 60)
    if rc != 0 or not bundle.exists():
        print("front --ir-bundle failed (%d): %s" % (rc, log[:240]))
        return 1
    rc, log = run([gpu2exe, "-c", "--from-ir", bundle, "-o", obj], env, WORK, 60)
    if rc != 0 or not obj.exists():
        print("gpu2exe --from-ir -c failed (%d): %s" % (rc, log[:240]))
        return 1
    vs = env.get("VSINSTALLDIR") or ""
    dumpbin = None
    for root in (os.environ.get("ProgramFiles(x86)", ""), os.environ.get("ProgramFiles", "")):
        for cand in pathlib.Path(root).rglob("dumpbin.exe"):
            dumpbin = cand
            break
        if dumpbin:
            break
    if dumpbin is None:
        print("dumpbin not found", file=sys.stderr)
        return 2
    rc, out = run([dumpbin, "/directives", obj], env, WORK, 60)
    if "/EXPORT:" not in out:
        print("FAIL: no /EXPORT directive in .drectve:\n" + out)
        return 1
    print("PASS: direct-IR object carries .drectve /EXPORT")
    return 0


if __name__ == "__main__":
    sys.exit(main())