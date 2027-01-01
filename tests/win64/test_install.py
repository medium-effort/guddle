"""Checks the optional portable self-install commands.

    python tests/win64/test_install.py

Every install and uninstall here runs with --prefix <temp folder> --no-path, so
the real %LOCALAPPDATA% and the real HKCU\\Environment\\Path are never changed.
Artifact role names come from build-manifest.json (single tool-stem layout).
"""
import ctypes
import hashlib
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import winreg

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import toolchain_paths

GPU2EXE = toolchain_paths.exe_path(ROOT / "build")

try:
    ctypes.windll.kernel32.SetErrorMode(3)  # no Windows crash popups from child processes
except Exception:
    pass


def read_user_path():
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, "Environment", 0, winreg.KEY_READ) as key:
            value, kind = winreg.QueryValueEx(key, "Path")
            return value, kind
    except FileNotFoundError:
        return None


def run(exe, *args, env=None):
    r = subprocess.run([str(exe), *args], capture_output=True, text=True, errors="replace",
                       timeout=60, env=env)
    return r.returncode, r.stdout + r.stderr


def file_entry(path):
    data = path.read_bytes()
    return {"sha256": hashlib.sha256(data).hexdigest(), "size": len(data)}


def bundle_roles(stem, rt_name=None):
    if stem.lower() == "gpu2exe":
        front, front_cpu = "front.exe", "front.cpu.exe"
    else:
        front, front_cpu = stem + "_front.exe", stem + "_front_cpu.exe"
    return {
        "tool": stem + ".exe",
        "compiler": stem + ".exe",
        "driver": stem + "_driver.exe",
        "front": front,
        "front_cpu": front_cpu,
        "rt_lib": rt_name or (stem + "_rt.lib"),
    }


def write_manifest(bin_dir, stem, roles, file_names):
    files = {}
    for rel in file_names:
        p = bin_dir / rel
        if p.is_file():
            files[rel] = file_entry(p)
    manifest = {"schema": 1, "tool_stem": stem, "roles": roles, "files": files}
    (bin_dir / "build-manifest.json").write_text(json.dumps(manifest, indent=2) + "\n",
                                                encoding="utf-8")
    return bin_dir / "build-manifest.json"


def make_bundle(base, name, full=True, repo_layout=False, driver="compiler_driver.py"):
    bundle = base / name
    bin_dir = bundle / "build" if repo_layout else bundle
    bin_dir.mkdir(parents=True)
    stem = pathlib.Path(name).stem
    exe = bin_dir / f"{name}.exe"
    shutil.copy2(GPU2EXE, exe)
    roles = bundle_roles(stem)
    tracked = [exe.name]
    if full:
        payloads = {
            "driver": b"native-driver-binary-v1",
            "front": b"front-binary-v1",
            "front_cpu": b"front-cpu-binary-v1",
            "rt_lib": b"runtime-lib-v1",
        }
        for role in ("driver", "front", "front_cpu", "rt_lib"):
            p = bin_dir / roles[role]
            p.write_bytes(payloads[role])
            tracked.append(p.name)
        inc = bundle / "include" if repo_layout else bin_dir / "include"
        (inc / "sub").mkdir(parents=True)
        (inc / "top.h").write_text("#define TOP 1\n", encoding="utf-8")
        (inc / "sub" / "nested.h").write_text("#define NESTED 2\n", encoding="utf-8")
        mingw = bundle / "mingw" if repo_layout else bin_dir / "mingw"
        (mingw / "include").mkdir(parents=True)
        (mingw / "include" / "stdio.h").write_text("/* fake stdio */\n", encoding="utf-8")
        scripts = bundle / "scripts"
        if repo_layout:
            scripts.mkdir(parents=True)
            if driver:
                (scripts / driver).write_text("print('repo driver')\n", encoding="utf-8")
                (scripts / "toolchain_paths.py").write_text("print('repo toolchain')\n",
                                                            encoding="utf-8")
        else:
            if driver:
                (bin_dir / "compiler_driver.py").write_text("print('flat driver')\n",
                                                             encoding="utf-8")
                (bin_dir / "toolchain_paths.py").write_text("print('flat toolchain')\n",
                                                             encoding="utf-8")
        # Include hashed role/support files in the manifest.
        for p in bin_dir.iterdir():
            if p.is_file() and p.name != "build-manifest.json":
                tracked.append(p.name)
        write_manifest(bin_dir, stem, roles, tracked)
    return exe


