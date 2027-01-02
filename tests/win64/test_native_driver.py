"""Parity and fake-tool tests for the native compiler driver scaffold.

Compares gpu2exe_driver.exe / gpu2exe_driver_selftest.exe against the Python
scripts/compiler_driver.py reference using fake gpu2exe/front/cl tools. No GPU,
nvcc or Visual Studio is required (fake tools are Python scripts run with
GPU2EXE_PYTHON=sys.executable).

Build first (host-only cl, seconds):
    driver\\build.ps1

Run:
    python tests\\win64\\test_native_driver.py
"""
import contextlib
import hashlib
import json
import os
import pathlib
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[2]
PY = sys.executable
PY_DRIVER = ROOT / "scripts" / "compiler_driver.py"
DRIVER = ROOT / "build" / "gpu2exe_driver.exe"
SELFTEST = ROOT / "build" / "gpu2exe_driver_selftest.exe"

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from test_hybrid_driver import FAKE_TOOL  # noqa: E402

# The shared fake tool logs concurrent tool calls through a lock-file helper with
# an unlocked fallback. Replace its append_log with a non-blocking retry lock and
# a single O_APPEND write so parallel parity runs cannot lose or tear log lines.
_APPEND_START = FAKE_TOOL.index("def append_log(")
_MAIN_START = FAKE_TOOL.index("def main():")
_ROBUST_APPEND_LOG = r'''def append_log(log_path, record):
    import msvcrt
    import time
    line = (json.dumps(record) + "\n").encode("utf-8")
    lock_path = log_path + ".lock"
    deadline = time.time() + 30.0
    lock_handle = open(lock_path, "a+b")
    try:
        lock_handle.seek(0, os.SEEK_END)
        if lock_handle.tell() == 0:
            lock_handle.write(b"\0")
            lock_handle.flush()
        while True:
            lock_handle.seek(0)
            try:
                msvcrt.locking(lock_handle.fileno(), msvcrt.LK_NBLCK, 1)
                break
            except OSError:
                if time.time() >= deadline:
                    raise
                time.sleep(0.005)
        try:
            fd = os.open(log_path, os.O_APPEND | os.O_CREAT | os.O_WRONLY, 0o666)
            try:
                os.write(fd, line)
            finally:
                os.close(fd)
        finally:
            lock_handle.seek(0)
            msvcrt.locking(lock_handle.fileno(), msvcrt.LK_UNLCK, 1)
    finally:
        lock_handle.close()


'''
FAKE_TOOL = FAKE_TOOL[:_APPEND_START] + _ROBUST_APPEND_LOG + FAKE_TOOL[_MAIN_START:]

sys.path.insert(0, str(ROOT / "scripts"))
import compiler_driver as cd  # noqa: E402


