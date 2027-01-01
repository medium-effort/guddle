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
                "GPU2EXE_FRONT_GPU", "GPU2EXE_GPU_FRONT_EXE", "GPU2EXE_GPU_FRONT",
                "GPU2EXE_CL", "GPU2EXE_CL_EXE", "GPU2EXE_DRIVER_STATE", "GPU2EXE_STATE_FILE",
                "CPU_O2_TUS", "GPU2EXE_CPU_O2_TUS", "GPU2EXE_GUARD_HELD",
                "GPU2EXE_OBJ_CACHE", "GPU2EXE_OBJ_CACHE_LIMIT_MB",
                "GPU2EXE_OBJ_CACHE_LIMIT_BYTES"):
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
        for p in (self.log,):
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

    def env(self):
        env = clean_env()
        env["TEMP"] = str(self.tmp)
        env["TMP"] = str(self.tmp)
        env["FAKE_TOOL_LOG"] = str(self.log)
        env["FAKE_TOOL_CONFIG"] = str(self.config)
        env["PYTHONIOENCODING"] = "utf-8"
        env["GPU2EXE_PYTHON"] = PY
        return env

    def compile(self, driver, cwd, state, args, config=None, driver_opts=None,
                work_dir=None):
        self.clear()
        if config is not None:
            self.write_config(config)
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
            "--no-guard", "--no-obj-cache",
        ]
        if work_dir is not None:
            cmd += ["--work-dir", str(work_dir)]
        if driver_opts:
            cmd += list(driver_opts)
        cmd += list(args)
        proc = subprocess.run(cmd, cwd=str(cwd), env=self.env(), capture_output=True, text=True,
                              errors="replace", timeout=60)
        calls = self.read_log()
        records = []
        if state.is_file():
            records = [json.loads(ln) for ln in state.read_text(encoding="utf-8").splitlines()
                       if ln.strip()]
        return proc, calls, records


TMP_RE = re.compile(r"gpu2exe_driver_[^\\/\s\"']+")


def normalize_calls(calls):
    out = []
    for rec in calls:
        argv = [TMP_RE.sub("gpu2exe_driver_X", a) for a in rec.get("argv", [])]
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
    text = TMP_RE.sub("gpu2exe_driver_X", text)
    lines = [ln for ln in text.splitlines() if not ln.startswith("gpu2exe-driver: kept temp dir")]
    return "\n".join(lines)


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
             "/c", "src/foo.cpp"],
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

        # --- 4. State summary / reset parity on deterministic JSONL. ---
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
                                    timeout=60)
            nv_sum = subprocess.run([str(DRIVER), "--summary", "--state-file",
                                     str(summary_state)] + extra, capture_output=True, text=True,
                                    timeout=60)
            check("summary %s rc" % (extra or ["plain"]),
                  py_sum.returncode == nv_sum.returncode == 0, nv_sum.stderr)
            check("summary %s stdout parity" % (extra or ["plain"]),
                  py_sum.stdout == nv_sum.stdout,
                  "python=%r native=%r" % (py_sum.stdout, nv_sum.stdout))
        reset_state = base / "reset_state.jsonl"
        reset_state.write_text('{"key": "x"}\n', encoding="utf-8")
        nv_reset = subprocess.run([str(DRIVER), "--reset-summary", "--state-file",
                                   str(reset_state)], capture_output=True, text=True, timeout=60)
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