def manifest_lines(prefix):
    text = (prefix / "install-manifest.txt").read_text(encoding="utf-8")
    return [line for line in text.splitlines() if line]


def check_help(t, results):
    bundle = t / "help bundle"
    exe = make_bundle(bundle, "renamed-tool", full=False)
    rc, out = run(exe, "--help")
    results.append(("main help uses the executable name", rc == 0 and "renamed-tool install" in out and
                    "renamed-tool uninstall" in out and "Programs\\renamed-tool" in out, out[:500]))
    rc, out = run(exe, "install", "--help")
    results.append(("install help names the computed hybrid driver",
                    rc == 0 and "Usage: renamed-tool install" in out and "--prefix <dir>" in out and
                    "--no-path" in out and "Programs\\renamed-tool" in out and
                    "renamed-tool_driver.exe" in out and "hybrid compiler driver" in out,
                    out[:600]))
    rc, out = run(exe, "uninstall", "--help")
    results.append(("uninstall help", rc == 0 and "Usage: renamed-tool uninstall" in out and "--prefix <dir>" in out and
                    "Programs\\renamed-tool" in out, out[:500]))
    rc, out = run(exe, "install", "--prefix")
    results.append(("missing --prefix value is rejected", rc != 0 and "--prefix" in out, out[:300]))
    rc, out = run(exe, "install", "--bogus", "--no-path")
    results.append(("unknown option is rejected", rc != 0 and "unknown option" in out, out[:300]))
    root = pathlib.Path(tempfile.gettempdir()).anchor
    rc, out = run(exe, "install", "--prefix", root, "--no-path")
    results.append(("drive root prefix is rejected", rc != 0 and "drive root" in out, out[:300]))
    rc, out = run(exe, "uninstall", "--prefix", root, "--no-path")
    results.append(("drive root uninstall is rejected", rc != 0 and "drive root" in out, out[:300]))


