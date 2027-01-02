"""CPU-only checks for the direct-IR front path and entry roots.

Runs build/front.cpu.exe with --ir and --ir-bundle on a small synthetic TU,
verifies the direct-IR path still lowers live functions and explicit entry
points, and confirms the normal C output path still materializes text.

    python cxx/test_front_ir_prune.py
"""
import json
import pathlib
import subprocess
import sys
import tempfile

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parent
BUILD = ROOT / "build"
sys.path.insert(0, str(ROOT / "scripts"))
import toolchain_paths


SOURCE = """#line 1 "prune_fixture.cpp"
static inline int unused_static_helper(int x) { return x + 1; }
static inline int used_static_helper(int x) { return x + 2; }
inline int used_inline_helper(int x) { return used_static_helper(x) * 2; }
int live_root(int x) { return used_inline_helper(x); }
constexpr int constant_helper(int x) { return x * 3; }
int constant_value = constant_helper(7);
static inline int DllMain(void* h, unsigned int reason, void* reserved) { return 1; }
static inline int WinMain(void* a, void* b, char* c, int n) { return 0; }
"""


def front_path():
    manifest = BUILD / "build-manifest.json"
    if manifest.is_file():
        layout = toolchain_paths.layout_from_manifest(str(manifest))
    else:
        layout = toolchain_paths.artifact_names()
    return BUILD / layout["front_cpu"]


def run(cmd, cwd, timeout=60):
    try:
        proc = subprocess.run([str(c) for c in cmd], cwd=str(cwd), capture_output=True,
                              text=True, errors="replace", timeout=timeout)
        return proc.returncode, proc.stdout, proc.stderr
    except subprocess.TimeoutExpired:
        return -1, "", "timed out after %d s" % timeout


def has_function(data, name):
    return any(fn.get("name", "").startswith(name + "@") for fn in data.get("functions", []))


def main():
    front = front_path()
    if not front.exists():
        print("missing %s; run cxx\\build.ps1 -HostOnly first" % front, file=sys.stderr)
        return 2
    with tempfile.TemporaryDirectory(prefix="front_ir_prune_") as td:
        work = pathlib.Path(td)
        src = work / "prune_fixture.cpp"
        src.write_text(SOURCE, encoding="utf-8")
        common = ["--cpu", "--all", "--export-all"]

        rc, out, err = run([front, *common, "--ir", src], work)
        if rc != 0:
            print("FAIL --ir (%d): %s %s" % (rc, out[:200], err[:200]))
            return 1
        try:
            data = json.loads(out)
        except ValueError as exc:
            print("FAIL --ir JSON: %s: %s" % (exc, out[:200]))
            return 1
        checks = [
            ("live_root", has_function(data, "live_root")),
            ("used_inline_helper", has_function(data, "used_inline_helper")),
            ("used_static_helper", has_function(data, "used_static_helper")),
            ("entry DllMain", has_function(data, "DllMain")),
            ("entry WinMain", has_function(data, "WinMain")),
            ("no validation errors", data.get("validation_errors") == 0),
            ("lowered count", data.get("functions_lowered", 0) >= 5
             and data.get("functions_lowered") == data.get("functions_total")),
        ]
        bad = [name for name, ok in checks if not ok]
        if bad:
            print("FAIL --ir checks: %s | functions=%s" % (bad, [f.get("name") for f in data.get("functions", [])]))
            return 1
        print("ok    --ir JSON report")

        bundle = work / "prune_fixture.gxir"
        rc, out, err = run([front, *common, "--ir-bundle", bundle, src], work)
        if rc != 0 or not bundle.is_file() or bundle.read_bytes()[:8] != b"GXIRBND1":
            print("FAIL --ir-bundle (%d): %s %s" % (rc, out[:200], err[:200]))
            return 1
        print("ok    --ir-bundle output")

        c_out = work / "prune_fixture.c"
        rc, out, err = run([front, *common, src, c_out], work)
        if rc != 0 or not c_out.is_file() or c_out.stat().st_size == 0:
            print("FAIL C output (%d): %s %s" % (rc, out[:200], err[:200]))
            return 1
        c_text = c_out.read_text(encoding="utf-8", errors="replace")
        if "start_" not in c_text:
            print("FAIL C output missing start_ helper")
            return 1
        print("ok    C materialization path")
    print("all passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