def fake_pch_bytes():
    payload = b"x"
    head = bytearray()
    head += b"GXPCH001"
    head += struct.pack("<II", 1, 0x01020304)
    head += struct.pack("<9I", 0, 0, 0, 0, 0, 0, 0, 0, 0)
    head += struct.pack("<QQQ", len(payload), 0, 0)
    head += struct.pack("<5I", 1, 1, 1, 1, 0)
    head += struct.pack("<10I", 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    head += struct.pack("<4I", 0, 0, 0, 0)
    head += bytes([0, 0, 0, 0])
    head += struct.pack("<Q", 0)
    head += struct.pack("<I", 0)
    return bytes(head) + payload


@contextlib.contextmanager
def chdir(path):
    old = os.getcwd()
    os.chdir(str(path))
    try:
        yield
    finally:
        os.chdir(old)


def run_selftest(args, cwd, env=None):
    proc = subprocess.run([str(SELFTEST)] + args, cwd=str(cwd), env=env, capture_output=True,
                          text=True, errors="replace", timeout=60)
    return proc


def selftest_json(args, cwd, env=None):
    proc = run_selftest(args, cwd, env)
    if proc.returncode != 0:
        raise RuntimeError("selftest failed rc=%s args=%s stderr=%s stdout=%s" % (
            proc.returncode, args, proc.stderr, proc.stdout))
    return json.loads(proc.stdout)


def clean_env(extra=None):
    env = dict(os.environ)
    for key in ("GPU2EXE", "GPU2EXE_EXE", "GPU2EXE_FRONT", "GPU2EXE_FRONT_EXE",
                "GPU2EXE_FRONT_CPU", "GPU2EXE_FRONT_GPU", "GPU2EXE_GPU_FRONT_EXE",
                "GPU2EXE_GPU_FRONT", "GPU2EXE_CL", "GPU2EXE_CL_EXE", "GPU2EXE_DRIVER_STATE",
                "GPU2EXE_STATE_FILE", "CPU_O2_TUS", "GPU2EXE_CPU_O2_TUS", "GPU2EXE_GUARD_HELD",
                "GPU2EXE_OBJ_CACHE", "GPU2EXE_OBJ_CACHE_LIMIT_MB",
                "GPU2EXE_OBJ_CACHE_LIMIT_BYTES", "GPU2EXE_OBJ_CACHE_DIR",
                "GPU2EXE_DRIVER_PROFILE", "GPU2EXE_DRIVER_PROFILE_PCH", "GPU2EXE_DRIVER",
                "GPU2EXE_TOOL_NAME", "GPU2EXE_EXE_NAME", "GPU2EXE_RT_LIB_NAME",
                "GPU2EXE_ROOT"):
        env.pop(key, None)
    if extra:
        env.update(extra)
    return env


class Harness:
    def __init__(self, base):
        self.base = base
        self.tools = base / "tools"
        self.tools.mkdir()
        for name in ("gpu2exe", "front", "front_gpu", "cl"):
            (self.tools / (name + ".py")).write_text(FAKE_TOOL, encoding="utf-8")
        self.log = base / "fake_log.jsonl"
        self.config = base / "fake_config.json"
        self.tmp = base / "tmp"
        self.tmp.mkdir()

    def clear(self):
        for p in (self.log, pathlib.Path(str(self.log) + ".lock")):
            try:
                p.unlink()
            except OSError:
                pass

    def read_log(self):
        if not self.log.is_file():
            return []
        return [json.loads(ln) for ln in self.log.read_text(encoding="utf-8").splitlines()
                if ln.strip()]

    def write_config(self, config):
        self.config.write_text(json.dumps(config), encoding="utf-8")

    def env(self, extra=None):
        env = clean_env(extra)
        env["TEMP"] = str(self.tmp)
        env["TMP"] = str(self.tmp)
        env["FAKE_TOOL_LOG"] = str(self.log)
        env["FAKE_TOOL_CONFIG"] = str(self.config)
        env["PYTHONIOENCODING"] = "utf-8"
        env["GPU2EXE_PYTHON"] = PY
        return env

    def compile(self, driver, cwd, state, args, config=None, driver_opts=None,
                work_dir=None, use_cache=False, env_extra=None):
        self.clear()
        self.write_config(config if config is not None else {})
        if driver == "python":
            cmd = [PY, str(PY_DRIVER)]
        else:
            cmd = [str(DRIVER)]
        cmd += [
            "--gpu2exe", str(self.tools / "gpu2exe.py"),
            "--front", str(self.tools / "front.py"),
            "--front-gpu", str(self.tools / "front_gpu.py"),
            "--cl", str(self.tools / "cl.py"),
            "--state-file", str(state),
            "--no-guard",
        ]
        if not use_cache:
            cmd.append("--no-obj-cache")
        if work_dir is not None:
            cmd += ["--work-dir", str(work_dir)]
        if driver_opts:
            cmd += list(driver_opts)
        cmd += list(args)
        call_env = dict(env_extra or {})
        if driver == "python":
            call_env.setdefault("GPU2EXE_DRIVER", "python")
        proc = subprocess.run(cmd, cwd=str(cwd), env=self.env(call_env), capture_output=True,
                              text=True, errors="replace", timeout=60)
        calls = self.read_log()
        records = []
        if state.is_file():
            records = [json.loads(ln) for ln in state.read_text(encoding="utf-8").splitlines()
                       if ln.strip()]
        return proc, calls, records


TMP_RE = re.compile(r"gpu2exe_driver_[^\\/\s\"']+")
PCH_RE = re.compile(r"gpu2exe_pch_[^\\/\s\"']+")
TMPPID_RE = re.compile(r"\.tmp\.\d+")


def normalize_paths_token(value):
    value = TMP_RE.sub("gpu2exe_driver_X", value)
    value = PCH_RE.sub("gpu2exe_pch_X", value)
    value = TMPPID_RE.sub(".tmp.PID", value)
    value = re.sub(r"(gpu2exe_driver_X[\\/])b\d{4}", r"\1bXXXX", value)
    value = re.sub(r"pch_[^\\/\s\"']+(?=[\\/])", "pch_X", value)
    return value


def normalize_calls(calls):
    out = []
    for rec in calls:
        if rec.get("tool") == "emit_trace":
            out.append({
                "tool": "emit_trace",
                "event": rec.get("event"),
                "name": rec.get("name"),
                "input": normalize_paths_token(str(rec.get("input", ""))),
                "output": normalize_paths_token(str(rec.get("output", ""))),
            })
            continue
        argv = [normalize_paths_token(a) for a in rec.get("argv", [])]
        out.append({"tool": rec.get("tool"), "argv": argv})
    return out


def normalize_record(rec):
    out = {}
    for key, value in rec.items():
        if key in ("ts", "seconds"):
            continue
        out[key] = value
    out["seconds_keys"] = sorted((rec.get("seconds") or {}).keys())
    return out


def normalize_text(text):
    text = normalize_paths_token(text)
    lines = [ln for ln in text.splitlines() if not ln.startswith("gpu2exe-driver: kept temp dir")]
    return "\n".join(lines)


def sorted_lines(text):
    return sorted(normalize_text(text).splitlines())


def main():
    results = []

    def check(name, ok, detail=""):
        results.append((name, bool(ok), detail))

    if not DRIVER.is_file() or not SELFTEST.is_file():
        print("SKIP: build driver first with driver\\build.ps1 (%s missing)" % DRIVER)
        return 0

    with tempfile.TemporaryDirectory(prefix="g2e_native_driver_") as temp:
        base = pathlib.Path(temp)
        h = Harness(base)

        # --- 1. Argument / TU-list parity through the selftest exe. ---
        work = base / "args_work"
        (work / "src").mkdir(parents=True)
        (work / "include").mkdir()
        (work / "src" / "foo.cpp").write_text("int foo() { return 1; }\n", encoding="utf-8")
        (work / "src" / "bar.c").write_text("int bar(void) { return 2; }\n", encoding="utf-8")
        (work / "src" / "bler_conditioner.cpp").write_text("int b() { return 3; }\n", encoding="utf-8")
        (work / "names.txt").write_text("# comment\nfoo.cpp\nbler_conditioner.cpp\n", encoding="utf-8")
        (work / "flags.rsp").write_text('"/std:c++20" /EHsc "/DNAME=hello world"\n', encoding="utf-8")

        arg_cases = [
            ["--direct-ir", "/nologo", "/c", "/Fofoo.obj", "/std:c++20", "/EHsc", "/MT",
             "/D_ITERATOR_DEBUG_LEVEL=2", "src/foo.cpp"],
            ["/c", "/Fo:outdir\\", "/Iinclude", "/Iattached", "/D", "X=1", "/DY=2", "/FI",
             "pre.hpp", "/FIattached.hpp", "/std:c17", "/std:clatest", "/TC", "/TP", "/MP",
             "/showIncludes", "src/bar.c", "src/foo.cpp"],
            ["/c", "/FoC:\\ignored.obj", "/Fe:ignored.exe", "/Fdignored.pdb", "/E", "/EP", "/P",
             "src/foo.cpp"],
            ["--no-default-cpu-o2", "--cpu-o2-list", "bler_conditioner.cpp,src/bar.c;foo.cpp",
             "/c", "src/bler_conditioner.cpp", "src/foo.cpp"],
            ["--cpu-o2-list", "@names.txt", "/c", "src/bler_conditioner.cpp"],
            ["--timeout", "5", "--front-timeout", "2", "/c", "src/foo.cpp"],
            ["--no-obj-cache", "--obj-cache-limit-mb", "128", "--obj-cache-limit-bytes", "1024",
             "--obj-cache-dir", "cache_custom", "/c", "src/foo.cpp"],
            ["--no-abi-normalize", "--jobs", "3", "--gpu-batch-size", "5",
             "--max-gpu-c-bytes", "123", "--max-gpu-preprocessed-bytes", "456",
             "--steal-min-bytes", "7", "--work-steal", "/c", "src/foo.cpp"],
            ["--", "--weird-flag", "src/foo.cpp"],
            ["@flags.rsp", "/c", "src/foo.cpp"],
            ["/c", "/Fooutdir\\", "src/foo.cpp", "src/bar.c"],
        ]
        for idx, case in enumerate(arg_cases):
            with chdir(work):
                py_opts, py_cl = cd.parse_driver_args(list(case))
                py_info = cd.parse_cl_args(py_cl)
                py_norm = cd.normalize_cl_flags(py_info["flags"], py_opts["normalize_abi"])
                py_force = cd.force_o2(py_norm)
                py_gpu = cd.translate_gpu_c_flags(py_info["flags"])
                py_items = []
                for src in py_info["sources"]:
                    py_items.append({
                        "source": src,
                        "kind": cd.source_kind(src, py_info),
                        "obj": cd.output_path_for(src, py_info["out_spec"], len(py_info["sources"])),
                        "display": cd.display_tu(src),
                        "cpu_o2": cd.is_cpu_o2(src, py_opts["cpu_o2"]),
                    })
            proc = run_selftest(["args"] + list(case), work, env=clean_env())
            native = json.loads(proc.stdout) if proc.stdout.strip() else {}
            py_json = json.loads(json.dumps({
                "opts": py_opts,
                "cl_info": {k: py_info[k] for k in (
                    "sources", "flags", "out_spec", "show_includes", "is_compile",
                    "force_cpp", "force_c")},
                "normalized_flags": py_norm,
                "force_o2_flags": py_force,
                "gpu_c_flags": py_gpu,
                "items": py_items,
            }, sort_keys=True))
            check("args case %d rc 0" % idx, proc.returncode == 0, proc.stderr)
            for key in ("opts", "cl_info", "normalized_flags", "force_o2_flags", "gpu_c_flags",
                        "items"):
                check("args case %d %s parity" % (idx, key),
                      native.get(key) == py_json.get(key),
                      "python=%r native=%r" % (py_json.get(key), native.get(key)))

        # CPU_O2_TUS env parity.
        with chdir(work):
            old = os.environ.get("CPU_O2_TUS")
            os.environ["CPU_O2_TUS"] = "env_one.cpp;env_two.c"
            try:
                py_opts, _ = cd.parse_driver_args(["/c", "src/foo.cpp"])
            finally:
                if old is None:
                    os.environ.pop("CPU_O2_TUS", None)
                else:
                    os.environ["CPU_O2_TUS"] = old
        native = selftest_json(["args", "/c", "src/foo.cpp"], work,
                               env=clean_env({"CPU_O2_TUS": "env_one.cpp;env_two.c"}))
        check("CPU_O2_TUS env parity", native.get("opts", {}).get("cpu_o2") == py_opts["cpu_o2"],
              (native.get("opts", {}).get("cpu_o2"), py_opts["cpu_o2"]))

        # Error message parity.
        error_cases = [["--bogus"], ["--jobs"], ["--jobs", "x"], ["--timeout", "abc"]]
        for idx, case in enumerate(error_cases):
            py_error = ""
            try:
                with chdir(work):
                    cd.parse_driver_args(list(case))
            except cd.DriverError as exc:
                py_error = str(exc)
            proc = run_selftest(["args"] + case, work, env=clean_env())
            native_error = ""
            try:
                native_error = json.loads(proc.stdout).get("error", "")
            except ValueError:
                pass
            check("error case %d parity" % idx,
                  proc.returncode == 2 and native_error == py_error,
                  "python=%r native=%r rc=%s" % (py_error, native_error, proc.returncode))

        # --- 2. PCH helper parity. ---
        pch_dir = base / "pch"
        pch_dir.mkdir()
        valid_pch = pch_dir / "valid.pch"
        valid_pch.write_bytes(fake_pch_bytes())
        corrupt_variants = {}
        blob = fake_pch_bytes()
        for name, data in (
            ("truncated.pch", blob[:100]),
            ("bad_magic.pch", b"GXPCH999" + blob[8:]),
            ("bad_version.pch", blob[:8] + struct.pack("<I", 2) + blob[12:]),
            ("bad_endian.pch", blob[:12] + struct.pack("<I", 0x04030201) + blob[16:]),
            ("bad_payload.pch", blob[:-1] + bytes([blob[-1] ^ 0xFF])),
            ("bad_nseg.pch", blob[:164] + struct.pack("<I", 2) + blob[168:]),
        ):
            p = pch_dir / name
            p.write_bytes(data)
            corrupt_variants[name] = p
        for path in [valid_pch] + list(corrupt_variants.values()):
            native = selftest_json(["pch-validate", str(path)], base)
            expected = bool(cd.pch_cache_file_valid(str(path)))
            check("pch validate %s" % path.name, native.get("valid") == expected,
                  (native, expected))

        front_file = pch_dir / "front.bin"
        front_file.write_bytes(b"MZ" + bytes(range(256)) * 8)
        native = selftest_json(["pch-front-fp", str(front_file)], base)
        check("pch front fingerprint parity",
              native.get("sha256") == cd.pch_front_fingerprint(str(front_file)),
              native)

        # Preprocessed cluster files.
        shared_a = ('#line 1 "shared.hpp"\n'
                    "struct SharedA { int x; int y; };\n"
                    "int shared_a_value = 1;\n"
                    "float shared_a_helper(float v);\n" * 4)
        shared_b = ('#line 1 "shared_b.hpp"\n'
                    "struct SharedB { double d; };\n"
                    "int shared_b_value = 2;\n"
                    "long shared_b_helper(long v);\n" * 3)
        f1 = pch_dir / "tu1.i"
        f2 = pch_dir / "tu2.i"
        f3 = pch_dir / "tu3.i"
        f4 = pch_dir / "tu4.i"
        f5 = pch_dir / "tu5.i"
        f1.write_text("// prelude one\n" + shared_a + "int only_one;\n", encoding="utf-8")
        f2.write_text("// prelude two\n" + shared_a + "int only_two;\n", encoding="utf-8")
        f3.write_text("// prelude three\n" + shared_b + "int only_three;\n", encoding="utf-8")
        f4.write_text("// prelude four\n" + shared_b + "int only_four;\n", encoding="utf-8")
        f5.write_text("int no_markers_here;\n", encoding="utf-8")
        cluster_files = [f1, f2, f3, f4, f5]

        marker_lists = [cd.pch_marker_offsets(str(p)) for p in cluster_files]
        for path in cluster_files:
            native = selftest_json(["pch-markers", str(path)], base)
            expected = [[off, p] for off, p in cd.pch_marker_offsets(str(path))]
            check("pch markers %s parity" % path.name,
                  native.get("markers") == expected, (native, expected))

        for combo in ([f1, f2], [f3, f4], [f1, f2, f3], [f1, f2, f3, f4], [f1, f5]):
            native = selftest_json(["pch-common-anchor"] + [str(p) for p in combo], base)
            anchor, offsets = cd.pch_common_anchor([str(p) for p in combo])
            check("pch common anchor %s parity" % [p.name for p in combo],
                  native.get("anchor") == anchor and native.get("offsets") == list(offsets),
                  (native, anchor, offsets))

        # Prefix reason / meaningful.
        prefix_samples = {
            "meaningful.i": b"int a;\nint b;\n",
            "comment_only.i": b"// comment\n/* block */\n#foo\n",
            "short.i": b"int a;\n",
            "no_newline.i": b"int declaration_without_newline",
            "ws_only.i": b"   \n\t\n",
            "almost.i": b"#include <x>\nstruct S { int x; };\n",
        }
        for name, data in prefix_samples.items():
            path = pch_dir / name
            path.write_bytes(data)
            native = selftest_json(["pch-prefix-info", str(path)], base)
            reason = cd.pch_prefix_skip_reason(data)
            check("pch prefix info %s parity" % name,
                  native.get("reason") == reason
                  and native.get("meaningful") == (reason == ""),
                  (native, reason))

        inert_samples = {
            "inert_comments.i": (b"  // hi\n/* block */\n#line 1 \"x\"\n#pragma once\n"
                                 b"#pragma region foo\n"),
            "inert_pack.i": b"#pragma pack(push, 1)\n",
            "inert_packword.i": b"#pragma pack_ok\n",
            "not_inert_code.i": b"int x;\n",
            "not_inert_unclosed.i": b"/* never closed\n",
        }
        for name, data in inert_samples.items():
            path = pch_dir / name
            path.write_bytes(data)
            for limit in (0, len(data), max(1, len(data) // 2)):
                native = selftest_json(["pch-leading-inert", str(path), str(limit)], base)
                expected = bool(cd.pch_prelude_is_inert(str(path), limit))
                check("pch inert %s limit %d" % (name, limit),
                      native.get("inert") == expected, (native, expected))

        native = selftest_json(["pch-plan"] + [str(p) for p in cluster_files], base)
        py_plans = cd.pch_plan_groups([str(p) for p in cluster_files])
        expected_plans = []
        for anchor, idxs, offsets, prefix, common in py_plans:
            expected_plans.append({
                "anchor": anchor,
                "idxs": list(idxs),
                "offsets": list(offsets),
                "prefix_len": len(prefix),
                "prefix_sha256": hashlib.sha256(prefix).hexdigest(),
                "common": common,
            })
        check("pch plan groups parity", native.get("plans") == expected_plans,
              (native.get("plans"), expected_plans))

        prefix_file = pch_dir / "prefix_bytes.i"
        prefix_file.write_bytes(b"int shared;\nstruct S { int v; };\n")
        native = selftest_json(["pch-cache-digest", str(prefix_file), str(front_file)], base)
        fp = cd.pch_front_fingerprint(str(front_file))
        key = hashlib.sha256()
        key.update(cd.PCH_MAGIC)
        key.update(hashlib.sha256(prefix_file.read_bytes()).digest())
        key.update(fp.encode("ascii"))
        expected_digest = key.hexdigest()
        check("pch cache digest parity",
              native.get("digest") == expected_digest
              and native.get("front_fingerprint") == fp,
              (native, expected_digest, fp))

        # --- 3. Fake-tool end-to-end single-TU parity. ---
        def parity_case(name, args, config=None, driver_opts=None, source="foo.cpp",
                        source_text="int foo() { return 1; }\n", expect_rc=0):
            case_dir = base / ("case_" + name)
            (case_dir / "src").mkdir(parents=True)
            (case_dir / "src" / source).write_text(source_text, encoding="utf-8")
            (case_dir / "work").mkdir()
            state = case_dir / "state.jsonl"
            py_proc, py_calls, py_records = h.compile(
                "python", case_dir, state, list(args), config=config, driver_opts=driver_opts,
                work_dir=case_dir / "work")
            py_calls_norm = normalize_calls(py_calls)
            py_records_norm = [normalize_record(r) for r in py_records]
            # Run native with a clean state and log on the same work dir.
            try:
                state.unlink()
            except OSError:
                pass
            nv_proc, nv_calls, nv_records = h.compile(
                "native", case_dir, state, list(args), config=config, driver_opts=driver_opts,
                work_dir=case_dir / "work")
            nv_calls_norm = normalize_calls(nv_calls)
            nv_records_norm = [normalize_record(r) for r in nv_records]
            check("parity %s rc" % name, nv_proc.returncode == py_proc.returncode == expect_rc,
                  "py=%s nv=%s stderr=%s" % (py_proc.returncode, nv_proc.returncode,
                                             nv_proc.stderr))
            check("parity %s tool calls" % name, nv_calls_norm == py_calls_norm,
                  "python=%r native=%r" % (py_calls_norm, nv_calls_norm))
            check("parity %s records" % name, nv_records_norm == py_records_norm,
                  "python=%r native=%r" % (py_records_norm, nv_records_norm))
            check("parity %s stdout" % name,
                  normalize_text(nv_proc.stdout) == normalize_text(py_proc.stdout),
                  "python=%r native=%r" % (py_proc.stdout, nv_proc.stdout))
            check("parity %s stderr" % name,
                  normalize_text(nv_proc.stderr) == normalize_text(py_proc.stderr),
                  "python=%r native=%r" % (py_proc.stderr, nv_proc.stderr))

        parity_case("c_gpu", ["/nologo", "/c", "/Foout\\hello.obj", "/DHELLO=1", "/Iinc",
                              "/MD", "/O2", "src/hello.c"], source="hello.c",
                    source_text="int hello(void) { return 1; }\n")
        # Output dirs are created by the driver when needed.
        parity_case("c_showincludes", ["/c", "/Foout\\show.obj", "/showIncludes", "src/show.c"],
                    source="show.c", source_text="int show(void) { return 2; }\n")
        parity_case("cpp_front", ["/nologo", "/c", "/Foout\\foo.obj", "/std:c++20", "/EHsc",
                                  "/MT", "/D_ITERATOR_DEBUG_LEVEL=2", "/showIncludes",
                                  "src/foo.cpp"])
        parity_case("cpp_direct_ir", ["/nologo", "/c", "/Foout\\foo.obj", "/std:c++20", "/EHsc",
                                      "src/foo.cpp"], driver_opts=["--direct-ir"])
        parity_case("cpp_direct_ir_parse_fail", ["/nologo", "/c", "/Foout\\foo.obj",
                                                 "src/foo.cpp"],
                    config={"front": {"mode": "fail_parse"}}, driver_opts=["--direct-ir"])
        parity_case("cpp_front_fail", ["/nologo", "/c", "/Foout\\foo.obj", "src/foo.cpp"],
                    config={"front": {"mode": "fail_parse"}})
        parity_case("cpp_gpu_front_fallback", ["/nologo", "/c", "/Foout\\foo.obj",
                                               "src/foo.cpp"],
                    config={"front_gpu": {"mode": "fail_parse"}}, driver_opts=["--gpu-front"])
        parity_case("cpu_o2", ["/c", "/Foout\\bler_conditioner.obj", "/Od", "/arch:AVX2",
                               "src/bler_conditioner.cpp"],
                    source="bler_conditioner.cpp",
                    source_text="int b() { return 3; }\n")
        parity_case("strict_no_fallback", ["/c", "/Foout\\hello.obj", "src/hello.c"],
                    config={"gpu2exe": {"mode": "fail_simd"}}, driver_opts=["--strict"],
                    source="hello.c", source_text="int hello(void) { return 1; }\n", expect_rc=1)
        parity_case("msvc_fallback", ["/c", "/Foout\\hello.obj", "/showIncludes", "src/hello.c"],
                    config={"gpu2exe": {"mode": "fail_generic"}},
                    source="hello.c", source_text="int hello(void) { return 1; }\n")
        parity_case("cpp_direct_ir_front_gpu_fail_ir_gap",
                    ["/c", "/Foout\\foo.obj", "src/foo.cpp"],
                    config={"front_gpu": {"mode": "ir_gap"}}, driver_opts=["--direct-ir",
                                                                          "--gpu-front"])
        parity_case("c_gpu_timeout", ["/c", "/Foout\\hello.obj", "src/hello.c"],
                    config={"gpu2exe": {"mode": "timeout_ok"}}, driver_opts=["--timeout", "2"],
                    source="hello.c", source_text="int hello(void) { return 1; }\n")
        parity_case("c_gpu_max_c", ["/c", "/Foout\\foo.obj", "src/foo.cpp"],
                    config={"front": {"mode": "ok"}}, driver_opts=["--max-gpu-c-bytes", "1"])

        # --- 4. Object cache hook: cold store, warm restore, cross compatibility. ---
        cache_case = base / "cache_case"
        (cache_case / "src").mkdir(parents=True)
        (cache_case / "work").mkdir()
        (cache_case / "src" / "foo.cpp").write_text("int foo() { return 1; }\n", encoding="utf-8")
        dep_header = cache_case / "dep.hpp"
        dep_header.write_text("// cache dependency header\nint dep_value;\n", encoding="utf-8")
        cache_config = {
            "cl": {
                "preprocess_text": '#line 1 "%s"\n#line 1 "fake.i"\nint fake_preprocessed;\n'
                % str(dep_header)
            }
        }
        cache_args = ["/nologo", "/c", "/Foout\\foo.obj", "/std:c++20", "src/foo.cpp"]
        cache_opts = ["--direct-ir"]
        cache_work = cache_case / "work"
        cache_state = cache_case / "state.jsonl"
        cache_root = cache_work / "gpu2exe_obj_cache"

        py_cold_proc, py_cold_calls, py_cold_recs = h.compile(
            "python", cache_case, cache_state, cache_args, config=cache_config,
            driver_opts=cache_opts, work_dir=cache_work, use_cache=True)
        check("cache python cold rc 0", py_cold_proc.returncode == 0,
              py_cold_proc.stderr)
        check("cache python cold route",
              bool(py_cold_recs) and py_cold_recs[-1].get("route") == "gpu_direct_ir"
              and py_cold_recs[-1].get("cache_hit") is False, py_cold_recs)
        py_key_dirs = [p for p in cache_root.iterdir() if p.is_dir()] if cache_root.is_dir() else []
        check("cache python cold created one entry", len(py_key_dirs) == 1,
              [p.name for p in py_key_dirs])
        py_key = py_key_dirs[0].name if py_key_dirs else ""
        py_manifest_path = py_key_dirs[0] / "manifest.json" if py_key_dirs else None
        py_manifest = json.loads(py_manifest_path.read_text(encoding="utf-8")) \
            if py_manifest_path and py_manifest_path.is_file() else {}
        py_object_bytes = (py_key_dirs[0] / "object.obj").read_bytes() if py_key_dirs else b""

        try:
            cache_state.unlink()
        except OSError:
            pass
        py_warm_proc, py_warm_calls, py_warm_recs = h.compile(
            "python", cache_case, cache_state, cache_args, config=cache_config,
            driver_opts=cache_opts, work_dir=cache_work, use_cache=True)
        check("cache python warm route cached_obj",
              py_warm_proc.returncode == 0 and not py_warm_calls
              and bool(py_warm_recs) and py_warm_recs[-1].get("route") == "cached_obj"
              and py_warm_recs[-1].get("cache_hit") is True,
              (py_warm_proc.stderr, py_warm_calls, py_warm_recs))
        py_warm_rec = normalize_record(py_warm_recs[-1]) if py_warm_recs else {}

        try:
            cache_state.unlink()
        except OSError:
            pass
        nv_warm_proc, nv_warm_calls, nv_warm_recs = h.compile(
            "native", cache_case, cache_state, cache_args, config=cache_config,
            driver_opts=cache_opts, work_dir=cache_work, use_cache=True)
        check("cache native reads python entry (warm hit)",
              nv_warm_proc.returncode == 0 and not nv_warm_calls
              and bool(nv_warm_recs) and nv_warm_recs[-1].get("route") == "cached_obj"
              and nv_warm_recs[-1].get("cache_hit") is True,
              (nv_warm_proc.stderr, nv_warm_calls, nv_warm_recs))
        check("cache native warm record parity",
              bool(nv_warm_recs) and normalize_record(nv_warm_recs[-1]) == py_warm_rec,
              (normalize_record(nv_warm_recs[-1]) if nv_warm_recs else None, py_warm_rec))
        check("cache native creates tool hash sidecar",
              (cache_root / ".tool_hash_cache.json").is_file(),
              list(cache_root.iterdir()) if cache_root.is_dir() else [])

        # Native cold store, then Python warm restore from the native entry.
        shutil.rmtree(cache_root, ignore_errors=True)
        try:
            cache_state.unlink()
        except OSError:
            pass
        nv_cold_proc, nv_cold_calls, nv_cold_recs = h.compile(
            "native", cache_case, cache_state, cache_args, config=cache_config,
            driver_opts=cache_opts, work_dir=cache_work, use_cache=True)
        check("cache native cold rc 0",
              nv_cold_proc.returncode == 0 and bool(nv_cold_recs)
              and nv_cold_recs[-1].get("route") == "gpu_direct_ir"
              and nv_cold_recs[-1].get("cache_hit") is False,
              (nv_cold_proc.stderr, nv_cold_recs))
        nv_key_dirs = [p for p in cache_root.iterdir() if p.is_dir()] if cache_root.is_dir() else []
        check("cache native cold entry key matches python",
              len(nv_key_dirs) == 1 and nv_key_dirs[0].name == py_key,
              ([p.name for p in nv_key_dirs], py_key))
        nv_manifest = json.loads((nv_key_dirs[0] / "manifest.json").read_text(encoding="utf-8")) \
            if nv_key_dirs else {}
        py_cmp = {k: v for k, v in py_manifest.items() if k != "created_ns"}
        nv_cmp = {k: v for k, v in nv_manifest.items() if k != "created_ns"}
        check("cache native manifest matches python",
              bool(nv_cmp) and nv_cmp == py_cmp,
              "python=%r native=%r" % (py_cmp, nv_cmp))
        check("cache native object bytes match python",
              bool(nv_key_dirs) and (nv_key_dirs[0] / "object.obj").read_bytes() == py_object_bytes)
        check("cache manifest records header dep",
              isinstance(py_manifest.get("deps"), list) and len(py_manifest.get("deps")) == 1
              and py_manifest["deps"][0][0] == str(dep_header),
              py_manifest.get("deps"))

        try:
            cache_state.unlink()
        except OSError:
            pass
        py_from_native_proc, py_from_native_calls, py_from_native_recs = h.compile(
            "python", cache_case, cache_state, cache_args, config=cache_config,
            driver_opts=cache_opts, work_dir=cache_work, use_cache=True)
        check("cache python reads native entry (warm hit)",
              py_from_native_proc.returncode == 0 and not py_from_native_calls
              and bool(py_from_native_recs)
              and py_from_native_recs[-1].get("route") == "cached_obj"
              and py_from_native_recs[-1].get("cache_hit") is True,
              (py_from_native_proc.stderr, py_from_native_calls, py_from_native_recs))

        # Dependency mtime change invalidates the entry.
        dep_header.write_text("// cache dependency header changed\nint dep_value;\n",
                              encoding="utf-8")
        try:
            cache_state.unlink()
        except OSError:
            pass
        nv_inv_proc, nv_inv_calls, nv_inv_recs = h.compile(
            "native", cache_case, cache_state, cache_args, config=cache_config,
            driver_opts=cache_opts, work_dir=cache_work, use_cache=True)
        check("cache native dep mtime change invalidates",
              nv_inv_proc.returncode == 0 and bool(nv_inv_recs)
              and nv_inv_recs[-1].get("route") != "cached_obj",
              (nv_inv_proc.stderr, nv_inv_recs))

        # --obj-cache-dir and GPU2EXE_OBJ_CACHE_DIR root rules (main 8d560a4).
        cd_case = base / "cache_dir_case"
        (cd_case / "src").mkdir(parents=True)
        (cd_case / "work").mkdir()
        (cd_case / "src" / "foo.cpp").write_text("int foo() { return 1; }\n", encoding="utf-8")
        cd_args = ["/nologo", "/c", "/Foout\\foo.obj", "/std:c++20", "src/foo.cpp"]
        custom_base = cd_case / "custom_cache"
        cd_state = cd_case / "state.jsonl"
        cd_opts = ["--direct-ir", "--obj-cache-dir", str(custom_base)]
        py_cd_proc, _, py_cd_recs = h.compile(
            "python", cd_case, cd_state, cd_args, driver_opts=cd_opts,
            work_dir=cd_case / "work", use_cache=True)
        py_cd_entries = [p for p in (custom_base / "gpu2exe_obj_cache").iterdir()
                         if p.is_dir()] if (custom_base / "gpu2exe_obj_cache").is_dir() else []
        check("cache dir python creates custom/gpu2exe_obj_cache entry",
              py_cd_proc.returncode == 0 and len(py_cd_entries) == 1,
              (py_cd_proc.stderr, [p.name for p in py_cd_entries]))
        try:
            cd_state.unlink()
        except OSError:
            pass
        nv_cd_proc, nv_cd_calls, nv_cd_recs = h.compile(
            "native", cd_case, cd_state, cd_args, driver_opts=cd_opts,
            work_dir=cd_case / "work", use_cache=True)
        check("cache dir native warm reads python entry in custom dir",
              nv_cd_proc.returncode == 0 and not nv_cd_calls
              and bool(nv_cd_recs) and nv_cd_recs[-1].get("route") == "cached_obj",
              (nv_cd_proc.stderr, nv_cd_calls, nv_cd_recs))

        named_base = cd_case / "gpu2exe_obj_cache_custom"
        try:
            cd_state.unlink()
        except OSError:
            pass
        nv_named_proc, _, nv_named_recs = h.compile(
            "native", cd_case, cd_state, cd_args,
            driver_opts=["--direct-ir", "--obj-cache-dir", str(named_base)],
            work_dir=cd_case / "work", use_cache=True)
        named_entries = [p for p in named_base.iterdir() if p.is_dir()] \
            if named_base.is_dir() else []
        check("cache dir basename starting gpu2exe_obj_cache is used directly",
              nv_named_proc.returncode == 0 and len(named_entries) == 1
              and not (named_base / "gpu2exe_obj_cache").exists(),
              (nv_named_proc.stderr, [p.name for p in named_entries]))
        try:
            cd_state.unlink()
        except OSError:
            pass
        py_named_proc, py_named_calls, py_named_recs = h.compile(
            "python", cd_case, cd_state, cd_args,
            driver_opts=["--direct-ir", "--obj-cache-dir", str(named_base)],
            work_dir=cd_case / "work", use_cache=True)
        check("cache dir python warm reads native entry in named dir",
              py_named_proc.returncode == 0 and not py_named_calls
              and bool(py_named_recs) and py_named_recs[-1].get("route") == "cached_obj",
              (py_named_proc.stderr, py_named_calls, py_named_recs))

        env_base = cd_case / "env_cache"
        try:
            cd_state.unlink()
        except OSError:
            pass
        nv_env_proc, _, nv_env_recs = h.compile(
            "native", cd_case, cd_state, cd_args, driver_opts=["--direct-ir"],
            work_dir=cd_case / "work", use_cache=True,
            env_extra={"GPU2EXE_OBJ_CACHE_DIR": str(env_base)})
        env_entries = [p for p in (env_base / "gpu2exe_obj_cache").iterdir()
                       if p.is_dir()] if (env_base / "gpu2exe_obj_cache").is_dir() else []
        check("cache dir env GPU2EXE_OBJ_CACHE_DIR selects root",
              nv_env_proc.returncode == 0 and len(env_entries) == 1,
              (nv_env_proc.stderr, [p.name for p in env_entries]))

        # --- 5. Parallel multi-source parity (jobs, batches, PCH, failures). ---
        def wipe_parallel(case_dir, keep_work=False):
            if not keep_work:
                shutil.rmtree(case_dir / "work", ignore_errors=True)
            shutil.rmtree(case_dir / "out", ignore_errors=True)
            for p in ("state.jsonl",):
                try:
                    (case_dir / p).unlink()
                except OSError:
                    pass

        def make_parallel_case(name, source_files):
            case_dir = base / ("par_" + name)
            (case_dir / "src").mkdir(parents=True)
            for fname, text in source_files.items():
                (case_dir / "src" / fname).write_text(text, encoding="utf-8")
            return case_dir

        def out_files(case_dir):
            out = case_dir / "out"
            if not out.is_dir():
                return []
            return sorted(p.name for p in out.iterdir() if p.is_file())

        def parallel_parity(name, source_files, cl_args, driver_opts, config=None,
                            use_cache=False):
            case_dir = make_parallel_case(name, source_files)
            work = case_dir / "work"
            state = case_dir / "state.jsonl"
            wipe_parallel(case_dir)
            py_proc, py_calls, py_recs = h.compile(
                "python", case_dir, state, list(cl_args), config=config,
                driver_opts=driver_opts, work_dir=work, use_cache=use_cache)
            py_calls_norm = normalize_calls(py_calls)
            py_recs_norm = sorted([normalize_record(r) for r in py_recs],
                                  key=lambda r: r.get("key", ""))
            py_out = out_files(case_dir)
            wipe_parallel(case_dir)
            nv_proc, nv_calls, nv_recs = h.compile(
                "native", case_dir, state, list(cl_args), config=config,
                driver_opts=driver_opts, work_dir=work, use_cache=use_cache)
            nv_calls_norm = normalize_calls(nv_calls)
            nv_recs_norm = sorted([normalize_record(r) for r in nv_recs],
                                  key=lambda r: r.get("key", ""))
            nv_out = out_files(case_dir)
            check("parallel %s rc" % name,
                  nv_proc.returncode == py_proc.returncode == 0,
                  "py=%s nv=%s stderr=%s" % (py_proc.returncode, nv_proc.returncode,
                                             nv_proc.stderr))
            check("parallel %s output objects" % name, nv_out == py_out and bool(nv_out),
                  (py_out, nv_out))
            check("parallel %s tool calls" % name,
                  sorted(py_calls_norm, key=lambda r: json.dumps(r, sort_keys=True))
                  == sorted(nv_calls_norm, key=lambda r: json.dumps(r, sort_keys=True)),
                  "python=%r native=%r" % (py_calls_norm, nv_calls_norm))
            check("parallel %s records" % name, nv_recs_norm == py_recs_norm,
                  "python=%r native=%r" % (py_recs_norm, nv_recs_norm))
            check("parallel %s stdout" % name,
                  sorted_lines(nv_proc.stdout) == sorted_lines(py_proc.stdout),
                  (py_proc.stdout, nv_proc.stdout))
            check("parallel %s stderr" % name,
                  sorted_lines(nv_proc.stderr) == sorted_lines(py_proc.stderr),
                  (py_proc.stderr, nv_proc.stderr))
            return case_dir, py_recs_norm, nv_recs_norm

        cpp_files = {"a.cpp": "int a() { return 1; }\n",
                     "b.cpp": "int b() { return 2; }\n",
                     "c.cpp": "int c() { return 3; }\n"}
        parallel_parity(
            "cpp_direct_ir",
            cpp_files,
            ["/nologo", "/c", "/Foout\\", "/std:c++20",
             "src/a.cpp", "src/b.cpp", "src/c.cpp"],
            ["--direct-ir", "--jobs", "2"])
        parallel_parity(
            "c_batch",
            {"a.c": "int a(void) { return 1; }\n",
             "b.c": "int b(void) { return 2; }\n",
             "c.c": "int c(void) { return 3; }\n"},
            ["/nologo", "/c", "/Foout\\", "src/a.c", "src/b.c", "src/c.c"],
            ["--jobs", "2"])
        parallel_parity(
            "c_batch_fail_named",
            {"good.c": "int good(void) { return 1; }\n",
             "bad.c": "int bad(void) { return 2; }\n"},
            ["/nologo", "/c", "/Foout\\", "src/good.c", "src/bad.c"],
            ["--jobs", "2"],
            config={"gpu2exe": {"fail_names": ["bad.c"]}})
        parallel_parity(
            "direct_ir_fail_from_ir",
            {"a.cpp": "int a() { return 1; }\n", "b.cpp": "int b() { return 2; }\n"},
            ["/nologo", "/c", "/Foout\\", "/std:c++20", "src/a.cpp", "src/b.cpp"],
            ["--direct-ir", "--jobs", "2"],
            config={"gpu2exe": {"fail_from_ir": True}})
        parallel_parity(
            "pch_cold",
            {"a.cpp": "int a() { return 1; }\n", "b.cpp": "int b() { return 2; }\n"},
            ["/nologo", "/c", "/Foout\\", "/std:c++20", "src/a.cpp", "src/b.cpp"],
            ["--pch", "--jobs", "2"])
        parallel_parity(
            "pch_emit_fail",
            {"a.cpp": "int a() { return 1; }\n", "b.cpp": "int b() { return 2; }\n"},
            ["/nologo", "/c", "/Foout\\", "/std:c++20", "src/a.cpp", "src/b.cpp"],
            ["--pch", "--jobs", "2"],
            config={"front": {"fail_emit_pch": True}})

        def pch_cluster_assets(labels, delay_ms=0, fail_contains=None):
            files = {}
            pre_by_src = {}
            cl_args = ["/nologo", "/c", "/Foout\\", "/std:c++20"]
            for label in labels:
                header = "cluster_%s.hpp" % label
                decl = ("int cluster_%s_decl_0 = 1;\n"
                        "int cluster_%s_decl_1 = 2;\n" % (label.upper(), label.upper()))
                for side in ("a", "b"):
                    fname = "c_%s_%s.cpp" % (label, side)
                    stem = fname[:-4]
                    files[fname] = "int %s_fn() { return 1; }\n" % stem
                    cl_args.append("src/" + fname)
                    pre_by_src[fname] = (
                        '#line 1 "%s"\n#line 1 "%s"\n%s#line 2 "%s"\n'
                        "int %s_body = %d;\n"
                        % (fname, header, decl, fname, stem, 1 if side == "a" else 2)
                    )
            front_cfg = {"emit_delay_ms": delay_ms}
            if fail_contains:
                front_cfg["fail_emit_contains"] = fail_contains
            config = {"cl": {"preprocess_by_source": pre_by_src}, "front": front_cfg}
            return files, cl_args, config

        labels4 = ["alpha", "bravo", "charl", "delta"]
        files4, cl_args4, cfg4 = pch_cluster_assets(labels4, delay_ms=40)
        parallel_parity("pch_multi_cluster", files4, cl_args4,
                        ["--pch", "--jobs", "4", "--direct-ir"], config=cfg4)

        files2, cl_args2, cfg2 = pch_cluster_assets(
            ["alpha", "bravo"], delay_ms=0, fail_contains="cluster_BRAVO")
        _, _, nv_sel_recs = parallel_parity(
            "pch_selective_fail", files2, cl_args2, ["--pch", "--jobs", "2", "--direct-ir"],
            config=cfg2)
        alpha_recs = [r for r in nv_sel_recs if "c_alpha_" in r.get("tu", "")]
        bravo_recs = [r for r in nv_sel_recs if "c_bravo_" in r.get("tu", "")]
        check("parallel pch selective emit failure keeps healthy cluster",
              len(alpha_recs) == 2 and all(r.get("pch_used") is True for r in alpha_recs),
              alpha_recs)
        check("parallel pch selective emit failure falls back for failed cluster",
              len(bravo_recs) == 2
              and all("pch_used" not in r and r.get("route") == "gpu_direct_ir"
                      for r in bravo_recs),
              bravo_recs)

        # Native staged parallel emit: four clusters with a delay must overlap and use
        # private attempt directories.
        overlap_dir = make_parallel_case("pch_parallel_overlap", files4)
        overlap_work = overlap_dir / "work"
        overlap_state = overlap_dir / "state.jsonl"
        wipe_parallel(overlap_dir)
        ov_proc, ov_calls, ov_recs = h.compile(
            "native", overlap_dir, overlap_state, list(cl_args4), config=cfg4,
            driver_opts=["--pch", "--jobs", "4", "--direct-ir"], work_dir=overlap_work)
        emits = [c for c in ov_calls if c.get("tool") == "emit_trace"]
        starts = [c for c in emits if c.get("event") == "start"]
        events = []
        for rec in emits:
            events.append((float(rec.get("ts", 0.0)),
                           0 if rec.get("event") == "end" else 1))
        events.sort()
        active = 0
        peak = 0
        for _ts, kind in events:
            if kind == 1:
                active += 1
                peak = max(peak, active)
            else:
                active = max(0, active - 1)
        check("parallel pch native emits all clusters concurrently",
              ov_proc.returncode == 0 and len(starts) == 4 and peak >= 2
              and all(r.get("pch_used") is True for r in ov_recs),
              (ov_proc.returncode, ov_proc.stderr, len(starts), peak))
        check("parallel pch native uses private attempt dirs",
              len(set(c.get("input") for c in starts)) == 4
              and len(set(c.get("output") for c in starts)) == 4,
              starts)

        parallel_parity(
            "cache_cold_parallel",
            {"a.cpp": "int a() { return 1; }\n", "b.cpp": "int b() { return 2; }\n"},
            ["/nologo", "/c", "/Foout\\", "/std:c++20", "src/a.cpp", "src/b.cpp"],
            ["--direct-ir", "--jobs", "2"], use_cache=True)

        # PCH warm cache cross-compat: Python cold emits snapshot, both warm hits reuse it.
        pch_dir = make_parallel_case(
            "pch_warm_cross",
            {"a.cpp": "int a() { return 1; }\n", "b.cpp": "int b() { return 2; }\n"})
        pch_work = pch_dir / "work"
        pch_state = pch_dir / "state.jsonl"
        pch_args = ["/nologo", "/c", "/Foout\\", "/std:c++20", "src/a.cpp", "src/b.cpp"]
        pch_opts = ["--pch", "--jobs", "2"]
        wipe_parallel(pch_dir)
        h.compile("python", pch_dir, pch_state, pch_args, driver_opts=pch_opts,
                  work_dir=pch_work)
        try:
            pch_state.unlink()
        except OSError:
            pass
        shutil.rmtree(pch_dir / "out", ignore_errors=True)
        py_warm_pch = h.compile("python", pch_dir, pch_state, pch_args, driver_opts=pch_opts,
                                work_dir=pch_work)
        py_warm_recs_norm = sorted([normalize_record(r) for r in py_warm_pch[2]],
                                   key=lambda r: r.get("key", ""))
        try:
            pch_state.unlink()
        except OSError:
            pass
        shutil.rmtree(pch_dir / "out", ignore_errors=True)
        nv_warm_pch = h.compile("native", pch_dir, pch_state, pch_args, driver_opts=pch_opts,
                                work_dir=pch_work)
        nv_warm_recs_norm = sorted([normalize_record(r) for r in nv_warm_pch[2]],
                                   key=lambda r: r.get("key", ""))
        check("parallel pch warm rc/records",
              nv_warm_pch[0].returncode == 0 and py_warm_pch[0].returncode == 0
              and nv_warm_recs_norm == py_warm_recs_norm
              and all(r.get("pch_used") is True and r.get("pch_cache_hit") is True
                      for r in nv_warm_recs_norm),
              "python=%r native=%r" % (py_warm_recs_norm, nv_warm_recs_norm))
        check("parallel pch warm calls",
              sorted(normalize_calls(nv_warm_pch[1]), key=lambda r: json.dumps(r, sort_keys=True))
              == sorted(normalize_calls(py_warm_pch[1]), key=lambda r: json.dumps(r, sort_keys=True)),
              (normalize_calls(py_warm_pch[1]), normalize_calls(nv_warm_pch[1])))

        # Parallel object-cache warm cross-compat (prefetch hits before thread pool starts).
        pc_dir = make_parallel_case(
            "cache_warm_cross",
            {"a.cpp": "int a() { return 1; }\n", "b.cpp": "int b() { return 2; }\n"})
        pc_work = pc_dir / "work"
        pc_state = pc_dir / "state.jsonl"
        pc_args = ["/nologo", "/c", "/Foout\\", "/std:c++20", "src/a.cpp", "src/b.cpp"]
        pc_opts = ["--direct-ir", "--jobs", "2"]
        wipe_parallel(pc_dir)
        h.compile("python", pc_dir, pc_state, pc_args, driver_opts=pc_opts,
                  work_dir=pc_work, use_cache=True)
        try:
            pc_state.unlink()
        except OSError:
            pass
        shutil.rmtree(pc_dir / "out", ignore_errors=True)
        py_warm_pc = h.compile("python", pc_dir, pc_state, pc_args, driver_opts=pc_opts,
                               work_dir=pc_work, use_cache=True)
        py_warm_pc_norm = sorted([normalize_record(r) for r in py_warm_pc[2]],
                                 key=lambda r: r.get("key", ""))
        try:
            pc_state.unlink()
        except OSError:
            pass
        shutil.rmtree(pc_dir / "out", ignore_errors=True)
        nv_warm_pc = h.compile("native", pc_dir, pc_state, pc_args, driver_opts=pc_opts,
                               work_dir=pc_work, use_cache=True)
        nv_warm_pc_norm = sorted([normalize_record(r) for r in nv_warm_pc[2]],
                                 key=lambda r: r.get("key", ""))
        check("parallel cache warm cross rc/records",
              nv_warm_pc[0].returncode == 0 and py_warm_pc[0].returncode == 0
              and nv_warm_pc_norm == py_warm_pc_norm
              and all(r.get("route") == "cached_obj" for r in nv_warm_pc_norm),
              "python=%r native=%r" % (py_warm_pc_norm, nv_warm_pc_norm))
        check("parallel cache warm cross no tool calls",
              not py_warm_pc[1] and not nv_warm_pc[1],
              (normalize_calls(py_warm_pc[1]), normalize_calls(nv_warm_pc[1])))

        # Work-steal / CPU-steal: execution validity (distribution is timing-dependent).
        ws_dir = make_parallel_case(
            "work_steal",
            {"a.cpp": "int a() { return 1; }\n", "b.cpp": "int b() { return 2; }\n",
             "c.cpp": "int c() { return 3; }\n"})
        ws_work = ws_dir / "work"
        ws_state = ws_dir / "state.jsonl"
        ws_args = ["/nologo", "/c", "/Foout\\", "/std:c++20",
                   "src/a.cpp", "src/b.cpp", "src/c.cpp"]
        ws_opts = ["--jobs", "2", "--work-steal", "--steal-min-bytes", "0"]
        wipe_parallel(ws_dir)
        ws_nv = h.compile("native", ws_dir, ws_state, ws_args, driver_opts=ws_opts,
                          work_dir=ws_work)
        ws_routes = [r.get("route") for r in ws_nv[2]]
        ws_objs = out_files(ws_dir)
        check("parallel work-steal rc/objects",
              ws_nv[0].returncode == 0 and len(ws_objs) == 3,
              (ws_nv[0].returncode, ws_nv[0].stderr, ws_objs))
        check("parallel work-steal valid routes",
              len(ws_routes) == 3 and all(r in ("gpu_cpp", "cpu_steal") for r in ws_routes),
              ws_nv[2])
        steal_recs = [r for r in ws_nv[2] if r.get("route") == "cpu_steal"]
        check("parallel work-steal actually steals at least one TU",
              bool(steal_recs) and all("tu_bytes" in r and r.get("reason") == "work_steal"
                                       for r in steal_recs),
              ws_nv[2])
        wipe_parallel(ws_dir)
        ws_py = h.compile("python", ws_dir, ws_state, ws_args, driver_opts=ws_opts,
                          work_dir=ws_work)
        check("parallel work-steal python comparison baseline",
              ws_py[0].returncode == 0 and len(out_files(ws_dir)) == 3,
              (ws_py[0].returncode, ws_py[0].stderr))

        # --- 5b. Native driver default path, Python oracle escape, manifest roles. ---
        default_help = subprocess.run([PY, str(PY_DRIVER), "--help"], cwd=str(ROOT),
                                      env=clean_env(), capture_output=True, text=True,
                                      errors="replace", timeout=60)
        check("python driver entry defaults to native driver",
              default_help.returncode == 0
              and "gpu2exe hybrid compiler driver" in default_help.stdout
              and "Reference implementation and full contract" in default_help.stdout,
              default_help.stdout[:300] + default_help.stderr[:200])
        oracle_help = subprocess.run([PY, str(PY_DRIVER), "--help"], cwd=str(ROOT),
                                     env=clean_env({"GPU2EXE_DRIVER": "python"}),
                                     capture_output=True, text=True, errors="replace", timeout=60)
        check("GPU2EXE_DRIVER=python selects Python oracle entry",
              oracle_help.returncode == 0
              and "Hybrid gpu2exe / MSVC compiler driver" in oracle_help.stdout
              and "Reference implementation and full contract" not in oracle_help.stdout,
              oracle_help.stdout[:200])

        bad_mode = subprocess.run([str(DRIVER), "--help"], cwd=str(ROOT),
                                  env=clean_env({"GPU2EXE_DRIVER": "bogus"}),
                                  capture_output=True, text=True, errors="replace", timeout=60)
        check("unknown GPU2EXE_DRIVER is rejected",
              bad_mode.returncode == 2 and "unknown GPU2EXE_DRIVER" in bad_mode.stderr,
              (bad_mode.returncode, bad_mode.stderr))

        esc_dir = base / "escape_case"
        (esc_dir / "src").mkdir(parents=True)
        (esc_dir / "work").mkdir()
        (esc_dir / "src" / "hello.c").write_text("int hello(void) { return 1; }\n",
                                                 encoding="utf-8")
        esc_state = esc_dir / "state.jsonl"
        esc_args = ["/nologo", "/c", "/Foout\\hello.obj", "src/hello.c"]
        py_esc_proc, py_esc_calls, py_esc_recs = h.compile(
            "python", esc_dir, esc_state, esc_args, work_dir=esc_dir / "work")
        try:
            esc_state.unlink()
        except OSError:
            pass
        nv_esc_proc, nv_esc_calls, nv_esc_recs = h.compile(
            "native", esc_dir, esc_state, esc_args, work_dir=esc_dir / "work",
            env_extra={"GPU2EXE_DRIVER": "python"})
        check("native driver GPU2EXE_DRIVER=python delegates to oracle",
              nv_esc_proc.returncode == py_esc_proc.returncode == 0
              and normalize_calls(nv_esc_calls) == normalize_calls(py_esc_calls)
              and [normalize_record(r) for r in nv_esc_recs]
              == [normalize_record(r) for r in py_esc_recs]
              and normalize_text(nv_esc_proc.stdout) == normalize_text(py_esc_proc.stdout),
              (nv_esc_proc.stderr, nv_esc_calls, py_esc_calls, nv_esc_recs, py_esc_recs))

        role_tool = r'''import pathlib, struct, sys
def write_coff(path):
    header = struct.pack("<HHIIIHH", 0x8664, 1, 0, 64, 1, 0, 0)
    section = bytearray(40); section[0:5] = b".data"
    struct.pack_into("<I", section, 16, 4); struct.pack_into("<I", section, 20, 60)
    struct.pack_into("<I", section, 36, 0xC0000040)
    data = header + bytes(section) + b"\0\0\0\0" + b"sym\0\0\0\0\0" + struct.pack("<IhHBB", 0, 1, 0, 2, 0) + b"\0\0\0\0"
    pathlib.Path(path).parent.mkdir(parents=True, exist_ok=True)
    pathlib.Path(path).write_bytes(data)
def main():
    argv = sys.argv[1:]
    out = argv[argv.index("-o") + 1] if "-o" in argv else None
    outdir = argv[argv.index("--outdir") + 1] if "--outdir" in argv else None
    if out is None and outdir:
        for arg in argv:
            if arg.lower().endswith((".c", ".cpp")):
                write_coff(pathlib.Path(outdir) / (pathlib.Path(arg).stem + ".o"))
        return 0
    if out:
        write_coff(out)
        return 0
    return 2
if __name__ == "__main__":
    sys.exit(main())
'''
        role_front = r'''import pathlib, sys
def main():
    argv = sys.argv[1:]
    if "--ir-bundle" in argv:
        pathlib.Path(argv[argv.index("--ir-bundle") + 1]).write_bytes(b"GXIRBND1" + b"x" * 32)
        return 0
    if "--all" in argv:
        pathlib.Path(argv[-1]).write_text("int role_translated;\n", encoding="utf-8")
        return 0
    return 0
if __name__ == "__main__":
    sys.exit(main())
'''
        bundle = base / "role_bundle"
        bundle.mkdir()
        shutil.copy2(DRIVER, bundle / "custom_driver.exe")
        (bundle / "role_tool.py").write_text(role_tool, encoding="utf-8")
        (bundle / "role_front.py").write_text(role_front, encoding="utf-8")
        (bundle / "role_front_cpu.py").write_text(role_front, encoding="utf-8")
        (bundle / "build-manifest.json").write_text(json.dumps({
            "tool_stem": "mytool",
            "roles": {
                "tool": "role_tool.py",
                "compiler": "role_tool.py",
                "driver": "custom_driver.exe",
                "front": "role_front.py",
                "front_cpu": "role_front_cpu.py",
                "rt_lib": "mytool_rt.lib",
            },
            "files": {},
        }), encoding="utf-8")
        role_case = base / "role_case"
        (role_case / "src").mkdir(parents=True)
        (role_case / "work").mkdir()
        (role_case / "src" / "foo.cpp").write_text("int foo() { return 1; }\n", encoding="utf-8")
        role_state = role_case / "state.jsonl"
        h.write_config({})
        role_env = h.env()
        role_env.pop("FAKE_TOOL_LOG", None)
        role_cmd = [
            str(bundle / "custom_driver.exe"), "--cl", str(h.tools / "cl.py"),
            "--state-file", str(role_state), "--work-dir", str(role_case / "work"),
            "--no-guard", "--no-obj-cache", "--direct-ir",
            "/nologo", "/c", "/Foout\\foo.obj", "/std:c++20", "src/foo.cpp",
        ]
        role_proc = subprocess.run(role_cmd, cwd=str(role_case), env=role_env,
                                   capture_output=True, text=True, errors="replace",
                                   timeout=60)
        role_recs = [json.loads(ln) for ln in role_state.read_text(encoding="utf-8").splitlines()
                     if ln.strip()] if role_state.is_file() else []
        check("runtime discovery uses build-manifest role names beside driver",
              role_proc.returncode == 0 and (role_case / "out" / "foo.obj").is_file()
              and bool(role_recs) and role_recs[-1].get("route") == "gpu_direct_ir",
              (role_proc.returncode, role_proc.stderr, role_recs))

        # GPU2EXE_FRONT_CPU env alias overrides front_cpu discovery.
        alias_case = base / "alias_case"
        (alias_case / "src").mkdir(parents=True)
        (alias_case / "work").mkdir()
        (alias_case / "src" / "foo.cpp").write_text("int foo() { return 1; }\n", encoding="utf-8")
        alias_state = alias_case / "state.jsonl"
        alias_cmd = [
            str(DRIVER), "--gpu2exe", str(h.tools / "gpu2exe.py"),
            "--cl", str(h.tools / "cl.py"), "--state-file", str(alias_state),
            "--work-dir", str(alias_case / "work"), "--no-guard", "--no-obj-cache",
            "--direct-ir", "/nologo", "/c", "/Foout\\foo.obj", "/std:c++20", "src/foo.cpp",
        ]
        h.write_config({})
        alias_env = h.env({"GPU2EXE_FRONT_CPU": str(h.tools / "front.py")})
        alias_proc = subprocess.run(alias_cmd, cwd=str(alias_case), env=alias_env,
                                    capture_output=True, text=True, errors="replace", timeout=60)
        alias_recs = [json.loads(ln) for ln in alias_state.read_text(encoding="utf-8").splitlines()
                      if ln.strip()] if alias_state.is_file() else []
        check("GPU2EXE_FRONT_CPU env override selects front_cpu tool",
              alias_proc.returncode == 0 and (alias_case / "out" / "foo.obj").is_file()
              and bool(alias_recs) and alias_recs[-1].get("route") == "gpu_direct_ir",
              (alias_proc.returncode, alias_proc.stderr, alias_recs))

        # --- 6. State summary / reset parity on deterministic JSONL. ---
        summary_state = base / "summary_state.jsonl"
        summary_records = [
            {"key": "k1", "tu": "a.cpp", "kind": "cpp", "obj": "a.obj", "route": "gpu_direct_ir",
             "status": "GPU_PASS", "reason": "pass", "cache_hit": False,
             "seconds": {"total": 1.25, "gpu": 1.2, "preprocess": 0.05, "front": 0.3,
                         "gpu2exe": 0.85, "cl": 0.0}},
            {"key": "k2", "tu": "b.cpp", "kind": "cpp", "obj": "b.obj", "route": "gpu_cpp",
             "status": "GPU_PASS", "reason": "pass", "cache_hit": False,
             "seconds": {"total": 2.0, "gpu": 2.0, "preprocess": 0.1, "front": 0.4,
                         "gpu2exe": 1.5, "cl": 0.0}},
            {"key": "k3", "tu": "c.c", "kind": "c", "obj": "c.obj", "route": "gpu_c",
             "status": "GPU_PASS", "reason": "pass", "cache_hit": False,
             "seconds": {"total": 0.5, "gpu": 0.5, "preprocess": 0.0, "front": 0.0,
                         "gpu2exe": 0.5, "cl": 0.0}},
            {"key": "k4", "tu": "d.cpp", "kind": "cpp", "obj": "d.obj", "route": "msvc_fallback",
             "status": "MSVC_FALLBACK", "reason": "front_parse_error", "cache_hit": False,
             "seconds": {"total": 3.0, "gpu": 0.4, "preprocess": 0.1, "front": 0.3,
                         "gpu2exe": 0.0, "cl": 2.6}},
            {"key": "k5", "tu": "e.cpp", "kind": "cpp", "obj": "e.obj", "route": "msvc_fallback",
             "status": "MSVC_FALLBACK", "reason": "gpu2exe_failed", "cache_hit": False,
             "seconds": {"total": 4.0, "gpu": 0.5, "preprocess": 0.1, "front": 0.4,
                         "gpu2exe": 0.0, "cl": 3.5}},
            {"key": "k6", "tu": "f.cpp", "kind": "cpp", "obj": "f.obj", "route": "cpu_o2",
             "status": "CPU_O2", "reason": "cpu_o2_list", "cache_hit": False,
             "seconds": {"total": 1.0, "cl": 1.0}},
            {"key": "k7", "tu": "g.cpp", "kind": "cpp", "obj": "g.obj", "route": "cpu_steal",
             "status": "CPU_STEAL", "reason": "work_steal", "cache_hit": False, "tu_bytes": 100,
             "seconds": {"total": 1.5, "gpu": 1.4, "preprocess": 0.1, "front": 0.1,
                         "gpu2exe": 0.0, "cl": 1.3}},
            {"key": "k8", "tu": "h.cpp", "kind": "cpp", "obj": "h.obj", "route": "failed",
             "status": "COMPILE_FAIL", "reason": "front_oom", "cache_hit": False,
             "seconds": {"total": 0.25, "gpu": 0.25, "preprocess": 0.05, "front": 0.2,
                         "gpu2exe": 0.0, "cl": 0.0}},
            {"key": "k1", "tu": "a.cpp", "kind": "cpp", "obj": "a.obj", "route": "cached_obj",
             "status": "CACHE_HIT", "reason": "object_cache", "cache_hit": True,
             "seconds": {"total": 0.02, "gpu": 0.0, "preprocess": 0.0, "front": 0.0,
                         "gpu2exe": 0.0, "cl": 0.0}},
        ]
        summary_state.write_text("".join(json.dumps(r, sort_keys=True) + "\n"
                                         for r in summary_records), encoding="utf-8")
        for extra in ([], ["--verbose"]):
            py_sum = subprocess.run([PY, str(PY_DRIVER), "--summary", "--state-file",
                                     str(summary_state)] + extra, capture_output=True, text=True,
                                    timeout=60, env=clean_env({"GPU2EXE_DRIVER": "python"}))
            nv_sum = subprocess.run([str(DRIVER), "--summary", "--state-file",
                                     str(summary_state)] + extra, capture_output=True, text=True,
                                    timeout=60, env=clean_env())
            check("summary %s rc" % (extra or ["plain"]),
                  py_sum.returncode == nv_sum.returncode == 0, nv_sum.stderr)
            check("summary %s stdout parity" % (extra or ["plain"]),
                  py_sum.stdout == nv_sum.stdout,
                  "python=%r native=%r" % (py_sum.stdout, nv_sum.stdout))
        reset_state = base / "reset_state.jsonl"
        reset_state.write_text('{"key": "x"}\n', encoding="utf-8")
        nv_reset = subprocess.run([str(DRIVER), "--reset-summary", "--state-file",
                                   str(reset_state)], capture_output=True, text=True, timeout=60,
                                  env=clean_env())
        check("reset-summary clears state",
              nv_reset.returncode == 0 and reset_state.read_text(encoding="utf-8") == "",
              nv_reset.stderr)

        # --- 5. Native timeout / job-object kill / output capture. ---
        slow_dir = base / "sleep_tool"
        slow_dir.mkdir()
        marker = slow_dir / "survived.txt"
        slow_tool = slow_dir / "slow_tool.py"
        slow_tool.write_text(
            "import pathlib, sys, time\n"
            "print('slow-out', flush=True)\n"
            "print('slow-err', file=sys.stderr, flush=True)\n"
            "time.sleep(6)\n"
            "pathlib.Path(%r).write_text('survived', encoding='utf-8')\n" % str(marker),
            encoding="utf-8")
        timeout_dir = base / "timeout_work"
        (timeout_dir / "src").mkdir(parents=True)
        (timeout_dir / "src" / "t.c").write_text("int t(void) { return 1; }\n", encoding="utf-8")
        timeout_state = timeout_dir / "state.jsonl"
        start = time.perf_counter()
        tproc = subprocess.run(
            [str(DRIVER), "--gpu2exe", str(slow_tool), "--cl", str(h.tools / "cl.py"),
             "--state-file", str(timeout_state), "--no-guard", "--no-obj-cache", "--strict",
             "--gpu-timeout", "0.4", "/c", "/Fo" + str(timeout_dir / "t.obj"), "src/t.c"],
            cwd=str(timeout_dir), env=h.env(), capture_output=True, text=True, errors="replace",
            timeout=30)
        elapsed = time.perf_counter() - start
        time.sleep(0.5)
        trecords = [json.loads(ln) for ln in timeout_state.read_text(encoding="utf-8").splitlines()
                    if ln.strip()] if timeout_state.is_file() else []
        check("timeout exits nonzero quickly",
              tproc.returncode != 0 and elapsed < 4.0,
              "rc=%s elapsed=%.2f stderr=%r" % (tproc.returncode, elapsed, tproc.stderr))
        check("timeout kills child tree (marker absent)", not marker.exists(), marker)
        check("timeout record reason gpu2exe_timeout",
              bool(trecords) and trecords[-1].get("reason") == "gpu2exe_timeout"
              and trecords[-1].get("route") == "failed", trecords)

    failed = [r for r in results if not r[1]]
    for name, ok, detail in results:
        if not ok:
            print("FAIL: %s :: %s" % (name, str(detail)[:600]))
    print("%d/%d checks passed" % (len(results) - len(failed), len(results)))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