def check_full_install(t, results, before_path):
    bundle = t / "bundle with space" / "mytool"
    exe = make_bundle(t / "bundle with space", "mytool", full=True)
    roles = bundle_roles("mytool")
    prefix = t / "installed app"
    rc, out = run(exe, "install", "--prefix", str(prefix), "--no-path")
    expected = ["mytool.exe", roles["driver"], roles["front"], roles["front_cpu"],
                roles["rt_lib"], "compiler_driver.py", "toolchain_paths.py",
                "build-manifest.json", "include/top.h", "include/sub/nested.h",
                "mingw/include/stdio.h", "install-manifest.txt"]
    contents_ok = True
    for rel in expected:
        if not (prefix / rel).is_file():
            contents_ok = False
    for rel, src in (("mytool.exe", exe), (roles["driver"], bundle / roles["driver"]),
                     (roles["front"], bundle / roles["front"]),
                     (roles["front_cpu"], bundle / roles["front_cpu"]),
                     (roles["rt_lib"], bundle / roles["rt_lib"]),
                     ("compiler_driver.py", bundle / "compiler_driver.py"),
                     ("toolchain_paths.py", bundle / "toolchain_paths.py")):
        if not (prefix / rel).is_file() or (prefix / rel).read_bytes() != src.read_bytes():
            contents_ok = False
    lines = manifest_lines(prefix) if (prefix / "install-manifest.txt").is_file() else []
    file_lines = [line for line in lines if line.startswith("file=")]
    manifest_ok = (lines[:1] == ["self-install-manifest 1"] and "stem=mytool" in lines and "dir=include" in lines and
                   "dir=mingw" in lines and "file=include/sub/nested.h" in lines and
                   "file=mingw/include/stdio.h" in lines and "file=build-manifest.json" in lines and
                   ("file=" + roles["driver"]) in lines and
                   len(file_lines) == len(set(file_lines)) and len(file_lines) == 11)
    results.append(("full install copies manifest role artifacts and python fallback",
                    rc == 0 and contents_ok and manifest_ok and
                    "PATH not changed (--no-path)" in out and read_user_path() == before_path, out[:1000]))

    verify_rc, verify_out = run(prefix / "mytool.exe", "--verify-install", "--prefix", str(prefix))
    verify_ok = (verify_rc == 0 and
                 all(("OK   " + name) in verify_out for name in
                     (roles["driver"], roles["front"], roles["front_cpu"], roles["rt_lib"])))
    results.append(("verify-install checks manifest role artifacts", verify_ok,
                    (verify_rc, verify_out[:800])))

    # Reinstall over an existing install updates files and keeps the manifest unique.
    front_path = bundle / roles["front"]
    front_path.write_bytes(b"front-binary-v2")
    manifest_path = bundle / "build-manifest.json"
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    manifest["files"][roles["front"]] = file_entry(front_path)
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    rc2, out2 = run(exe, "install", "--prefix", str(prefix), "--no-path")
    lines2 = manifest_lines(prefix)
    file_lines2 = [line for line in lines2 if line.startswith("file=")]
    updated = (prefix / roles["front"]).read_bytes() == b"front-binary-v2"
    results.append(("reinstall updates files and deduplicates the manifest",
                    rc2 == 0 and updated and len(file_lines2) == len(set(file_lines2)) == 11 and
                    read_user_path() == before_path, out2[:800]))

    # Running install from the installed copy itself (source and target are the same folder) succeeds.
    rc3, out3 = run(prefix / "mytool.exe", "install", "--prefix", str(prefix), "--no-path")
    results.append(("reinstall from the installed folder", rc3 == 0 and "in place: mytool.exe" in out3 and
                    (prefix / roles["front"]).read_bytes() == b"front-binary-v2" and
                    read_user_path() == before_path, out3[:800]))

    rc4, out4 = run(exe, "uninstall", "--prefix", str(prefix), "--no-path")
    results.append(("uninstall removes installed files and the folder",
                    rc4 == 0 and not prefix.exists() and "Removed 11 installed files" in out4 and
                    read_user_path() == before_path, out4[:800]))
    rc5, out5 = run(exe, "uninstall", "--prefix", str(prefix), "--no-path")
    results.append(("uninstall on a missing folder is harmless",
                    rc5 == 0 and "Nothing installed" in out5 and read_user_path() == before_path, out5[:300]))


def check_safe_uninstall(t, results, before_path):
    bundle = t / "safe bundle"
    exe = make_bundle(bundle, "safetool", full=True)
    roles = bundle_roles("safetool")
    prefix = t / "safe install"
    rc, out = run(exe, "install", "--prefix", str(prefix), "--no-path")
    if rc != 0:
        results.append(("safe uninstall setup", False, out[:500]))
        return
    user_file = prefix / "user-notes.txt"
    user_file.write_text("keep me\n", encoding="utf-8")
    rc, out = run(exe, "uninstall", "--prefix", str(prefix), "--no-path")
    installed_gone = not any((prefix / name).exists() for name in
                             ("safetool.exe", roles["driver"], roles["front"], roles["front_cpu"],
                              roles["rt_lib"], "compiler_driver.py", "toolchain_paths.py",
                              "include", "mingw", "install-manifest.txt"))
    results.append(("uninstall keeps files it did not install",
                    rc == 0 and installed_gone and user_file.read_text(encoding="utf-8") == "keep me\n" and
                    "kept non-empty folder" in out and read_user_path() == before_path, out[:800]))

    plain = t / "plain folder"
    plain.mkdir()
    (plain / "important.txt").write_text("do not delete\n", encoding="utf-8")
    rc2, out2 = run(exe, "uninstall", "--prefix", str(plain), "--no-path")
    results.append(("uninstall leaves a folder without a manifest untouched",
                    rc2 == 0 and (plain / "important.txt").read_text(encoding="utf-8") == "do not delete\n" and
                    "No install manifest" in out2 and read_user_path() == before_path, out2[:500]))


def check_sparse_and_repo_bundle(t, results, before_path):
    sparse = make_bundle(t / "sparse bundle", "bare", full=False)
    prefix = t / "bare install"
    rc, out = run(sparse, "install", "--prefix", str(prefix), "--no-path")
    skipped_ok = all(text in out for text in ("skipped (not found): front.exe", "skipped (not found): front.cpu.exe",
                                              "skipped (not found): bare_driver.exe",
                                              "skipped (not found): *_rt.lib", "skipped (not found): include\\",
                                              "skipped (not found): mingw\\",
                                              "skipped (not found): compiler_driver.py",
                                              "skipped (not found): toolchain_paths.py"))
    results.append(("missing optional files are reported and skipped",
                    rc == 0 and skipped_ok and (prefix / "bare.exe").is_file() and
                    (prefix / "install-manifest.txt").is_file() and not (prefix / "front.exe").exists(), out[:1000]))

    repo = make_bundle(t / "repo bundle", "repotool", full=True, repo_layout=True, driver="compiler_driver.py")
    repo_root = t / "repo bundle" / "repotool"
    (repo_root / "scripts" / "gpu2exe_driver.py").write_text("print('old name')\n", encoding="utf-8")
    prefix2 = t / "repo install"
    rc2, out2 = run(repo, "install", "--prefix", str(prefix2), "--no-path")
    repo_roles = bundle_roles("repotool")
    results.append(("repository layout finds manifest roles, include, mingw and scripts",
                    rc2 == 0 and (prefix2 / "include" / "sub" / "nested.h").is_file() and
                    (prefix2 / "mingw" / "include" / "stdio.h").is_file() and
                    (prefix2 / repo_roles["driver"]).is_file() and
                    (prefix2 / repo_roles["front_cpu"]).is_file() and
                    (prefix2 / "compiler_driver.py").read_text(encoding="utf-8") == "print('repo driver')\n" and
                    (prefix2 / "toolchain_paths.py").read_text(encoding="utf-8") == "print('repo toolchain')\n" and
                    (prefix2 / "repotool.exe").is_file(), out2[:1000]))

    old_only = make_bundle(t / "old driver bundle", "oldtool", full=True, repo_layout=True, driver="")
    old_root = t / "old driver bundle" / "oldtool"
    (old_root / "scripts" / "gpu2exe_driver.py").write_text("print('legacy driver')\n", encoding="utf-8")
    prefix3 = t / "old driver install"
    rc3, out3 = run(old_only, "install", "--prefix", str(prefix3), "--no-path")
    results.append(("gpu2exe_driver.py fallback is copied as compiler_driver.py",
                    rc3 == 0 and (prefix3 / "compiler_driver.py").read_text(encoding="utf-8") ==
                    "print('legacy driver')\n" and "skipped (not found): toolchain_paths.py" in out3,
                    out3[:800]))
    results.append(("registry was not modified by any install test", read_user_path() == before_path, ""))


def run_checks():
    results = []
    before_path = read_user_path()
    with tempfile.TemporaryDirectory(prefix="install test ") as td:
        t = pathlib.Path(td)
        check_help(t, results)
        check_full_install(t, results, before_path)
        check_safe_uninstall(t, results, before_path)
        check_sparse_and_repo_bundle(t, results, before_path)

    if GPU2EXE.is_file():
        rc_h, out_h = run(GPU2EXE, "--help")
        rc_v, out_v = run(GPU2EXE, "--version")
        results.append(("normal gpu2exe help and version still work",
                        rc_h == 0 and "install" in out_h and "uninstall" in out_h and rc_v == 0 and out_v.strip() != "",
                        out_h[:300] + out_v[:120]))
    failed = 0
    for name, ok, detail in results:
        print(f"ok      {name}" if ok else f"FAILED  {name}\n        {detail}")
        failed += not ok
    print(f"{len(results) - failed} of {len(results)} checks passed")
    return 1 if failed else 0


def main():
    if not GPU2EXE.is_file():
        print(f"missing {GPU2EXE}; build the project first")
        return 1
    return run_checks()


if __name__ == "__main__":
    sys.exit(main())
