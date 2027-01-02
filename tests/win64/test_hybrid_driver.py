"""CPU-only unit tests for the --fallback-msvc hybrid compiler driver.

Uses fake gpu2exe/front/cl Python tools (the driver runs .py tool paths with the
current Python interpreter), so no GPU, nvcc or Visual Studio installation is
required.

    python tests/win64/test_hybrid_driver.py
"""
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
DRIVER = ROOT / "scripts" / "compiler_driver.py"
PY = sys.executable

sys.path.insert(0, str(ROOT / "scripts"))
import compiler_driver as cd  # noqa: E402

FAKE_TOOL = r'''import json
import os
import pathlib
import struct
import sys
import time


def write_coff(path, empty=False, bad_magic=False):
    machine = 0x14C if bad_magic else 0x8664
    raw = b"\0\0\0\0"
    symbols = 0 if empty else 1
    symptr = 20 + 40 + len(raw) if symbols else 0
    header = struct.pack("<HHIIIHH", machine, 1, 0, symptr, symbols, 0, 0)
    section = bytearray(40)
    section[0:5] = b".data"
    struct.pack_into("<I", section, 16, len(raw))
    struct.pack_into("<I", section, 20, 60)
    struct.pack_into("<I", section, 36, 0xC0000040)
    data = header + bytes(section) + raw
    if symbols:
        data += b"sym\0\0\0\0\0" + struct.pack("<IhHBB", 0, 1, 0, 2, 0) + b"\0\0\0\0"
    pathlib.Path(path).parent.mkdir(parents=True, exist_ok=True)
    pathlib.Path(path).write_bytes(data)


def fake_pch_bytes():
    h = 14695981039346656037
    h ^= 0x78 + 0x9E3779B97F4A7C15 + ((h << 6) & ((1 << 64) - 1)) + (h >> 2)
    h = (h & ((1 << 64) - 1)) * 1099511628211 & ((1 << 64) - 1)
    payload = b"x"
    head = bytearray()
    head += b"GXPCH001"
    head += struct.pack("<II", 1, 0x01020304)
    head += struct.pack("<9I", 0, 0, 0, 0, 0, 0, 0, 0, 0)
    head += struct.pack("<QQQ", len(payload), h, 0)
    head += struct.pack("<5I", 1, 1, 1, 1, 0)
    head += struct.pack("<10I", 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    head += struct.pack("<4I", 0, 0, 0, 0)
    head += bytes([0, 0, 0, 0])
    head += struct.pack("<Q", 0)
    head += struct.pack("<I", 0)
    return bytes(head) + payload


def append_log(log_path, record):
    line = json.dumps(record) + "\n"
    lock_path = log_path + ".lock"
    try:
        import msvcrt
        with open(lock_path, "a+b") as lock_handle:
            lock_handle.seek(0, os.SEEK_END)
            if lock_handle.tell() == 0:
                lock_handle.write(b"\0")
                lock_handle.flush()
            lock_handle.seek(0)
            msvcrt.locking(lock_handle.fileno(), msvcrt.LK_LOCK, 1)
            try:
                with open(log_path, "a", encoding="utf-8") as handle:
                    handle.write(line)
            finally:
                lock_handle.seek(0)
                msvcrt.locking(lock_handle.fileno(), msvcrt.LK_UNLCK, 1)
    except Exception:
        with open(log_path, "a", encoding="utf-8") as handle:
            handle.write(line)


def main():
    name = pathlib.Path(sys.argv[0]).stem
    argv = sys.argv[1:]
    log_path = os.environ.get("FAKE_TOOL_LOG")
    if log_path:
        append_log(log_path, {"tool": name, "argv": argv, "cwd": os.getcwd()})
    cfg_path = os.environ.get("FAKE_TOOL_CONFIG")
    cfg = {}
    if cfg_path and os.path.isfile(cfg_path):
        try:
            cfg = json.loads(pathlib.Path(cfg_path).read_text(encoding="utf-8"))
        except ValueError:
            cfg = {}
    mode = (cfg.get(name) or {}).get("mode", "ok")
    delay_ms = float((cfg.get(name) or {}).get("delay_ms", 0) or 0)
    if delay_ms > 0:
        time.sleep(delay_ms / 1000.0)

    if name == "gpu2exe":
        gcfg = cfg.get(name) or {}
        fail_text_by_name = gcfg.get("fail_text_by_name") or {}
        if isinstance(fail_text_by_name, dict) and fail_text_by_name:
            fail_text = {str(k).lower(): str(v) for k, v in fail_text_by_name.items()}
            for arg in argv:
                nm = pathlib.Path(arg).name.lower()
                if nm in fail_text:
                    where = os.path.abspath(arg).replace("\\", "/")
                    message = fail_text[nm].replace("{tu}", where)
                    sys.stderr.write(message)
                    if not message.endswith("\n"):
                        sys.stderr.write("\n")
                    return 1
        oom_names = [str(x).lower() for x in gcfg.get("oom_names", [])]
        if oom_names:
            bad_oom = None
            for arg in argv:
                if pathlib.Path(arg).name.lower() in oom_names:
                    bad_oom = arg
                    break
            if bad_oom is not None:
                where = os.path.abspath(bad_oom).replace("\\", "/")
                sys.stderr.write("gpu2exe: error: %s: fake out of memory\n" % where)
                return 1
        if mode == "fail_simd":
            sys.stderr.write("error: does not support SSE/AVX intrinsics\n")
            return 1
        if mode == "fail_generic":
            sys.stderr.write("error: internal gpu2exe failure\n")
            return 1
        simd_names = [str(x).lower() for x in gcfg.get("simd_names", [])]
        if simd_names and "--from-ir" not in argv:
            bad_simd = None
            for arg in argv:
                if pathlib.Path(arg).name.lower() in simd_names:
                    bad_simd = arg
                    break
            if bad_simd is not None:
                if gcfg.get("simd_header_only"):
                    sys.stderr.write(
                        "gpu2exe: error: fake/include/x86intrin.h:3: "
                        "#error gpu2exe does not support SSE/AVX intrinsics\n")
                else:
                    where = os.path.abspath(bad_simd) if gcfg.get("simd_abs", True) else bad_simd
                    where = where.replace("\\", "/")
                    sys.stderr.write(
                        "gpu2exe: error: %s: fake/include/x86intrin.h:3: "
                        "#error gpu2exe does not support SSE/AVX intrinsics\n" % where)
                return 1
        if gcfg.get("fail_from_ir") and "--from-ir" in argv:
            sys.stderr.write("gpu2exe: fake from-ir failure\n")
            return 1
        if "--from-ir-list" in argv:
            if gcfg.get("no_batch") or gcfg.get("unsupported_batch"):
                sys.stderr.write("gpu2exe: error: unknown option --from-ir-list" + chr(10))
                return 2
            if gcfg.get("crash_before_status"):
                sys.stderr.write("gpu2exe: error: fake startup failure" + chr(10))
                return 3
            list_idx = argv.index("--from-ir-list")
            manifest = argv[list_idx + 1] if list_idx + 1 < len(argv) else ""
            status_path = ""
            if "--from-ir-status" in argv:
                status_idx = argv.index("--from-ir-status")
                if status_idx + 1 < len(argv):
                    status_path = argv[status_idx + 1]
            if not manifest or not status_path or not os.path.isfile(manifest):
                sys.stderr.write("gpu2exe fake: missing from-ir manifest/status" + chr(10))
                return 2
            entries = []
            for raw_line in pathlib.Path(manifest).read_text(
                    encoding="utf-8", errors="replace").splitlines():
                line = raw_line.strip(chr(13))
                if not line or line == "GXIRLIST1":
                    continue
                parts = line.split(chr(9), 2)
                if len(parts) == 3 and parts[0].isdigit():
                    entries.append((int(parts[0]), parts[1], parts[2]))
            fail_all = bool(gcfg.get("fail_from_ir"))
            fail_bundles = [str(x).replace(chr(92), "/").lower()
                            for x in gcfg.get("fail_from_ir_bundles", [])]
            fail_contains = [str(x).lower() for x in gcfg.get("fail_from_ir_contains", [])]
            fail_indices = set(int(x) for x in gcfg.get("fail_from_ir_indices", []))
            fail_message = str(gcfg.get("fail_from_ir_message",
                                        "gpu2exe: fake from-ir failure"))
            crash_after = gcfg.get("crash_after")
            timeout_after = gcfg.get("timeout_after")
            timeout_sleep_ms = float(gcfg.get("timeout_sleep_ms", 2000) or 2000)
            entry_delay_ms = float(gcfg.get("entry_delay_ms", 0) or 0)
            elapsed_override = gcfg.get("from_ir_elapsed_ms")
            bs = chr(92)

            def fake_escape_field(text):
                return (text.replace(bs, bs + bs)
                            .replace(chr(9), bs + "t")
                            .replace(chr(13), bs + "r")
                            .replace(chr(10), bs + "n"))

            any_fail = False
            processed = 0
            with open(status_path, "w", encoding="utf-8",
                      newline=chr(10)) as status_handle:
                for idx, obj, bundle in entries:
                    if crash_after is not None and processed >= int(crash_after):
                        sys.stderr.write("gpu2exe: fake batch crash" + chr(10))
                        return 3
                    if timeout_after is not None and processed >= int(timeout_after):
                        time.sleep(max(0.05, timeout_sleep_ms / 1000.0))
                        sys.stderr.write("gpu2exe: fake batch timeout" + chr(10))
                        return 4
                    if entry_delay_ms > 0:
                        time.sleep(entry_delay_ms / 1000.0)
                    bundle_text = ""
                    try:
                        bundle_text = pathlib.Path(bundle).read_text(
                            encoding="utf-8", errors="replace").lower()
                    except OSError:
                        pass
                    bundle_norm = bundle.replace(chr(92), "/").lower()
                    obj_norm = obj.replace(chr(92), "/").lower()
                    should_fail = (
                        fail_all
                        or idx in fail_indices
                        or any(needle in bundle_norm or needle in obj_norm
                               for needle in fail_bundles)
                        or any(needle in bundle_text for needle in fail_contains)
                    )
                    started = time.perf_counter()
                    if should_fail:
                        any_fail = True
                    else:
                        write_coff(obj)
                    if elapsed_override is not None:
                        elapsed_ms = max(0, int(elapsed_override))
                    else:
                        elapsed_ms = max(1, int(round(
                            (time.perf_counter() - started) * 1000)))
                    if should_fail:
                        status_handle.write("%d%sfail%s%d%s%s%s" % (
                            idx, chr(9), chr(9), elapsed_ms, chr(9),
                            fake_escape_field(fail_message), chr(10)))
                    else:
                        status_handle.write("%d%sok%s%d%s%s%s" % (
                            idx, chr(9), chr(9), elapsed_ms, chr(9), obj, chr(10)))
                    status_handle.flush()
                    processed += 1
            return 1 if any_fail else 0
        fail_names = [str(x).lower() for x in gcfg.get("fail_names", [])]
        if fail_names:
            bad = None
            for arg in argv:
                if pathlib.Path(arg).name.lower() in fail_names:
                    bad = arg
                    break
            if bad is not None:
                sys.stderr.write("gpu2exe: error: %s: fake named failure\n" % bad.replace("\\", "/"))
                return 1
        out = None
        if "-o" in argv:
            out = argv[argv.index("-o") + 1]
        outdir = None
        if "--outdir" in argv:
            outdir = argv[argv.index("--outdir") + 1]
        if out is None and outdir is not None:
            inputs = [a for a in argv if a.lower().endswith((".c", ".cpp", ".cc", ".cxx"))]
            if not inputs:
                sys.stderr.write("gpu2exe fake: missing batch inputs\n")
                return 2
            for inp in inputs:
                stem = pathlib.Path(inp.replace("\\", "/")).stem
                write_coff(os.path.join(outdir, stem + ".o"))
            return 0
        if out is None:
            sys.stderr.write("gpu2exe fake: missing -o\n")
            return 2
        if mode == "empty":
            write_coff(out, empty=True)
        elif mode == "bad_magic":
            write_coff(out, bad_magic=True)
        else:
            write_coff(out)
        return 0

    if name in ("front", "front_gpu"):
        fcfg = cfg.get(name) or {}
        if mode == "fail_parse":
            sys.stderr.write("fake.cpp:1: error: expected `;`\n")
            return 1
        if mode == "ir_gap":
            sys.stderr.write("ir-bundle: 2 lowering gap(s), 0 validation error(s)\n")
            return 1
        if mode == "oom":
            sys.stderr.write("out of memory\n")
            return 9
        if "--emit-pch" in argv:
            out = argv[argv.index("--emit-pch") + 1]
            inp = argv[-1]
            trace = {"tool": "emit_trace", "name": name, "pid": os.getpid(),
                     "input": inp, "output": out}
            if log_path:
                record = dict(trace)
                record.update({"event": "start", "ts": time.time()})
                append_log(log_path, record)
            delay_ms = float(fcfg.get("emit_delay_ms", 0) or 0)
            if delay_ms > 0:
                time.sleep(delay_ms / 1000.0)
            fail_marker = fcfg.get("fail_emit_contains")
            if fail_marker:
                try:
                    text = pathlib.Path(inp).read_text(encoding="utf-8", errors="replace")
                except OSError:
                    text = ""
                if str(fail_marker) in text:
                    if log_path:
                        record = dict(trace)
                        record.update({"event": "end", "ts": time.time(), "rc": 1})
                        append_log(log_path, record)
                    sys.stderr.write("pch: fake selective emit failure\n")
                    return 1
            if fcfg.get("fail_emit_pch"):
                if log_path:
                    record = dict(trace)
                    record.update({"event": "end", "ts": time.time(), "rc": 1})
                    append_log(log_path, record)
                sys.stderr.write("pch: fake emit failure\n")
                return 1
            pathlib.Path(out).parent.mkdir(parents=True, exist_ok=True)
            payload = fake_pch_bytes()
            if fcfg.get("emit_truncated"):
                payload = payload[:20]
            pathlib.Path(out).write_bytes(payload)
            if log_path:
                record = dict(trace)
                record.update({"event": "end", "ts": time.time(), "rc": 0})
                append_log(log_path, record)
            return 0
        if "--use-pch" in argv and fcfg.get("fail_use_pch_oom"):
            sys.stderr.write("out of memory\n")
            return 9
        if "--use-pch" in argv and fcfg.get("fail_use_pch_crash"):
            return -1073741819
        if "--use-pch" in argv and fcfg.get("fail_use_pch"):
            sys.stderr.write("pch: fake use failure\n")
            return 1
        if "--ir-bundle" in argv:
            bundle = argv[argv.index("--ir-bundle") + 1]
            marker = b""
            if argv:
                try:
                    marker = pathlib.Path(argv[-1]).read_bytes()
                except OSError:
                    marker = b""
            pathlib.Path(bundle).write_bytes(b"GXIRBND1" + b"x" * 32 + b"\n" + marker)
            return 0
        if "--all" in argv:
            out = argv[-1]
            pathlib.Path(out).write_text("int fake_translated;\n", encoding="utf-8")
            return 0
        return 0

    if name == "cl":
        if mode == "fail_parse":
            sys.stderr.write("source.cpp(1): error C2065: undeclared identifier\n")
            return 2
        if "/P" in argv:
            out = None
            for arg in argv:
                if arg.startswith("/Fi"):
                    out = arg[3:]
            if out is None:
                sys.stderr.write("cl fake: missing /Fi\n")
                return 2
            pathlib.Path(out).parent.mkdir(parents=True, exist_ok=True)
            cl_cfg = cfg.get("cl") or {}
            pre_text = cl_cfg.get("preprocess_text")
            by_source = cl_cfg.get("preprocess_by_source")
            if isinstance(by_source, dict):
                src = None
                for arg in argv:
                    if arg.startswith(("/", "-")):
                        continue
                    if pathlib.Path(arg).suffix.lower() in (".c", ".cpp", ".cc", ".cxx"):
                        src = arg
                if src is not None:
                    key = pathlib.Path(src).name
                    if key in by_source:
                        pre_text = by_source[key]
            if pre_text is None:
                pre_text = "#line 1 \"fake.i\"\nint fake_preprocessed;\n"
            pathlib.Path(out).write_text(pre_text, encoding="utf-8")
            if "/showIncludes" in argv:
                print("Note: including file: fake_preprocessed.hpp")
            return 0
        out = None
        for arg in argv:
            if arg.startswith("/Fo"):
                out = arg[3:]
        if out is None:
            print("fake cl passthrough")
            return 0
        if "/showIncludes" in argv:
            print("Note: including file: fake_compiled.hpp")
        write_coff(out)
        return 0

    return 0


if __name__ == "__main__":
    sys.exit(main())
'''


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
        self.counter = 0

    def clear_log(self):
        try:
            self.log.unlink()
        except OSError:
            pass

    def read_log(self):
        if not self.log.is_file():
            return []
        out = []
        for line in self.log.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if line:
                out.append(json.loads(line))
        return out

    def calls(self, tool=None):
        records = self.read_log()
        if tool is None:
            return records
        return [r for r in records if r["tool"] == tool]

    def write_config(self, config):
        self.config.write_text(json.dumps(config), encoding="utf-8")

    def env(self, extra=None):
        env = dict(os.environ)
        for key in ("GPU2EXE", "GPU2EXE_EXE", "GPU2EXE_FRONT", "GPU2EXE_FRONT_EXE",
                    "GPU2EXE_FRONT_CPU", "GPU2EXE_CL", "GPU2EXE_CL_EXE", "GPU2EXE_DRIVER_STATE",
                    "GPU2EXE_STATE_FILE", "CPU_O2_TUS", "GPU2EXE_CPU_O2_TUS",
                    "GPU2EXE_GUARD_HELD", "GPU2EXE_TOOL_NAME", "GPU2EXE_EXE_NAME",
                    "GPU2EXE_RT_LIB_NAME", "GPU2EXE_OBJ_CACHE", "GPU2EXE_OBJ_CACHE_LIMIT_MB",
                    "GPU2EXE_OBJ_CACHE_LIMIT_BYTES", "GPU2EXE_OBJ_CACHE_DIR",
                    "GPU2EXE_PP_CACHE", "GPU2EXE_PREPROCESS_CACHE",
                    "GPU2EXE_PREPROCESS_CACHE_DIR", "GPU2EXE_PP_CACHE_DIR",
                    "GPU2EXE_ROUTE_CACHE", "GPU2EXE_SERVER",
                    "GPU2EXE_DRIVER", "GPU2EXE_DRIVER_PROFILE", "GPU2EXE_DRIVER_PROFILE_PCH",
                    "GPU2EXE_DRIVER_PROFILE_MEM", "GPU2EXE_MEM_BUDGET_MB"):
            env.pop(key, None)
        # These tests exercise the Python reference/oracle driver explicitly.
        env["GPU2EXE_DRIVER"] = "python"
        env["TEMP"] = str(self.tmp)
        env["TMP"] = str(self.tmp)
        env["FAKE_TOOL_LOG"] = str(self.log)
        env["FAKE_TOOL_CONFIG"] = str(self.config)
        env["PYTHONIOENCODING"] = "utf-8"
        # Legacy cases assert per-compile tool calls; cache cases opt in explicitly.
        env["GPU2EXE_OBJ_CACHE"] = "0"
        if extra:
            env.update(extra)
        return env

    def compile(self, cwd, state, args, config=None, driver_opts=None, env_extra=None,
                with_tools=True, clear=True):
        if clear:
            self.clear_log()
        if config is not None:
            self.write_config(config)
        cmd = [PY, str(DRIVER)]
        if driver_opts:
            cmd.extend(driver_opts)
        if with_tools:
            cmd += [
                "--gpu2exe", str(self.tools / "gpu2exe.py"),
                "--front", str(self.tools / "front.py"),
                "--front-gpu", str(self.tools / "front_gpu.py"),
                "--cl", str(self.tools / "cl.py"),
            ]
        if state is not None:
            cmd += ["--state-file", str(state)]
        cmd += list(args)
        return subprocess.run(cmd, cwd=str(cwd), env=self.env(env_extra), capture_output=True,
                              text=True, errors="replace", timeout=60)

    def summary(self, state, extra=None, env_extra=None):
        cmd = [PY, str(DRIVER), "--summary", "--state-file", str(state)]
        if extra:
            cmd.extend(extra)
        return subprocess.run(cmd, cwd=str(self.base), env=self.env(env_extra), capture_output=True,
                              text=True, errors="replace", timeout=60)

    def reset(self, state):
        cmd = [PY, str(DRIVER), "--reset-summary", "--state-file", str(state)]
        return subprocess.run(cmd, cwd=str(self.base), env=self.env(), capture_output=True,
                              text=True, errors="replace", timeout=60)

    def read_state(self, state):
        records = []
        if not state.is_file():
            return records
        for line in state.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if line:
                records.append(json.loads(line))
        return records


def make_work(base, name):
    path = base / name
    path.mkdir(parents=True, exist_ok=True)
    return path


def main():
    results = []

    def check(name, ok, detail=""):
        results.append((name, bool(ok), detail))

    with tempfile.TemporaryDirectory(prefix="g2e_hybrid_driver_") as temp:
        base = pathlib.Path(temp)
        h = Harness(base)

        # 1. C TU goes straight to gpu2exe -c with translated /D and /I flags.
        work = make_work(base, "c_gpu")
        src = work / "hello.c"
        src.write_text("int hello(void) { return 1; }\n", encoding="utf-8")
        obj = work / "hello.obj"
        state = base / "c_gpu.jsonl"
        r = h.compile(work, state, ["/nologo", "/c", "/Fo" + str(obj), "/DHELLO=1",
                                    "/I" + str(work), "/MD", "/O2", "hello.c"], {})
        gpu = h.calls("gpu2exe")
        cl = h.calls("cl")
        recs = h.read_state(state)
        argv = gpu[0]["argv"] if gpu else []
        check("C TU GPU path exits 0 and writes object", r.returncode == 0 and obj.is_file(), r.stderr)
        check("C TU GPU path calls only gpu2exe", len(gpu) == 1 and len(cl) == 0 and not h.calls("front"), h.calls())
        check("C TU GPU flags are translated",
              "-c" in argv and "hello.c" in argv and "-o" in argv
              and "-D" in argv and "HELLO=1" in argv
              and "-I" in argv and str(work) in argv and "/MD" not in argv, argv)
        check("C TU GPU record",
              len(recs) == 1 and recs[0]["route"] == "gpu_c" and recs[0]["kind"] == "c"
              and recs[0]["status"] == "GPU_PASS" and recs[0]["reason"] == "pass", recs)

        # 2. /showIncludes is forwarded for GPU-compiled C TUs via cl /P.
        work = make_work(base, "c_show")
        (work / "show.c").write_text("int show(void) { return 2; }\n", encoding="utf-8")
        obj = work / "show.obj"
        state = base / "c_show.jsonl"
        r = h.compile(work, state, ["/c", "/Fo" + str(obj), "/showIncludes", "show.c"], {})
        cl = h.calls("cl")
        gpu = h.calls("gpu2exe")
        recs = h.read_state(state)
        cl_argv = cl[0]["argv"] if cl else []
        check("C /showIncludes GPU path", r.returncode == 0 and obj.is_file() and len(gpu) == 1, r.stderr)
        check("C /showIncludes preprocess emitted once and notes forwarded",
              len(cl) == 1 and "/P" in cl_argv and "/showIncludes" in cl_argv and "/c" not in cl_argv
              and "/MD" in cl_argv and "/D_ITERATOR_DEBUG_LEVEL=0" in cl_argv
              and "Note: including file: fake_preprocessed.hpp" in r.stdout, (cl_argv, r.stdout))
        check("C /showIncludes record is GPU", len(recs) == 1 and recs[0]["route"] == "gpu_c", recs)

        # 3. C++ TU: cl /P -> front --all -> gpu2exe -c, with ABI normalization.
        work = make_work(base, "cpp_gpu")
        (work / "foo.cpp").write_text("int foo() { return 3; }\n", encoding="utf-8")
        obj = work / "foo.obj"
        state = base / "cpp_gpu.jsonl"
        r = h.compile(work, state, ["/nologo", "/c", "/Fo" + str(obj), "/std:c++20", "/EHsc",
                                    "/MT", "/D_ITERATOR_DEBUG_LEVEL=2", "/showIncludes", "foo.cpp"], {})
        cl = h.calls("cl")
        front = h.calls("front")
        gpu = h.calls("gpu2exe")
        recs = h.read_state(state)
        cl_argv = cl[0]["argv"] if cl else []
        front_argv = front[0]["argv"] if front else []
        check("C++ GPU path exits 0 and writes object", r.returncode == 0 and obj.is_file(), r.stderr)
        check("C++ GPU path invokes cl once, front once, gpu2exe once",
              len(cl) == 1 and len(front) == 1 and len(gpu) == 1, (cl, front, gpu))
        check("C++ preprocess preserves caller CRT and normalizes iterator ABI",
              "/P" in cl_argv and "/MT" in cl_argv and "/MD" not in cl_argv
              and "/D_ITERATOR_DEBUG_LEVEL=0" in cl_argv
              and "/std:c++20" in cl_argv and "/showIncludes" in cl_argv
              and "/MDd" not in cl_argv and "/D_ITERATOR_DEBUG_LEVEL=2" not in cl_argv
              and "/utf-8" in cl_argv, cl_argv)
        check("C++ front translates preprocessed file",
              "--cpu" in front_argv and "--all" in front_argv and front_argv[-2].endswith(".i")
              and front_argv[-1].endswith(".c"), front_argv)
        check("C++ gpu2exe compiles generated C",
              len(gpu) == 1 and gpu[0]["argv"][0] == "-c" and gpu[0]["argv"][1].endswith(".c"),
              gpu[0]["argv"] if gpu else [])
        check("C++ showIncludes notes forwarded",
              "Note: including file: fake_preprocessed.hpp" in r.stdout, r.stdout)
        check("C++ GPU record",
              len(recs) == 1 and recs[0]["route"] == "gpu_cpp" and recs[0]["kind"] == "cpp"
              and recs[0]["status"] == "GPU_PASS", recs)

        # 4. Optional direct IR path: front --ir-bundle -> gpu2exe --from-ir.
        work = make_work(base, "cpp_ir")
        (work / "bar.cpp").write_text("int bar() { return 4; }\n", encoding="utf-8")
        obj = work / "bar.obj"
        state = base / "cpp_ir.jsonl"
        r = h.compile(work, state, ["/c", "/Fo" + str(obj), "/std:c++20", "bar.cpp"], {},
                      driver_opts=["--direct-ir"])
        front = h.calls("front")
        gpu = h.calls("gpu2exe")
        recs = h.read_state(state)
        check("Direct IR path succeeds",
              r.returncode == 0 and obj.is_file() and len(front) == 1 and len(gpu) == 1, r.stderr)
        check("Direct IR front uses --ir-bundle",
              "--ir-bundle" in front[0]["argv"] and front[0]["argv"][-1].endswith(".i"),
              front[0]["argv"] if front else [])
        check("Direct IR gpu2exe uses --from-ir",
              "--from-ir" in gpu[0]["argv"] and "-c" in gpu[0]["argv"] and "-o" in gpu[0]["argv"],
              gpu[0]["argv"] if gpu else [])
        check("Direct IR record", len(recs) == 1 and recs[0]["route"] == "gpu_direct_ir", recs)

        # 5. Unsupported C TU falls back to cl /c and normalizes ABI flags.
        work = make_work(base, "fb_c")
        (work / "simd.c").write_text("int simd(void) { return 5; }\n", encoding="utf-8")
        obj = work / "simd.obj"
        state = base / "fb_c.jsonl"
        r = h.compile(work, state, ["/c", "/Fo" + str(obj), "/MT", "/D_ITERATOR_DEBUG_LEVEL=2",
                                    "simd.c"], {"gpu2exe": {"mode": "fail_simd"}})
        gpu = h.calls("gpu2exe")
        cl = h.calls("cl")
        recs = h.read_state(state)
        cl_argv = cl[0]["argv"] if cl else []
        check("C fallback exits 0 and writes MSVC object",
              r.returncode == 0 and obj.is_file() and len(gpu) == 1 and len(cl) == 1, r.stderr)
        check("C fallback cl /c preserves caller CRT and normalizes iterator ABI",
              "/c" in cl_argv and ("/Fo" + str(obj)) in cl_argv and "/MT" in cl_argv
              and "/MD" not in cl_argv and "/D_ITERATOR_DEBUG_LEVEL=0" in cl_argv
              and "/D_ITERATOR_DEBUG_LEVEL=2" not in cl_argv, cl_argv)
        check("C fallback record carries unsupported SIMD reason",
              len(recs) == 1 and recs[0]["route"] == "msvc_fallback"
              and recs[0]["status"] == "MSVC_FALLBACK"
              and recs[0]["reason"] == "gpu2exe_unsupported_simd", recs)

        # 6. Frontend rejection of C++ falls back to cl /c.
        work = make_work(base, "fb_cpp")
        (work / "complex.cpp").write_text("int complex_tu() { return 6; }\n", encoding="utf-8")
        obj = work / "complex.obj"
        state = base / "fb_cpp.jsonl"
        r = h.compile(work, state, ["/c", "/Fo" + str(obj), "/std:c++20", "complex.cpp"],
                      {"front": {"mode": "fail_parse"}})
        cl = h.calls("cl")
        recs = h.read_state(state)
        check("C++ front failure falls back to MSVC",
              r.returncode == 0 and obj.is_file() and len(cl) == 2, (r.stderr, cl))
        check("C++ fallback record reason",
              len(recs) == 1 and recs[0]["route"] == "msvc_fallback"
              and recs[0]["reason"] == "front_parse_error", recs)

        # 7. Empty GPU object (valid COFF header, no symbols) falls back.
        work = make_work(base, "fb_empty")
        (work / "empty.c").write_text("int empty(void) { return 7; }\n", encoding="utf-8")
        obj = work / "empty.obj"
        state = base / "fb_empty.jsonl"
        r = h.compile(work, state, ["/c", "/Fo" + str(obj), "empty.c"],
                      {"gpu2exe": {"mode": "empty"}})
        recs = h.read_state(state)
        check("Empty GPU object triggers MSVC fallback",
              r.returncode == 0 and obj.is_file() and len(h.calls("cl")) == 1
              and len(recs) == 1 and recs[0]["route"] == "msvc_fallback"
              and recs[0]["reason"] == "empty_object", (r.stderr, recs))

        # 8. Genuine user error still fails loudly when cl also rejects the TU.
        work = make_work(base, "fail_loud")
        (work / "broken.cpp").write_text("int broken( { return 8; }\n", encoding="utf-8")
        obj = work / "broken.obj"
        state = base / "fail_loud.jsonl"
        r = h.compile(work, state, ["/c", "/Fo" + str(obj), "/std:c++20", "broken.cpp"],
                      {"front": {"mode": "fail_parse"}, "cl": {"mode": "fail_parse"}})
        recs = h.read_state(state)
        check("Genuine error exits nonzero with cl diagnostics",
              r.returncode != 0 and "error C2065" in r.stderr
              and "compile failed" in r.stderr and not obj.is_file(), (r.returncode, r.stderr))
        check("Genuine error records failed TU",
              len(recs) == 1 and recs[0]["route"] == "failed"
              and recs[0]["status"] == "COMPILE_FAIL", recs)

        # 9. Strict mode disables fallback and surfaces the GPU error.
        work = make_work(base, "strict")
        (work / "strict.c").write_text("int strict(void) { return 9; }\n", encoding="utf-8")
        obj = work / "strict.obj"
        state = base / "strict.jsonl"
        r = h.compile(work, state, ["/c", "/Fo" + str(obj), "strict.c"],
                      {"gpu2exe": {"mode": "fail_generic"}}, driver_opts=["--strict"])
        recs = h.read_state(state)
        check("Strict mode fails without calling cl",
              r.returncode != 0 and len(h.calls("gpu2exe")) == 1 and len(h.calls("cl")) == 0
              and "fallback disabled" in r.stderr and not obj.is_file(), (r.returncode, r.stderr))
        check("Strict mode records failed TU",
              len(recs) == 1 and recs[0]["route"] == "failed"
              and recs[0]["reason"] == "gpu2exe_failed", recs)

        # 10. Default CPU_O2_TUS entry goes straight to cl /O2 with ABI consistency.
        work = make_work(base, "cpu_o2_default")
        src = work / "src" / "compression" / "gdeflate_compress_avx2_msvc.c"
        src.parent.mkdir(parents=True)
        src.write_text("int avx2_wrapper(void) { return 10; }\n", encoding="utf-8")
        obj = work / "avx2.obj"
        state = base / "cpu_o2_default.jsonl"
        r = h.compile(work, state, ["/c", "/Fo" + str(obj), "/arch:AVX2", "/MT", "/Od",
                                    "/D_ITERATOR_DEBUG_LEVEL=2", "/DPROJECT=1",
                                    "/I" + str(work), "src/compression/gdeflate_compress_avx2_msvc.c"], {})
        cl = h.calls("cl")
        recs = h.read_state(state)
        cl_argv = cl[0]["argv"] if cl else []
        check("CPU_O2 route skips GPU and uses cl",
              r.returncode == 0 and obj.is_file() and len(h.calls("gpu2exe")) == 0
              and not h.calls("front") and len(cl) == 1, (r.stderr, h.calls()))
        check("CPU_O2 cl flags force /O2, keep AVX2, preserve caller CRT and normalize iterator ABI",
              "/O2" in cl_argv and "/arch:AVX2" in cl_argv and "/MT" in cl_argv
              and "/MD" not in cl_argv and "/D_ITERATOR_DEBUG_LEVEL=0" in cl_argv
              and "/DPROJECT=1" in cl_argv and "/c" in cl_argv and "/Od" not in cl_argv
              and "/D_ITERATOR_DEBUG_LEVEL=2" not in cl_argv, cl_argv)
        check("CPU_O2 record",
              len(recs) == 1 and recs[0]["route"] == "cpu_o2" and recs[0]["status"] == "CPU_O2"
              and recs[0]["reason"] == "cpu_o2_list", recs)

        # 11. CPU_O2_TUS via environment and --cpu-o2-list for custom TUs.
        work = make_work(base, "cpu_o2_custom")
        (work / "bler_conditioner.cpp").write_text("int bler() { return 11; }\n", encoding="utf-8")
        obj = work / "bler.obj"
        state = base / "cpu_o2_custom.jsonl"
        r = h.compile(work, state, ["/c", "/Fo" + str(obj), "/std:c++20", "bler_conditioner.cpp"],
                      {})
        recs = h.read_state(state)
        check("Default CPU_O2 list routes bler_conditioner.cpp",
              r.returncode == 0 and obj.is_file() and len(h.calls("cl")) == 1
              and len(recs) == 1 and recs[0]["route"] == "cpu_o2", (r.stderr, recs))

        work = make_work(base, "cpu_o2_env")
        (work / "custom_o2.cpp").write_text("int custom() { return 12; }\n", encoding="utf-8")
        obj = work / "custom.obj"
        state = base / "cpu_o2_env.jsonl"
        r = h.compile(work, state, ["/c", "/Fo" + str(obj), "custom_o2.cpp"], {},
                      env_extra={"CPU_O2_TUS": "custom_o2.cpp"})
        recs = h.read_state(state)
        check("CPU_O2_TUS env routes custom TU",
              r.returncode == 0 and obj.is_file() and len(recs) == 1
              and recs[0]["route"] == "cpu_o2", (r.stderr, recs))

        work = make_work(base, "cpu_o2_list")
        (work / "listed.cpp").write_text("int listed() { return 13; }\n", encoding="utf-8")
        obj = work / "listed.obj"
        state = base / "cpu_o2_list.jsonl"
        r = h.compile(work, state, ["/c", "/Fo" + str(obj), "listed.cpp"], {},
                      driver_opts=["--cpu-o2-list", "foo.cpp,listed.cpp"])
        recs = h.read_state(state)
        check("--cpu-o2-list routes listed TU",
              r.returncode == 0 and obj.is_file() and len(recs) == 1
              and recs[0]["route"] == "cpu_o2", (r.stderr, recs))

        # 12. Summary aggregation, fallback reasons, timing and reset.
        summary_state = base / "summary.jsonl"
        work = make_work(base, "summary_work")
        (work / "gpu_ok.c").write_text("int a(void) { return 1; }\n", encoding="utf-8")
        (work / "gpu_ok.cpp").write_text("int b() { return 2; }\n", encoding="utf-8")
        (work / "fallback_simd.c").write_text("int c(void) { return 3; }\n", encoding="utf-8")
        (work / "bler_conditioner.cpp").write_text("int d() { return 4; }\n", encoding="utf-8")
        (work / "failed.cpp").write_text("int e( { return 5; }\n", encoding="utf-8")
        h.compile(work, summary_state, ["/c", "/Fogpu_ok.obj", "gpu_ok.c"], {})
        h.compile(work, summary_state, ["/c", "/Fogpu_ok_cpp.obj", "/std:c++20", "gpu_ok.cpp"], {})
        h.compile(work, summary_state, ["/c", "/Fofallback_simd.obj", "fallback_simd.c"],
                  {"gpu2exe": {"mode": "fail_simd"}})
        h.compile(work, summary_state, ["/c", "/Fobler.obj", "/std:c++20", "bler_conditioner.cpp"], {})
        h.compile(work, summary_state, ["/c", "/Fofailed.obj", "/std:c++20", "failed.cpp"],
                  {"front": {"mode": "fail_parse"}, "cl": {"mode": "fail_parse"}})
        s = h.summary(summary_state)
        lines = s.stdout.strip().splitlines()
        header = lines[0] if lines else ""
        check("Summary prints compact header",
              s.returncode == 0 and len(lines) <= 8
              and "5 TUs" in header and "GPU 2 (C 1, C++ 1, direct-IR 0)" in header
              and "CPU-O2 1" in header and "MSVC fallback 1" in header
              and "failed 1" in header, (s.stdout, s.stderr))
        check("Summary reports timing",
              bool(re.search(r"total \d+\.\d+s \(GPU \d+\.\d+s, CPU \d+\.\d+s\)", header)), header)
        check("Summary reports fallback reasons and TUs",
              "fallback reasons: gpu2exe_unsupported_simd=1" in s.stdout
              and "fallback TUs: fallback_simd.c" in s.stdout
              and "CPU-O2 TUs: bler_conditioner.cpp" in s.stdout
              and "failed TUs: failed.cpp" in s.stdout, s.stdout)
        sv = h.summary(summary_state, extra=["--verbose"])
        check("Verbose summary lists per-TU routes",
              "[gpu_c] gpu_ok.c" in sv.stdout and "[msvc_fallback] fallback_simd.c" in sv.stdout
              and "[cpu_o2] bler_conditioner.cpp" in sv.stdout, sv.stdout)
        h.reset(summary_state)
        sr = h.summary(summary_state)
        check("Reset summary clears state", sr.returncode == 0
              and "no TUs recorded" in sr.stdout, sr.stdout)

        # 13. TEMP/TMP respected for default state and temp files; cleaned up.
        custom_tmp = base / "custom_tmp"
        custom_tmp.mkdir()
        work = make_work(base, "temp_env")
        (work / "temp.c").write_text("int temp_tu(void) { return 14; }\n", encoding="utf-8")
        r = h.compile(work, None, ["/c", "/Fotemp.obj", "temp.c"], {},
                      env_extra={"TEMP": str(custom_tmp), "TMP": str(custom_tmp)})
        default_state = custom_tmp / "gpu2exe_driver" / "state.jsonl"
        leftovers = list(custom_tmp.glob("gpu2exe_driver_*"))
        check("Default state file lives under TEMP/TMP",
              r.returncode == 0 and default_state.is_file()
              and "gpu_c" in default_state.read_text(encoding="utf-8"),
              (r.stderr, list(custom_tmp.iterdir())))
        check("Temporary work directory is cleaned up", not leftovers, leftovers)

        # 14. Works from any cwd with relative source and relative /Fo paths.
        work = make_work(base, "rel_cwd")
        nested = work / "nested"
        nested.mkdir()
        (nested / "rel.c").write_text("int rel(void) { return 15; }\n", encoding="utf-8")
        state = base / "rel_cwd.jsonl"
        r = h.compile(work, state, ["/c", "/Fonested/rel.obj", "nested/rel.c"], {})
        recs = h.read_state(state)
        check("Relative source and /Fo work from arbitrary cwd",
              r.returncode == 0 and (work / "nested" / "rel.obj").is_file()
              and len(recs) == 1 and recs[0]["tu"] == "nested/rel.c"
              and recs[0]["route"] == "gpu_c", (r.stderr, recs))

        # 15. Response file expansion and non-compile pass-through to cl.
        work = make_work(base, "rsp")
        (work / "rsp.c").write_text("int rsp(void) { return 16; }\n", encoding="utf-8")
        rsp = work / "compile.rsp"
        rsp.write_text('/c /Forsp.obj "rsp.c"\n', encoding="utf-8")
        state = base / "rsp.jsonl"
        r = h.compile(work, state, ["@" + str(rsp)], {})
        recs = h.read_state(state)
        check("Response file args are expanded",
              r.returncode == 0 and len(recs) == 1 and recs[0]["route"] == "gpu_c",
              (r.stderr, recs))

        h.clear_log()
        h.write_config({})
        cmd = [PY, str(DRIVER), "--cl", str(h.tools / "cl.py"), "/nologo", "/Fe:app.exe", "a.obj"]
        r = subprocess.run(cmd, cwd=str(work), env=h.env(), capture_output=True, text=True,
                           errors="replace", timeout=60)
        check("Non-compile invocation passes through to cl",
              r.returncode == 0 and len(h.calls("cl")) == 1
              and "fake cl passthrough" in r.stdout, (r.stdout, r.stderr))

        # 16. Multi-source --jobs batches GPU C compiles and excludes/retries failing TUs.
        work = make_work(base, "batch_c")
        for name in ("good_a.c", "bad_b.c", "good_c.c"):
            (work / name).write_text("int %s(void) { return 17; }\n" % name[:-2], encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "batch_c.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/",
                       "good_a.c", "bad_b.c", "good_c.c"],
                      {"gpu2exe": {"fail_names": ["bad_b.c"]}},
                      driver_opts=["--jobs", "2"])
        gpu = h.calls("gpu2exe")
        cl = h.calls("cl")
        recs = h.read_state(state)
        routes = {rec["tu"]: rec["route"] for rec in recs}
        batch_args = [c["argv"] for c in gpu]
        check("Multi-source C batch succeeds with fallback",
              r.returncode == 0 and all((outdir / (n + ".obj")).is_file()
                                        for n in ("good_a", "bad_b", "good_c")),
              (r.returncode, r.stdout, r.stderr))
        check("Multi-source C batch uses --outdir and retries without failing TU",
              len(gpu) == 2 and all("--outdir" in a and "-o" not in a for a in batch_args)
              and sum(1 for a in batch_args[0] if a.endswith(".c")) == 3
              and sum(1 for a in batch_args[1] if a.endswith(".c")) == 2,
              batch_args)
        check("Multi-source C failing TU falls back to cl /c",
              len(cl) == 1 and len(recs) == 3
              and routes.get("good_a.c") == "gpu_c"
              and routes.get("good_c.c") == "gpu_c"
              and routes.get("bad_b.c") == "msvc_fallback", (cl, routes))

        # 17. Multi-source C++ preprocesses in parallel and batches generated C on GPU.
        work = make_work(base, "batch_cpp")
        for name in ("foo.cpp", "bar.cpp"):
            (work / name).write_text("int %s() { return 18; }\n" % name[:-4], encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "batch_cpp.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20",
                       "foo.cpp", "bar.cpp"],
                      {}, driver_opts=["--jobs", "2"])
        cl = h.calls("cl")
        front = h.calls("front")
        gpu = h.calls("gpu2exe")
        recs = h.read_state(state)
        check("Multi-source C++ batch succeeds on GPU",
              r.returncode == 0 and len(recs) == 2
              and all(rec["route"] == "gpu_cpp" for rec in recs)
              and all((outdir / (n + ".obj")).is_file() for n in ("foo", "bar")),
              (r.returncode, r.stderr, recs))
        check("Multi-source C++ preprocessing runs per TU and GPU calls use batch --outdir",
              len(cl) == 2 and all("/P" in c["argv"] for c in cl)
              and len(front) == 2 and len(gpu) >= 1
              and all("--outdir" in g["argv"] and "-o" not in g["argv"] for g in gpu)
              and sum(1 for g in gpu for a in g["argv"] if a.endswith(".c")) == 2,
              (cl, front, gpu))

        # 18. Multi-source front failures fall back to cl /c in parallel workers.
        work = make_work(base, "batch_cpp_fb")
        for name in ("one.cpp", "two.cpp"):
            (work / name).write_text("int %s() { return 19; }\n" % name[:-4], encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "batch_cpp_fb.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20",
                       "one.cpp", "two.cpp"],
                      {"front": {"mode": "fail_parse"}},
                      driver_opts=["--jobs", "2"])
        cl = h.calls("cl")
        recs = h.read_state(state)
        check("Multi-source C++ fallbacks succeed in parallel",
              r.returncode == 0 and len(recs) == 2
              and all(rec["route"] == "msvc_fallback" and rec["reason"] == "front_parse_error"
                      for rec in recs)
              and len(h.calls("gpu2exe")) == 0 and len(h.calls("front")) == 2
              and len(cl) == 4
              and all((outdir / (n + ".obj")).is_file() for n in ("one", "two")),
              (r.returncode, r.stderr, recs, cl))

        # 19. Optional generated-C size cap routes large frontend outputs to MSVC fallback.
        work = make_work(base, "c_size_cap")
        (work / "biggen.cpp").write_text("int biggen() { return 20; }\n", encoding="utf-8")
        obj = work / "biggen.obj"
        state = base / "c_size_cap.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(obj), "/std:c++20", "biggen.cpp"],
                      {}, driver_opts=["--max-gpu-c-bytes", "5"])
        cl = h.calls("cl")
        recs = h.read_state(state)
        check("Generated-C size cap skips GPU and falls back to MSVC",
              r.returncode == 0 and obj.is_file() and len(h.calls("gpu2exe")) == 0
              and len(cl) == 2 and all("/P" in c["argv"] or "/c" in c["argv"] for c in cl)
              and len(recs) == 1 and recs[0]["route"] == "msvc_fallback"
              and recs[0]["reason"] == "front_c_too_large", (r.returncode, r.stderr, recs, cl))

        # 20. GPU front with Direct IR uses --ir-bundle without --cpu and gpu2exe --from-ir.
        work = make_work(base, "gpu_front_ir")
        (work / "gf.cpp").write_text("int gf() { return 21; }\n", encoding="utf-8")
        obj = work / "gf.obj"
        state = base / "gpu_front_ir.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(obj), "/std:c++20", "gf.cpp"],
                      {}, driver_opts=["--gpu-front", "--direct-ir"])
        fg = h.calls("front_gpu")
        fc = h.calls("front")
        gpu = h.calls("gpu2exe")
        recs = h.read_state(state)
        fga = fg[0]["argv"] if fg else []
        gga = gpu[0]["argv"] if gpu else []
        check("GPU front Direct IR succeeds on GPU",
              r.returncode == 0 and obj.is_file() and len(fg) == 1 and len(fc) == 0
              and len(gpu) == 1 and recs and recs[0]["route"] == "gpu_direct_ir",
              (r.returncode, r.stderr, recs, fg, gpu))
        check("GPU front Direct IR uses non-CPU front and --from-ir",
              "--cpu" not in fga and "--export-all" in fga and "--ir-bundle" in fga
              and fga[-1].endswith(".i")
              and "-c" in gga and "--from-ir" in gga and "-o" in gga,
              (fga, gga))

        # 21. GPU front IR gaps fall back to CPU front C emission, not MSVC.
        work = make_work(base, "gpu_front_ir_gap")
        (work / "gap.cpp").write_text("int gap() { return 22; }\n", encoding="utf-8")
        obj = work / "gap.obj"
        state = base / "gpu_front_ir_gap.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(obj), "/std:c++20", "gap.cpp"],
                      {"front_gpu": {"mode": "ir_gap"}},
                      driver_opts=["--gpu-front", "--direct-ir"])
        fg = h.calls("front_gpu")
        fc = h.calls("front")
        gpu = h.calls("gpu2exe")
        cl = h.calls("cl")
        recs = h.read_state(state)
        fca = fc[0]["argv"] if fc else []
        gga = gpu[0]["argv"] if gpu else []
        check("GPU front IR gap falls back to CPU front C output",
              r.returncode == 0 and obj.is_file() and len(fg) == 1 and len(fc) == 1
              and len(gpu) == 1 and len(cl) == 1
              and recs and recs[0]["route"] == "gpu_cpp"
              and recs[0].get("front_fallback") == "front_ir_gap",
              (r.returncode, r.stderr, recs, fg, fc, gpu, cl))
        check("GPU front fallback invokes CPU front C path and gpu2exe -c",
              "--cpu" in fca and "--all" in fca and "--export-all" in fca
              and fca[-1].endswith(".c")
              and "-c" in gga and "--from-ir" not in gga
              and any(a.endswith(".c") for a in gga), (fca, gga))

        # 22. gpu2exe --from-ir failure also falls back to CPU front C emission.
        work = make_work(base, "gpu_front_ir_gpu_fb")
        (work / "gfb.cpp").write_text("int gfb() { return 23; }\n", encoding="utf-8")
        obj = work / "gfb.obj"
        state = base / "gpu_front_ir_gpu_fb.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(obj), "/std:c++20", "gfb.cpp"],
                      {"gpu2exe": {"fail_from_ir": True}},
                      driver_opts=["--gpu-front", "--direct-ir"])
        fg = h.calls("front_gpu")
        fc = h.calls("front")
        gpu = h.calls("gpu2exe")
        recs = h.read_state(state)
        check("gpu2exe --from-ir failure falls back to CPU front C + gpu2exe -c",
              r.returncode == 0 and obj.is_file() and len(fg) == 1 and len(fc) == 1
              and len(gpu) == 2 and any("--from-ir" in g["argv"] for g in gpu)
              and any("--from-ir" not in g["argv"] and any(a.endswith(".c") for a in g["argv"])
                      for g in gpu)
              and recs and recs[0]["route"] == "gpu_cpp"
              and recs[0].get("front_fallback") == "gpu2exe_failed",
              (r.returncode, r.stderr, recs, fg, fc, gpu))

        # 23. Parallel multi-source GPU front Direct IR path.
        work = make_work(base, "batch_gpu_front_ir")
        for name in ("gf1.cpp", "gf2.cpp"):
            (work / name).write_text("int %s() { return 24; }\n" % name[:-4], encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "batch_gpu_front_ir.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20",
                       "gf1.cpp", "gf2.cpp"],
                      {}, driver_opts=["--jobs", "2", "--gpu-front", "--direct-ir",
                                       "--from-ir-batch-max", "1"])
        fg = h.calls("front_gpu")
        fc = h.calls("front")
        gpu = h.calls("gpu2exe")
        recs = h.read_state(state)
        check("Parallel GPU front Direct IR succeeds for all TUs",
              r.returncode == 0 and len(recs) == 2 and len(fg) == 2 and len(fc) == 0
              and len(gpu) == 2 and all(rec["route"] == "gpu_direct_ir" for rec in recs)
              and all((outdir / (n + ".obj")).is_file() for n in ("gf1", "gf2")),
              (r.returncode, r.stderr, recs, fg, gpu))

        # 24. Parallel GPU front IR gap fallback to CPU front C batch.
        work = make_work(base, "batch_gpu_front_gap")
        for name in ("gp1.cpp", "gp2.cpp"):
            (work / name).write_text("int %s() { return 25; }\n" % name[:-4], encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "batch_gpu_front_gap.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20",
                       "gp1.cpp", "gp2.cpp"],
                      {"front_gpu": {"mode": "ir_gap"}},
                      driver_opts=["--jobs", "2", "--gpu-front", "--direct-ir"])
        fg = h.calls("front_gpu")
        fc = h.calls("front")
        gpu = h.calls("gpu2exe")
        recs = h.read_state(state)
        check("Parallel GPU front IR gap falls back to CPU front C batch",
              r.returncode == 0 and len(recs) == 2 and len(fg) == 2 and len(fc) == 2
              and len(gpu) >= 1 and all("--outdir" in g["argv"] for g in gpu)
              and all(rec["route"] == "gpu_cpp" and rec.get("front_fallback") == "front_ir_gap"
                      for rec in recs)
              and all((outdir / (n + ".obj")).is_file() for n in ("gp1", "gp2")),
              (r.returncode, r.stderr, recs, fg, fc, gpu))

        # 25. Work-stealing flag parsing: default off, aliases, threshold validation.
        import importlib.util
        sys.path.insert(0, str(ROOT / "scripts"))
        try:
            spec = importlib.util.spec_from_file_location("_driver_parse_test", str(DRIVER))
            driver_mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(driver_mod)
        finally:
            sys.path.remove(str(ROOT / "scripts"))
        opts_default, _ = driver_mod.parse_driver_args(["/c", "x.c"])
        opts_steal, _ = driver_mod.parse_driver_args(
            ["--work-steal", "--steal-min-bytes", "123", "/c", "x.c"])
        opts_alias, _ = driver_mod.parse_driver_args(["--cpu-steal", "/c", "x.c"])
        bad_threshold = False
        try:
            driver_mod.parse_driver_args(["--steal-min-bytes", "nope", "/c", "x.c"])
        except driver_mod.DriverError:
            bad_threshold = True
        check("Work-steal options parse with default off and aliases",
              opts_default["work_steal"] is False and opts_default["steal_min_bytes"] == 65536
              and opts_steal["work_steal"] is True and opts_steal["steal_min_bytes"] == 123
              and opts_alias["work_steal"] is True and bad_threshold,
              (opts_default, opts_steal, opts_alias, bad_threshold))

        big_c = "int heavy(void) { return 21; }\n/*" + ("x" * 70000) + "*/\n"

        # 26. Disabled default: heavy TU stays on the GPU batch without work-stealing.
        work = make_work(base, "steal_disabled")
        (work / "heavy.c").write_text(big_c, encoding="utf-8")
        (work / "light.c").write_text("int light(void) { return 22; }\n", encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "steal_disabled.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "heavy.c", "light.c"],
                      {}, driver_opts=["--jobs", "2"])
        gpu = h.calls("gpu2exe")
        cl = h.calls("cl")
        recs = h.read_state(state)
        routes = {rec["tu"]: rec["route"] for rec in recs}
        check("Work-steal disabled keeps heavy TU on GPU and calls no cl",
              r.returncode == 0 and len(cl) == 0 and len(gpu) >= 1
              and any("heavy.c" in g["argv"] for g in gpu)
              and routes.get("heavy.c") == "gpu_c" and routes.get("light.c") == "gpu_c"
              and all((outdir / (n + ".obj")).is_file() for n in ("heavy", "light")),
              (r.returncode, r.stderr, cl, gpu, routes))

        # 27. Idle CPU worker steals heavy C TU while GPU batches the light TUs.
        work = make_work(base, "steal_c")
        (work / "heavy.c").write_text(big_c, encoding="utf-8")
        (work / "light_a.c").write_text("int light_a(void) { return 23; }\n", encoding="utf-8")
        (work / "light_b.c").write_text("int light_b(void) { return 24; }\n", encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "steal_c.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/",
                       "heavy.c", "light_a.c", "light_b.c"],
                      {}, driver_opts=["--jobs", "2", "--work-steal"])
        gpu = h.calls("gpu2exe")
        cl = h.calls("cl")
        recs = h.read_state(state)
        routes = {rec["tu"]: rec for rec in recs}
        cl_argv = cl[0]["argv"] if cl else []
        check("Idle CPU worker steals heavy TU and compiles with cl",
              r.returncode == 0 and len(recs) == 3 and len(cl) == 1
              and routes.get("heavy.c", {}).get("route") == "cpu_steal"
              and routes.get("heavy.c", {}).get("status") == "CPU_STEAL"
              and routes.get("heavy.c", {}).get("reason") == "work_steal"
              and routes.get("light_a.c", {}).get("route") == "gpu_c"
              and routes.get("light_b.c", {}).get("route") == "gpu_c"
              and "/c" in cl_argv and "heavy.c" in cl_argv
              and all((outdir / (n + ".obj")).is_file()
                      for n in ("heavy", "light_a", "light_b")),
              (r.returncode, r.stderr, routes, cl, gpu))
        check("Stolen TU is excluded from GPU batch inputs",
              len(gpu) >= 1 and all("heavy.c" not in g["argv"] for g in gpu),
              gpu)
        s = h.summary(state)
        sv = h.summary(state, extra=["--verbose"])
        check("Summary reports CPU-steal count, TUs and verbose route",
              s.returncode == 0 and "CPU-steal 1" in s.stdout
              and "CPU-steal TUs: heavy.c" in s.stdout
              and "[cpu_steal] heavy.c" in sv.stdout, (s.stdout, sv.stdout))

        # 28. --cpu-steal alias steals heavy C++ TU using source-size heuristic.
        work = make_work(base, "steal_cpp")
        (work / "heavy.cpp").write_text(big_c, encoding="utf-8")
        (work / "light.cpp").write_text("int light_cpp() { return 25; }\n", encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "steal_cpp.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20",
                       "heavy.cpp", "light.cpp"],
                      {}, driver_opts=["--jobs", "2", "--cpu-steal"])
        cl = h.calls("cl")
        recs = h.read_state(state)
        routes = {rec["tu"]: rec for rec in recs}
        heavy_cl = [c["argv"] for c in cl if "heavy.cpp" in c["argv"] and "/c" in c["argv"]]
        check("--cpu-steal alias steals heavy C++ TU after frontend",
              r.returncode == 0 and len(recs) == 2
              and routes.get("heavy.cpp", {}).get("route") == "cpu_steal"
              and routes.get("light.cpp", {}).get("route") == "gpu_cpp"
              and len(heavy_cl) == 1 and "/P" not in heavy_cl[0]
              and all((outdir / (n + ".obj")).is_file() for n in ("heavy", "light")),
              (r.returncode, r.stderr, routes, cl))

        # 29. Stolen CPU compile failure retries GPU once without re-stealing.
        work = make_work(base, "steal_retry")
        (work / "heavy.c").write_text(big_c, encoding="utf-8")
        (work / "light.c").write_text("int light(void) { return 26; }\n", encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "steal_retry.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "heavy.c", "light.c"],
                      {"cl": {"mode": "fail_parse"}},
                      driver_opts=["--jobs", "2", "--work-steal"])
        cl = h.calls("cl")
        gpu = h.calls("gpu2exe")
        recs = h.read_state(state)
        routes = {rec["tu"]: rec for rec in recs}
        check("Failed stolen cl compile retries GPU and succeeds",
              r.returncode == 0 and len(recs) == 2
              and routes.get("heavy.c", {}).get("route") == "gpu_c"
              and routes.get("light.c", {}).get("route") == "gpu_c"
              and len(cl) == 1 and len(gpu) >= 1
              and any("heavy.c" in g["argv"] for g in gpu),
              (r.returncode, r.stderr, routes, cl, gpu))

        # 30. GPU failure fallback still works alongside stolen CPU TU.
        work = make_work(base, "steal_fb")
        (work / "heavy.c").write_text(big_c, encoding="utf-8")
        (work / "broken.c").write_text("int broken(void) { return 27; }\n", encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "steal_fb.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "heavy.c", "broken.c"],
                      {"gpu2exe": {"fail_names": ["broken.c"]}},
                      driver_opts=["--jobs", "2", "--work-steal"])
        recs = h.read_state(state)
        routes = {rec["tu"]: rec for rec in recs}
        check("Stolen TU success and GPU failure fallback coexist",
              r.returncode == 0 and len(recs) == 2
              and routes.get("heavy.c", {}).get("route") == "cpu_steal"
              and routes.get("broken.c", {}).get("route") == "msvc_fallback"
              and routes.get("broken.c", {}).get("reason") == "gpu2exe_failed"
              and all((outdir / (n + ".obj")).is_file() for n in ("heavy", "broken")),
              (r.returncode, r.stderr, routes))

        # 31. Work-steal keeps CPU_O2 and max-gpu-c-bytes routing intact.
        work = make_work(base, "steal_o2_cap")
        (work / "bler_conditioner.cpp").write_text(big_c, encoding="utf-8")
        (work / "biggen.cpp").write_text(big_c, encoding="utf-8")
        (work / "plain.c").write_text("int plain(void) { return 28; }\n", encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "steal_o2_cap.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20",
                       "bler_conditioner.cpp", "biggen.cpp", "plain.c"],
                      {}, driver_opts=["--jobs", "2", "--work-steal",
                                       "--max-gpu-c-bytes", "5"])
        recs = h.read_state(state)
        routes = {rec["tu"]: rec for rec in recs}
        cl = h.calls("cl")
        o2_cl = [c["argv"] for c in cl
                 if "bler_conditioner.cpp" in c["argv"] and "/O2" in c["argv"]]
        check("Work-steal respects CPU_O2 and max-gpu-c-bytes routing",
              r.returncode == 0 and len(recs) == 3
              and routes.get("bler_conditioner.cpp", {}).get("route") == "cpu_o2"
              and routes.get("biggen.cpp", {}).get("route") == "msvc_fallback"
              and routes.get("biggen.cpp", {}).get("reason") == "front_c_too_large"
              and routes.get("plain.c", {}).get("route") == "gpu_c"
              and len(o2_cl) == 1
              and all((outdir / (n + ".obj")).is_file()
                      for n in ("bler_conditioner", "biggen", "plain")),
              (r.returncode, r.stderr, routes, cl))

        # 32. --pch is opt-in and default off for multi-source C++ builds.
        work = make_work(base, "pch_default_off")
        (work / "p1.cpp").write_text("int p1() { return 1; }\n", encoding="utf-8")
        (work / "p2.cpp").write_text("int p2() { return 2; }\n", encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "pch_default_off.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20", "p1.cpp", "p2.cpp"],
                      {}, driver_opts=["--jobs", "2"])
        front = h.calls("front")
        recs = h.read_state(state)
        check("PCH disabled by default on multi-source build",
              r.returncode == 0 and len(recs) == 2 and len(front) == 2
              and all("--emit-pch" not in c["argv"] and "--use-pch" not in c["argv"] for c in front)
              and all((outdir / (n + ".obj")).is_file() for n in ("p1", "p2")),
              (r.returncode, r.stderr, front))

        # 33. --pch emits one cached snapshot, uses it for both TUs, and keeps /EP preprocessing.
        work = make_work(base, "pch_on")
        (work / "p1.cpp").write_text("int shared_p1() { return 1; }\n", encoding="utf-8")
        (work / "p2.cpp").write_text("int shared_p2() { return 2; }\n", encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "pch_on.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20", "p1.cpp", "p2.cpp"],
                      {}, driver_opts=["--jobs", "2", "--pch"])
        cl = h.calls("cl")
        front = h.calls("front")
        recs = h.read_state(state)
        emit = [c for c in front if "--emit-pch" in c["argv"]]
        use = [c for c in front if "--use-pch" in c["argv"]]
        cache_dir = h.tmp / "gpu2exe_pch_cache"
        cached = list(cache_dir.glob("*.pch")) if cache_dir.is_dir() else []
        cl_pre = [c for c in cl if "/P" in c["argv"]]
        check("--pch emits one snapshot and uses it for both TUs",
              r.returncode == 0 and len(recs) == 2 and len(emit) == 1 and len(use) == 2
              and all(rec["route"] == "gpu_cpp" for rec in recs)
              and all((outdir / (n + ".obj")).is_file() for n in ("p1", "p2")),
              (r.returncode, r.stderr, front, recs))
        check("--pch preprocessing matches normal /P path without /EP and front gets --use-pch",
              len(cl_pre) == 2 and all("/P" in c["argv"] and "/EP" not in c["argv"] for c in cl_pre)
              and all("--use-pch" in c["argv"] for c in use)
              and all(c["argv"][c["argv"].index("--use-pch") + 1].endswith(".pch") for c in use),
              (cl_pre, use))
        check("--pch writes GXPCH001 cache entry",
              len(cached) == 1 and cached[0].read_bytes().startswith(b"GXPCH001"),
              cached)

        # 34. A second identical build reuses the cached snapshot without --emit-pch.
        outdir2 = work / "objs2"
        outdir2.mkdir()
        state2 = base / "pch_reuse.jsonl"
        r = h.compile(work, state2,
                      ["/nologo", "/c", "/Fo" + str(outdir2) + "/", "/std:c++20", "p1.cpp", "p2.cpp"],
                      {}, driver_opts=["--jobs", "2", "--pch"])
        front = h.calls("front")
        recs = h.read_state(state2)
        emit = [c for c in front if "--emit-pch" in c["argv"]]
        use = [c for c in front if "--use-pch" in c["argv"]]
        check("--pch cache reuse skips emit and still uses snapshot",
              r.returncode == 0 and len(recs) == 2 and len(emit) == 0 and len(use) == 2
              and all((outdir2 / (n + ".obj")).is_file() for n in ("p1", "p2")),
              (r.returncode, r.stderr, front, recs))

        # 35. --emit-pch failure falls back to the normal frontend path.
        shutil.rmtree(h.tmp / "gpu2exe_pch_cache", ignore_errors=True)
        work = make_work(base, "pch_emit_fail")
        (work / "p1.cpp").write_text("int ef1() { return 1; }\n", encoding="utf-8")
        (work / "p2.cpp").write_text("int ef2() { return 2; }\n", encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "pch_emit_fail.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20", "p1.cpp", "p2.cpp"],
                      {"front": {"fail_emit_pch": True}}, driver_opts=["--jobs", "2", "--pch"])
        front = h.calls("front")
        recs = h.read_state(state)
        check("--pch emit failure falls back to normal frontend",
              r.returncode == 0 and len(recs) == 2 and len([c for c in front if "--emit-pch" in c["argv"]]) == 1
              and len([c for c in front if "--use-pch" in c["argv"]]) == 0
              and len([c for c in front if "--all" in c["argv"]]) == 2
              and all(rec["route"] == "gpu_cpp" for rec in recs)
              and all((outdir / (n + ".obj")).is_file() for n in ("p1", "p2")),
              (r.returncode, r.stderr, front, recs))

        # 36. --use-pch failure retries the TU without PCH and succeeds.
        work = make_work(base, "pch_use_fail")
        (work / "p1.cpp").write_text("int uf1() { return 1; }\n", encoding="utf-8")
        (work / "p2.cpp").write_text("int uf2() { return 2; }\n", encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "pch_use_fail.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20", "p1.cpp", "p2.cpp"],
                      {"front": {"fail_use_pch": True}}, driver_opts=["--jobs", "2", "--pch"])
        front = h.calls("front")
        recs = h.read_state(state)
        check("--use-pch failure falls back per TU to normal frontend",
              r.returncode == 0 and len(recs) == 2
              and len([c for c in front if "--use-pch" in c["argv"]]) == 2
              and len([c for c in front if "--use-pch" not in c["argv"] and "--all" in c["argv"]]) == 2
              and all(rec["route"] == "gpu_cpp" for rec in recs)
              and all((outdir / (n + ".obj")).is_file() for n in ("p1", "p2")),
              (r.returncode, r.stderr, front, recs))

        # 37. --pch composes with --direct-ir.
        shutil.rmtree(h.tmp / "gpu2exe_pch_cache", ignore_errors=True)
        work = make_work(base, "pch_direct_ir")
        (work / "p1.cpp").write_text("int di1() { return 1; }\n", encoding="utf-8")
        (work / "p2.cpp").write_text("int di2() { return 2; }\n", encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "pch_direct_ir.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20", "p1.cpp", "p2.cpp"],
                      {}, driver_opts=["--jobs", "2", "--pch", "--direct-ir"])
        front = h.calls("front")
        recs = h.read_state(state)
        use = [c for c in front if "--use-pch" in c["argv"] and "--ir-bundle" in c["argv"]]
        check("--pch composes with --direct-ir bundles",
              r.returncode == 0 and len(recs) == 2 and len(use) == 2
              and len([c for c in front if "--emit-pch" in c["argv"]]) == 1
              and all(rec["route"] == "gpu_direct_ir" for rec in recs)
              and all(rec.get("pch_used") and rec.get("pch_prefix_len", 0) > 0
                      and rec.get("pch_cache_hit") is False for rec in recs)
              and all((outdir / (n + ".obj")).is_file() for n in ("p1", "p2")),
              (r.returncode, r.stderr, front, recs))

        # 37b. A second direct-IR run reuses the cached PCH snapshot and reports it.
        outdir2 = work / "objs2"
        outdir2.mkdir()
        state2 = base / "pch_direct_ir_reuse.jsonl"
        r = h.compile(work, state2,
                      ["/nologo", "/c", "/Fo" + str(outdir2) + "/", "/std:c++20", "p1.cpp", "p2.cpp"],
                      {}, driver_opts=["--jobs", "2", "--pch", "--direct-ir"])
        front = h.calls("front")
        recs = h.read_state(state2)
        use = [c for c in front if "--use-pch" in c["argv"] and "--ir-bundle" in c["argv"]]
        check("--pch direct-IR cache reuse reports hit on both TUs",
              r.returncode == 0 and len(recs) == 2 and len(use) == 2
              and len([c for c in front if "--emit-pch" in c["argv"]]) == 0
              and all(rec["route"] == "gpu_direct_ir" and rec.get("pch_used")
                      and rec.get("pch_cache_hit") is True for rec in recs)
              and all((outdir2 / (n + ".obj")).is_file() for n in ("p1", "p2")),
              (r.returncode, r.stderr, front, recs))

        # 37c. A truncated cached snapshot is re-emitted instead of reused forever.
        cached = sorted((h.tmp / "gpu2exe_pch_cache").glob("*.pch"))
        if cached:
            raw = cached[0].read_bytes()
            cached[0].write_bytes(raw[:-1])
        outdir3 = work / "objs3"
        outdir3.mkdir()
        state3 = base / "pch_direct_ir_corrupt.jsonl"
        r = h.compile(work, state3,
                      ["/nologo", "/c", "/Fo" + str(outdir3) + "/", "/std:c++20", "p1.cpp", "p2.cpp"],
                      {}, driver_opts=["--jobs", "2", "--pch", "--direct-ir"])
        front = h.calls("front")
        recs = h.read_state(state3)
        check("--pch rejects truncated cached snapshot and re-emits it",
              r.returncode == 0 and len(recs) == 2 and len(cached) == 1
              and len([c for c in front if "--emit-pch" in c["argv"]]) == 1
              and all(rec.get("pch_used") and rec.get("pch_cache_hit") is False for rec in recs),
              (r.returncode, r.stderr, front, recs))

        # 37d. Separate include clusters get their own cached snapshots.
        shutil.rmtree(h.tmp / "gpu2exe_pch_cache", ignore_errors=True)
        work = make_work(base, "pch_clusters")
        cluster_a = '#line 1 "godot_defs.hpp"\n' + "".join(
            "int godot_shared_decl_%d;\n" % i for i in range(120))
        cluster_b = '#line 1 "other_lib.hpp"\n' + "".join(
            "int other_shared_decl_%d;\n" % i for i in range(120))
        pre_by_src = {}
        for name, cluster, hdr in (
            ("p1.cpp", cluster_a, "godot_defs.hpp"),
            ("p2.cpp", cluster_a, "godot_defs.hpp"),
            ("p3.cpp", cluster_b, "other_lib.hpp"),
            ("p4.cpp", cluster_b, "other_lib.hpp"),
        ):
            stem = name[:-4]
            pre_by_src[name] = '#line 1 "%s.cpp"\n%s#line 2 "%s.cpp"\nint %s_fn() { return 1; }\n' % (
                stem, cluster, stem, stem)
            (work / name).write_text("int %s_fn() { return 1; }\n" % stem, encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "pch_clusters.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20",
                       "p1.cpp", "p2.cpp", "p3.cpp", "p4.cpp"],
                      {"cl": {"preprocess_by_source": pre_by_src}},
                      driver_opts=["--jobs", "4", "--pch", "--direct-ir"])
        front = h.calls("front")
        recs = h.read_state(state)
        use = [c for c in front if "--use-pch" in c["argv"]]
        emitted = [c for c in front if "--emit-pch" in c["argv"]]
        cache_files = list((h.tmp / "gpu2exe_pch_cache").glob("*.pch"))
        pch_paths = [c["argv"][c["argv"].index("--use-pch") + 1] for c in use]
        check("--pch clusters direct-IR TUs by shared anchor",
              r.returncode == 0 and len(recs) == 4 and len(use) == 4
              and len(emitted) == 2 and len(cache_files) == 2
              and len(set(pch_paths)) == 2
              and all(pch_paths.count(p) == 2 for p in set(pch_paths))
              and all(rec.get("pch_used") and rec.get("pch_prefix_len", 0) > 3000 for rec in recs),
              (r.returncode, r.stderr, front, recs))

        # 37e. A direct-IR PCH failure retries without PCH and records a PCH reason.
        work = make_work(base, "pch_direct_ir_fail")
        (work / "f1.cpp").write_text("int f1() { return 1; }\n", encoding="utf-8")
        (work / "f2.cpp").write_text("int f2() { return 2; }\n", encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "pch_direct_ir_fail.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20", "f1.cpp", "f2.cpp"],
                      {"front": {"fail_use_pch": True}},
                      driver_opts=["--jobs", "2", "--pch", "--direct-ir"])
        front = h.calls("front")
        recs = h.read_state(state)
        check("--pch direct-IR use failure retries without PCH",
              r.returncode == 0 and len(recs) == 2
              and len([c for c in front if "--use-pch" in c["argv"] and "--ir-bundle" in c["argv"]]) == 2
              and len([c for c in front if "--use-pch" not in c["argv"] and "--ir-bundle" in c["argv"]]) == 2
              and all(rec["route"] == "gpu_direct_ir" and rec.get("pch_fallback") == "front_pch_error"
                      and rec.get("pch_used") is False for rec in recs),
              (r.returncode, r.stderr, front, recs))

        # 37f. TUs whose prelude before the shared anchor has declarations skip PCH
        # instead of silently dropping those declarations.
        shutil.rmtree(h.tmp / "gpu2exe_pch_cache", ignore_errors=True)
        work = make_work(base, "pch_non_inert_prelude")
        pre_by_src = {}
        for name in ("q1.cpp", "q2.cpp"):
            stem = name[:-4]
            pre_by_src[name] = (
                '#line 1 "%s.cpp"\nstruct Lead { int x; };\nint lead_global = 1;\n'
                '#line 1 "shared_non_inert.hpp"\nint shared_non_inert_decl;\n'
                '#line 2 "%s.cpp"\nint %s_fn() { return 1; }\n' % (stem, stem, stem))
            (work / name).write_text("int %s_fn() { return 1; }\n" % stem, encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "pch_non_inert_prelude.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20", "q1.cpp", "q2.cpp"],
                      {"cl": {"preprocess_by_source": pre_by_src}},
                      driver_opts=["--jobs", "2", "--pch", "--direct-ir"])
        front = h.calls("front")
        recs = h.read_state(state)
        check("--pch skips non-inert TU preludes without failed frontend retries",
              r.returncode == 0 and len(recs) == 2 and len(front) == 2
              and all("--use-pch" not in c["argv"] and "--emit-pch" not in c["argv"] for c in front)
              and all(rec["route"] == "gpu_direct_ir" and "pch_used" not in rec for rec in recs),
              (r.returncode, r.stderr, front, recs))

        # 37g. Single-source --pch reports the skip instead of silently ignoring it.
        work = make_work(base, "pch_single")
        (work / "only.cpp").write_text("int only_one() { return 1; }\n", encoding="utf-8")
        obj = work / "only.obj"
        state = base / "pch_single.jsonl"
        r = h.compile(work, state, ["/nologo", "/c", "/Fo" + str(obj), "/std:c++20", "only.cpp"],
                      {}, driver_opts=["--pch", "--verbose", "--direct-ir"])
        front = h.calls("front")
        recs = h.read_state(state)
        check("--pch single-source invocation logs explicit skip",
              r.returncode == 0 and obj.is_file() and len(front) == 1
              and "PCH skipped: single-source invocation" in r.stderr
              and all("--use-pch" not in c["argv"] and "--emit-pch" not in c["argv"] for c in front)
              and len(recs) == 1 and recs[0]["route"] == "gpu_direct_ir",
              (r.returncode, r.stderr, front, recs))

        # 38. --pch is skipped with GPU front (no --use-pch support there).
        work = make_work(base, "pch_gpu_front")
        (work / "p1.cpp").write_text("int gf1() { return 1; }\n", encoding="utf-8")
        (work / "p2.cpp").write_text("int gf2() { return 2; }\n", encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "pch_gpu_front.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20", "p1.cpp", "p2.cpp"],
                      {}, driver_opts=["--jobs", "2", "--pch", "--gpu-front"])
        front_gpu = h.calls("front_gpu")
        front = h.calls("front")
        recs = h.read_state(state)
        check("--pch skipped for GPU front builds",
              r.returncode == 0 and len(recs) == 2 and len(front_gpu) == 2 and len(front) == 0
              and all("--emit-pch" not in c["argv"] and "--use-pch" not in c["argv"] for c in front_gpu)
              and all(rec["route"] == "gpu_cpp" for rec in recs),
              (r.returncode, r.stderr, front_gpu, front, recs))

        # 39. Blank/trivial common prefixes are rejected; normal path handles the TUs.
        for label, pre_text in (
            ("pch_blank_prefix", "\r\n" * 12),
            ("pch_directive_only_prefix", "#line 1 \"fake.i\"\r\n"),
        ):
            shutil.rmtree(h.tmp / "gpu2exe_pch_cache", ignore_errors=True)
            work = make_work(base, label)
            (work / "p1.cpp").write_text("int tr1() { return 1; }\n", encoding="utf-8")
            (work / "p2.cpp").write_text("int tr2() { return 2; }\n", encoding="utf-8")
            outdir = work / "objs"
            outdir.mkdir()
            state = base / (label + ".jsonl")
            r = h.compile(work, state,
                          ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20", "p1.cpp", "p2.cpp"],
                          {"cl": {"preprocess_text": pre_text}},
                          driver_opts=["--jobs", "2", "--pch"])
            front = h.calls("front")
            cl = h.calls("cl")
            recs = h.read_state(state)
            check("--pch rejects trivial prefix: " + label,
                  r.returncode == 0 and len(recs) == 2
                  and all("--emit-pch" not in c["argv"] and "--use-pch" not in c["argv"] for c in front)
                  and len([c for c in front if "--all" in c["argv"]]) == 2
                  and all(rec["route"] == "gpu_cpp" for rec in recs)
                  and all((outdir / (n + ".obj")).is_file() for n in ("p1", "p2"))
                  and len([c for c in cl if "/P" in c["argv"]]) == 2
                  and all("/EP" not in c["argv"] for c in cl),
                  (r.returncode, r.stderr, front, recs, cl))

        # 40. Leading blank lines before real declarations remain a valid shared prefix.
        shutil.rmtree(h.tmp / "gpu2exe_pch_cache", ignore_errors=True)
        work = make_work(base, "pch_leading_blanks")
        (work / "p1.cpp").write_text("int lb1() { return 1; }\n", encoding="utf-8")
        (work / "p2.cpp").write_text("int lb2() { return 2; }\n", encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "pch_leading_blanks.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20", "p1.cpp", "p2.cpp"],
                      {"cl": {"preprocess_text": "\r\n\r\n\r\nint shared_decl;\r\n"}},
                      driver_opts=["--jobs", "2", "--pch"])
        front = h.calls("front")
        recs = h.read_state(state)
        check("--pch accepts leading blank lines before real declarations",
              r.returncode == 0 and len(recs) == 2
              and len([c for c in front if "--emit-pch" in c["argv"]]) == 1
              and len([c for c in front if "--use-pch" in c["argv"]]) == 2
              and all(rec["route"] == "gpu_cpp" for rec in recs)
              and all((outdir / (n + ".obj")).is_file() for n in ("p1", "p2")),
              (r.returncode, r.stderr, front, recs))

        def make_pch_clusters(work, labels, delay_ms=0, fail_contains=None, suffix=""):
            pre_by_src = {}
            sources = []
            for label in labels:
                header = "cluster_%s.hpp" % label
                decl = (
                    "int cluster_%s_decl_0 = 1;\n"
                    "int cluster_%s_decl_1 = 2;\n" % (label.upper(), label.upper())
                )
                for side in ("a", "b"):
                    fname = "c_%s_%s%s.cpp" % (label, side, suffix)
                    stem = fname[:-4]
                    (work / fname).write_text(
                        "int %s_fn() { return 1; }\n" % stem, encoding="utf-8")
                    sources.append(fname)
                    pre_by_src[fname] = (
                        '#line 1 "%s"\n#line 1 "%s"\n%s#line 2 "%s"\n'
                        "int %s_body = %d;\n"
                        % (fname, header, decl, fname, stem, 1 if side == "a" else 2)
                    )
            front_cfg = {"emit_delay_ms": delay_ms}
            if fail_contains:
                front_cfg["fail_emit_contains"] = fail_contains
            return sources, {"cl": {"preprocess_by_source": pre_by_src}, "front": front_cfg}

        def emit_overlap(traces):
            events = []
            for rec in traces:
                if rec.get("tool") != "emit_trace":
                    continue
                events.append((float(rec.get("ts", 0.0)), 0 if rec.get("event") == "end" else 1))
            events.sort()
            active = 0
            peak = 0
            for _ts, kind in events:
                if kind == 1:
                    active += 1
                    peak = max(peak, active)
                else:
                    active = max(0, active - 1)
            return peak

        # 40a. Parallel PCH emit overlaps for 9 clusters and uses unique attempts.
        shutil.rmtree(h.tmp / "gpu2exe_pch_cache", ignore_errors=True)
        work = make_work(base, "pch_parallel_9")
        labels9 = ["alpha", "bravo", "charl", "delta", "echoo", "foxtr", "golff", "hotel", "india"]
        sources, cfg = make_pch_clusters(work, labels9, delay_ms=120)
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "pch_parallel_9.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20", *sources],
                      cfg, driver_opts=["--jobs", "4", "--pch", "--direct-ir"],
                      env_extra={"GPU2EXE_MEM_BUDGET_MB": "8192"})
        front = h.calls("front")
        emit = [c for c in front if "--emit-pch" in c["argv"]]
        use = [c for c in front if "--use-pch" in c["argv"]]
        traces = h.calls("emit_trace")
        cache_files = list((h.tmp / "gpu2exe_pch_cache").glob("*.pch"))
        emit_out = [c["argv"][c["argv"].index("--emit-pch") + 1] for c in emit]
        emit_in = [c["argv"][-1] for c in emit]
        recs = h.read_state(state)
        check("--pch parallel emit overlaps 9 clusters with unique attempts",
              r.returncode == 0 and len(recs) == 18 and len(emit) == 9 and len(use) == 18
              and len(cache_files) == 9 and emit_overlap(traces) >= 2
              and len(set(emit_out)) == 9 and len(set(emit_in)) == 9
              and len({str(pathlib.Path(p).parent) for p in emit_out}) == 9
              and all(p.read_bytes().startswith(b"GXPCH001") for p in cache_files)
              and all(rec.get("pch_used") for rec in recs)
              and all((outdir / (pathlib.Path(n).stem + ".obj")).is_file() for n in sources),
              (r.returncode, r.stderr, len(emit), len(use), emit_overlap(traces),
               emit_out, recs))

        # 40b. Warm rerun uses all cached snapshots with zero emit calls.
        outdir2 = work / "objs2"
        outdir2.mkdir()
        state2 = base / "pch_parallel_9_warm.jsonl"
        r = h.compile(work, state2,
                      ["/nologo", "/c", "/Fo" + str(outdir2) + "/", "/std:c++20", *sources],
                      cfg, driver_opts=["--jobs", "4", "--pch", "--direct-ir"])
        front = h.calls("front")
        emit = [c for c in front if "--emit-pch" in c["argv"]]
        use = [c for c in front if "--use-pch" in c["argv"]]
        recs = h.read_state(state2)
        check("--pch parallel warm rerun emits nothing and marks cache hits",
              r.returncode == 0 and len(recs) == 18 and len(emit) == 0 and len(use) == 18
              and all(rec.get("pch_used") and rec.get("pch_cache_hit") is True for rec in recs)
              and all((outdir2 / (pathlib.Path(n).stem + ".obj")).is_file() for n in sources),
              (r.returncode, r.stderr, front, recs))

        # 40c. Mixed cache hit and miss only emits the new cluster.
        shutil.rmtree(h.tmp / "gpu2exe_pch_cache", ignore_errors=True)
        work = make_work(base, "pch_parallel_mixed")
        sources_a, cfg_a = make_pch_clusters(work, ["soloo"])
        out_a = work / "objs_a"
        out_a.mkdir()
        r = h.compile(work, base / "pch_mixed_a.jsonl",
                      ["/nologo", "/c", "/Fo" + str(out_a) + "/", "/std:c++20", *sources_a],
                      cfg_a, driver_opts=["--jobs", "2", "--pch", "--direct-ir"])
        sources_ab, cfg_ab = make_pch_clusters(work, ["soloo", "tange"])
        out_ab = work / "objs_ab"
        out_ab.mkdir()
        state_ab = base / "pch_mixed_ab.jsonl"
        r = h.compile(work, state_ab,
                      ["/nologo", "/c", "/Fo" + str(out_ab) + "/", "/std:c++20", *sources_ab],
                      cfg_ab, driver_opts=["--jobs", "2", "--pch", "--direct-ir"])
        front = h.calls("front")
        emit = [c for c in front if "--emit-pch" in c["argv"]]
        use = [c for c in front if "--use-pch" in c["argv"]]
        recs = h.read_state(state_ab)
        soloo_hits = [rec for rec in recs if "soloo" in rec["tu"]]
        tange_hits = [rec for rec in recs if "tange" in rec["tu"]]
        check("--pch mixed warm/cold clusters only emit the new snapshot",
              r.returncode == 0 and len(emit) == 1 and len(use) == 4
              and len(soloo_hits) == 2 and len(tange_hits) == 2
              and all(rec.get("pch_used") and rec.get("pch_cache_hit") is True for rec in soloo_hits)
              and all(rec.get("pch_used") and rec.get("pch_cache_hit") is False for rec in tange_hits)
              and len({c["argv"][c["argv"].index("--use-pch") + 1] for c in use}) == 2,
              (r.returncode, r.stderr, emit, use, recs))

        # 40d. A selective parallel emit failure only drops PCH for that cluster.
        shutil.rmtree(h.tmp / "gpu2exe_pch_cache", ignore_errors=True)
        work = make_work(base, "pch_parallel_fail")
        sources, cfg = make_pch_clusters(
            work, ["alpha", "bravo", "charl", "delta"], delay_ms=20,
            fail_contains="cluster_BRAVO_decl")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "pch_parallel_fail.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20", *sources],
                      cfg, driver_opts=["--jobs", "3", "--pch", "--direct-ir"])
        front = h.calls("front")
        emit = [c for c in front if "--emit-pch" in c["argv"]]
        use = [c for c in front if "--use-pch" in c["argv"]]
        recs = h.read_state(state)
        bravo = [rec for rec in recs if "bravo" in rec["tu"]]
        others = [rec for rec in recs if "bravo" not in rec["tu"]]
        cache_files = list((h.tmp / "gpu2exe_pch_cache").glob("*.pch"))
        check("--pch partial parallel emit failure falls back only failed cluster",
              r.returncode == 0 and len(emit) == 4 and len(use) == 6
              and len(cache_files) == 3 and len(recs) == 8
              and all(rec.get("pch_used") and rec["route"] == "gpu_direct_ir" for rec in others)
              and all(not rec.get("pch_used") and rec["route"] == "gpu_direct_ir" for rec in bravo)
              and all((outdir / (pathlib.Path(n).stem + ".obj")).is_file() for n in sources),
              (r.returncode, r.stderr, emit, use, recs))

        # 40e. Invalid emitted snapshot is rejected by full validation.
        shutil.rmtree(h.tmp / "gpu2exe_pch_cache", ignore_errors=True)
        work = make_work(base, "pch_parallel_truncated")
        sources, cfg = make_pch_clusters(work, ["alpha"])
        cfg["front"]["emit_truncated"] = True
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "pch_parallel_truncated.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20", *sources],
                      cfg, driver_opts=["--jobs", "2", "--pch", "--direct-ir"])
        front = h.calls("front")
        emit = [c for c in front if "--emit-pch" in c["argv"]]
        use = [c for c in front if "--use-pch" in c["argv"]]
        recs = h.read_state(state)
        cache_files = list((h.tmp / "gpu2exe_pch_cache").glob("*.pch"))
        check("--pch rejects truncated emitted snapshot and uses normal path",
              r.returncode == 0 and len(emit) == 1 and len(use) == 0
              and len(cache_files) == 0 and len(recs) == 2
              and all(rec["route"] == "gpu_direct_ir" and not rec.get("pch_used") for rec in recs),
              (r.returncode, r.stderr, emit, use, recs))

        # 40f. Parallel and serial assignment/cache keys are deterministic.
        work = make_work(base, "pch_parallel_determinism")
        labels4 = ["alpha", "bravo", "charl", "delta"]
        sources, cfg = make_pch_clusters(work, labels4, delay_ms=30)
        det_results = {}
        for job_count in (1, 4):
            outdir = work / ("objs_j%d" % job_count)
            outdir.mkdir()
            cache_dir = work / ("work_j%d" % job_count)
            state = base / ("pch_det_j%d.jsonl" % job_count)
            r = h.compile(work, state,
                          ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20", *sources],
                          cfg, driver_opts=["--jobs", str(job_count), "--pch", "--direct-ir",
                                            "--work-dir", str(cache_dir)],
                          env_extra={"GPU2EXE_MEM_BUDGET_MB": "8192"})
            front = h.calls("front")
            emit = [c for c in front if "--emit-pch" in c["argv"]]
            traces = h.calls("emit_trace")
            recs = h.read_state(state)
            assignment = sorted(
                (rec["tu"], rec.get("pch_anchor"), rec.get("pch_prefix_len"))
                for rec in recs
            )
            cache_names = sorted(p.name for p in (cache_dir / "gpu2exe_pch_cache").glob("*.pch"))
            det_results[job_count] = (r.returncode, len(emit), emit_overlap(traces),
                                      assignment, cache_names)
        check("--pch parallel emit matches serial assignment and cache keys",
              det_results[1][0] == 0 and det_results[4][0] == 0
              and det_results[1][1] == 4 and det_results[4][1] == 4
              and det_results[1][2] <= 1 and det_results[4][2] >= 1
              and det_results[1][3] == det_results[4][3]
              and det_results[1][4] == det_results[4][4]
              and len(det_results[1][4]) == 4,
              det_results)

        def obj_cache_entries(work_dir):
            root = work_dir / "gpu2exe_obj_cache"
            entries = {}
            if not root.is_dir():
                return entries
            for entry in root.iterdir():
                if not entry.is_dir():
                    continue
                manifest_path = entry / "manifest.json"
                try:
                    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
                except (OSError, ValueError):
                    continue
                entries[pathlib.Path(manifest.get("source", "")).name] = entry
            return entries

        def dir_size(path):
            return sum(f.stat().st_size for f in path.rglob("*") if f.is_file())

        # 41. Warm object cache: identical rebuild copies cached objects and skips all tools.
        work = make_work(base, "obj_cache_hit")
        cache_dir = work / "cache"
        (work / "a.cpp").write_text("int cache_a() { return 1; }\n", encoding="utf-8")
        (work / "b.cpp").write_text("int cache_b() { return 2; }\n", encoding="utf-8")
        out1 = work / "objs1"
        out1.mkdir()
        state1 = base / "obj_cache_hit1.jsonl"
        cache_on = {"GPU2EXE_OBJ_CACHE": "1"}
        r = h.compile(work, state1,
                      ["/nologo", "/c", "/Fo" + str(out1) + "/", "/std:c++20", "a.cpp", "b.cpp"],
                      {}, driver_opts=["--jobs", "2", "--work-dir", str(cache_dir)],
                      env_extra=cache_on)
        calls1 = h.calls()
        recs1 = h.read_state(state1)
        check("object cache miss compiles normally with cache_hit false",
              r.returncode == 0 and len(recs1) == 2
              and all(rec.get("cache_hit") is False and rec["route"] == "gpu_cpp" for rec in recs1)
              and all((out1 / (n + ".obj")).is_file() for n in ("a", "b"))
              and len(obj_cache_entries(cache_dir)) == 2,
              (r.returncode, r.stderr, calls1, recs1))
        out2 = work / "objs2"
        out2.mkdir()
        state2 = base / "obj_cache_hit2.jsonl"
        r = h.compile(work, state2,
                      ["/nologo", "/c", "/Fo" + str(out2) + "/", "/std:c++20", "a.cpp", "b.cpp"],
                      {}, driver_opts=["--jobs", "2", "--work-dir", str(cache_dir)],
                      env_extra=cache_on)
        calls2 = h.calls()
        recs2 = h.read_state(state2)
        check("object cache hit skips cl, frontend and gpu2exe",
              r.returncode == 0 and len(recs2) == 2 and len(calls2) == 0
              and all(rec["route"] == "cached_obj" and rec["status"] == "CACHE_HIT"
                      and rec["cache_hit"] is True for rec in recs2)
              and all((out2 / (n + ".obj")).is_file()
                      and (out2 / (n + ".obj")).read_bytes() == (out1 / (n + ".obj")).read_bytes()
                      for n in ("a", "b")),
              (r.returncode, r.stderr, calls2, recs2))
        summary = h.summary(state2)
        check("object cache summary reports cached TUs",
              summary.returncode == 0 and "| cached 2 |" in summary.stdout
              and "cached TUs: a.cpp, b.cpp" in summary.stdout, summary.stdout)

        # 42. Source content and flag changes invalidate only the affected entries.
        (work / "a.cpp").write_text("int cache_a_changed() { return 3; }\n", encoding="utf-8")
        out3 = work / "objs3"
        out3.mkdir()
        state3 = base / "obj_cache_hit3.jsonl"
        r = h.compile(work, state3,
                      ["/nologo", "/c", "/Fo" + str(out3) + "/", "/std:c++20", "a.cpp", "b.cpp"],
                      {}, driver_opts=["--jobs", "2", "--work-dir", str(cache_dir)],
                      env_extra=cache_on)
        recs3 = {rec["tu"]: rec for rec in h.read_state(state3)}
        check("object cache source change invalidates only that TU",
              r.returncode == 0 and recs3["b.cpp"].get("cache_hit") is True
              and recs3["b.cpp"]["route"] == "cached_obj"
              and recs3["a.cpp"].get("cache_hit") is False
              and recs3["a.cpp"]["route"] == "gpu_cpp"
              and len(h.calls("front")) == 1,
              (r.returncode, r.stderr, h.calls(), recs3))
        out4 = work / "objs4"
        out4.mkdir()
        state4 = base / "obj_cache_hit4.jsonl"
        r = h.compile(work, state4,
                      ["/nologo", "/c", "/Fo" + str(out4) + "/", "/std:c++20", "/DPROJ=2",
                       "a.cpp", "b.cpp"],
                      {}, driver_opts=["--jobs", "2", "--work-dir", str(cache_dir)],
                      env_extra=cache_on)
        recs4 = h.read_state(state4)
        check("object cache flag change invalidates entries",
              r.returncode == 0 and len(recs4) == 2
              and all(rec.get("cache_hit") is False and rec["route"] == "gpu_cpp" for rec in recs4)
              and len(h.calls("front")) == 2,
              (r.returncode, r.stderr, h.calls(), recs4))

        # 43. Included header mtime/content changes invalidate cached entries.
        work = make_work(base, "obj_cache_header")
        cache_dir = work / "cache"
        header = work / "user_header.hpp"
        header.write_text("int from_header = 1;\n", encoding="utf-8")
        pre_text = '#line 1 "user_header.hpp"\nint from_header;\n#line 2 "hdr_tu.cpp"\nint hdr_tu;\n'
        (work / "h1.cpp").write_text("int hdr_tu1() { return 1; }\n", encoding="utf-8")
        (work / "h2.cpp").write_text("int hdr_tu2() { return 2; }\n", encoding="utf-8")
        out = work / "objs"
        out.mkdir()
        hdr_cfg = {"cl": {"preprocess_text": pre_text}}
        r = h.compile(work, base / "obj_cache_hdr1.jsonl",
                      ["/nologo", "/c", "/Fo" + str(out) + "/", "/std:c++20", "h1.cpp", "h2.cpp"],
                      hdr_cfg, driver_opts=["--jobs", "2", "--work-dir", str(cache_dir)],
                      env_extra=cache_on)
        out_hit = work / "objs_hit"
        out_hit.mkdir()
        r_hit = h.compile(work, base / "obj_cache_hdr2.jsonl",
                          ["/nologo", "/c", "/Fo" + str(out_hit) + "/", "/std:c++20", "h1.cpp", "h2.cpp"],
                          hdr_cfg, driver_opts=["--jobs", "2", "--work-dir", str(cache_dir)],
                          env_extra=cache_on)
        calls_hit = h.calls()
        recs_hit = h.read_state(base / "obj_cache_hdr2.jsonl")
        header.write_text("int from_header = 123456789;\n", encoding="utf-8")
        st = header.stat()
        os.utime(header, (st.st_atime + 5, st.st_mtime + 5))
        out_bad = work / "objs_bad"
        out_bad.mkdir()
        r_bad = h.compile(work, base / "obj_cache_hdr3.jsonl",
                          ["/nologo", "/c", "/Fo" + str(out_bad) + "/", "/std:c++20", "h1.cpp", "h2.cpp"],
                          hdr_cfg, driver_opts=["--jobs", "2", "--work-dir", str(cache_dir)],
                          env_extra=cache_on)
        recs_bad = h.read_state(base / "obj_cache_hdr3.jsonl")
        check("object cache header dependency change invalidates entries",
              r.returncode == 0 and r_hit.returncode == 0 and len(calls_hit) == 0
              and all(rec.get("cache_hit") is True for rec in recs_hit)
              and r_bad.returncode == 0 and len(recs_bad) == 2
              and all(rec.get("cache_hit") is False and rec["route"] == "gpu_cpp" for rec in recs_bad),
              (r.returncode, r_hit.returncode, r_bad.returncode, calls_hit, recs_hit, recs_bad))

        # 44. LRU disk budget eviction keeps recently used entries and respects the limit.
        work = make_work(base, "obj_cache_lru")
        cache_dir = work / "cache"
        (work / "l1.cpp").write_text("int lru_a() { return 1; }\n", encoding="utf-8")
        (work / "l2.cpp").write_text("int lru_b() { return 2; }\n", encoding="utf-8")
        (work / "l3.cpp").write_text("int lru_c() { return 3; }\n", encoding="utf-8")
        out = work / "objs_ab"
        out.mkdir()
        r = h.compile(work, base / "obj_cache_lru1.jsonl",
                      ["/nologo", "/c", "/Fo" + str(out) + "/", "/std:c++20", "l1.cpp", "l2.cpp"],
                      {}, driver_opts=["--jobs", "2", "--work-dir", str(cache_dir)],
                      env_extra=cache_on)
        entries = obj_cache_entries(cache_dir)
        size_a = dir_size(entries["l1.cpp"])
        size_b = dir_size(entries["l2.cpp"])
        # Hit l1 alone (single-source path) so l1 becomes the most recent entry.
        out_a = work / "objs_a"
        out_a.mkdir()
        r_touch = h.compile(work, base / "obj_cache_lru_touch.jsonl",
                            ["/nologo", "/c", "/Fo" + str(out_a) + "/", "/std:c++20", "l1.cpp"],
                            {}, driver_opts=["--work-dir", str(cache_dir)], env_extra=cache_on)
        recs_touch = h.read_state(base / "obj_cache_lru_touch.jsonl")
        calls_touch = h.calls()
        limit = int(max(size_a, size_b) * 2.4)
        cache_env_limit = {"GPU2EXE_OBJ_CACHE": "1",
                           "GPU2EXE_OBJ_CACHE_LIMIT_BYTES": str(limit)}
        out_c = work / "objs_c"
        out_c.mkdir()
        r_c = h.compile(work, base / "obj_cache_lru2.jsonl",
                        ["/nologo", "/c", "/Fo" + str(out_c) + "/", "/std:c++20", "l3.cpp"],
                        {}, driver_opts=["--work-dir", str(cache_dir)], env_extra=cache_env_limit)
        entries_after = obj_cache_entries(cache_dir)
        total_after = sum(dir_size(d) for d in entries_after.values())
        check("object cache LRU eviction respects budget and keeps touched entry",
              r.returncode == 0 and r_touch.returncode == 0 and r_c.returncode == 0
              and len(calls_touch) == 0
              and len(recs_touch) == 1 and recs_touch[0]["route"] == "cached_obj"
              and "l3.cpp" in entries_after and "l1.cpp" in entries_after
              and "l2.cpp" not in entries_after
              and total_after <= limit,
              (r.returncode, r_touch.returncode, r_c.returncode, calls_touch, recs_touch,
               list(entries_after), total_after, limit))

        # 45. CPU_O2 TUs also use the warm object cache.
        work = make_work(base, "obj_cache_o2")
        cache_dir = work / "cache"
        (work / "bler_conditioner.cpp").write_text("int o2_fn() { return 5; }\n", encoding="utf-8")
        out = work / "o2.obj"
        r = h.compile(work, base / "obj_cache_o2_1.jsonl",
                      ["/nologo", "/c", "/Fo" + str(out), "/std:c++20", "bler_conditioner.cpp"],
                      {}, driver_opts=["--work-dir", str(cache_dir)], env_extra=cache_on)
        recs_o2_1 = h.read_state(base / "obj_cache_o2_1.jsonl")
        out2 = work / "o2b.obj"
        r2 = h.compile(work, base / "obj_cache_o2_2.jsonl",
                       ["/nologo", "/c", "/Fo" + str(out2), "/std:c++20", "bler_conditioner.cpp"],
                       {}, driver_opts=["--work-dir", str(cache_dir)], env_extra=cache_on)
        recs_o2_2 = h.read_state(base / "obj_cache_o2_2.jsonl")
        calls_o2 = h.calls()
        check("object cache covers CPU_O2 TUs and skips cl on hit",
              r.returncode == 0 and r2.returncode == 0 and out.is_file() and out2.is_file()
              and len(recs_o2_1) == 1 and recs_o2_1[0]["route"] == "cpu_o2"
              and recs_o2_1[0].get("cache_hit") is False
              and len(recs_o2_2) == 1 and recs_o2_2[0]["route"] == "cached_obj"
              and recs_o2_2[0].get("cache_hit") is True
              and len(calls_o2) == 0,
              (r.returncode, r2.returncode, calls_o2, recs_o2_1, recs_o2_2))

        # 46. --no-obj-cache disables reuse even when env enables it.
        work = make_work(base, "obj_cache_disabled")
        cache_dir = work / "cache"
        (work / "n1.cpp").write_text("int no_cache() { return 1; }\n", encoding="utf-8")
        (work / "n2.cpp").write_text("int no_cache2() { return 2; }\n", encoding="utf-8")
        out = work / "objs"
        out.mkdir()
        r = h.compile(work, base / "obj_cache_off1.jsonl",
                      ["/nologo", "/c", "/Fo" + str(out) + "/", "/std:c++20", "n1.cpp", "n2.cpp"],
                      {}, driver_opts=["--jobs", "2", "--work-dir", str(cache_dir), "--no-obj-cache"],
                      env_extra=cache_on)
        out2 = work / "objs2"
        out2.mkdir()
        r2 = h.compile(work, base / "obj_cache_off2.jsonl",
                       ["/nologo", "/c", "/Fo" + str(out2) + "/", "/std:c++20", "n1.cpp", "n2.cpp"],
                       {}, driver_opts=["--jobs", "2", "--work-dir", str(cache_dir), "--no-obj-cache"],
                       env_extra=cache_on)
        recs_off = h.read_state(base / "obj_cache_off2.jsonl")
        check("--no-obj-cache disables object cache reuse",
              r.returncode == 0 and r2.returncode == 0 and not (cache_dir / "gpu2exe_obj_cache").exists()
              and len(recs_off) == 2
              and all(rec.get("cache_hit") is False and rec["route"] == "gpu_cpp" for rec in recs_off)
              and len(h.calls("front")) == 2,
              (r.returncode, r2.returncode, h.calls(), recs_off))

        # 47. Persistent negative route cache for deterministic unsupported-SIMD failures.
        def route_cache_files(work_dir):
            root = work_dir / "gpu2exe_route_cache"
            if not root.is_dir():
                return []
            return sorted(p for p in root.iterdir() if p.is_file() and p.suffix == ".json")

        def gpu_arg_names(call):
            return [pathlib.Path(a).name.lower() for a in call["argv"]
                    if pathlib.Path(a).suffix.lower() in (".c", ".cpp", ".cc", ".cxx")]

        # 47a. Cold multi-source batch peels SIMD failures once; warm rerun skips them.
        work = make_work(base, "route_cache_batch")
        for name in ("bad_simd1.c", "good_a.c", "bad_simd2.c", "good_b.c"):
            (work / name).write_text("int %s_fn(void) { return 1; }\n" % name[:-2], encoding="utf-8")
        work_dir = work / "work"
        work_dir.mkdir()
        out1 = work / "objs1"
        out1.mkdir()
        cfg_simd = {"gpu2exe": {"simd_names": ["bad_simd1.c", "bad_simd2.c"]}}
        batch_args = ["/nologo", "/c", "/Fo" + str(out1) + "/",
                      "bad_simd1.c", "good_a.c", "bad_simd2.c", "good_b.c"]
        state1 = base / "route_cache_batch1.jsonl"
        r = h.compile(work, state1, batch_args, cfg_simd,
                      driver_opts=["--jobs", "2", "--work-dir", str(work_dir)])
        gpu = h.calls("gpu2exe")
        cl = h.calls("cl")
        recs = {rec["tu"]: rec for rec in h.read_state(state1)}
        cold_bad_gpu = [c for c in gpu
                        if any(n in ("bad_simd1.c", "bad_simd2.c") for n in gpu_arg_names(c))]
        check("negative route cache cold batch compiles all TUs with MSVC fallback",
              r.returncode == 0 and all((out1 / (n + ".obj")).is_file()
                                        for n in ("bad_simd1", "good_a", "bad_simd2", "good_b"))
              and len(cl) == 2 and len(cold_bad_gpu) >= 2
              and recs.get("bad_simd1.c", {}).get("route") == "msvc_fallback"
              and recs.get("bad_simd2.c", {}).get("route") == "msvc_fallback"
              and recs.get("bad_simd1.c", {}).get("reason") == "gpu2exe_unsupported_simd"
              and recs.get("bad_simd2.c", {}).get("reason") == "gpu2exe_unsupported_simd"
              and recs.get("good_a.c", {}).get("route") == "gpu_c"
              and recs.get("good_b.c", {}).get("route") == "gpu_c"
              and not recs.get("bad_simd1.c", {}).get("route_cache_hit")
              and len(route_cache_files(work_dir)) == 2,
              (r.returncode, r.stderr, gpu, cl, recs, route_cache_files(work_dir)))
        out2 = work / "objs2"
        out2.mkdir()
        state2 = base / "route_cache_batch2.jsonl"
        r = h.compile(work, state2, ["/nologo", "/c", "/Fo" + str(out2) + "/",
                                     "bad_simd1.c", "good_a.c", "bad_simd2.c", "good_b.c"],
                      cfg_simd, driver_opts=["--jobs", "2", "--work-dir", str(work_dir)])
        gpu = h.calls("gpu2exe")
        cl = h.calls("cl")
        recs = {rec["tu"]: rec for rec in h.read_state(state2)}
        warm_bad_gpu = [c for c in gpu
                        if any(n in ("bad_simd1.c", "bad_simd2.c") for n in gpu_arg_names(c))]
        check("negative route cache warm batch skips GPU attempts for cached SIMD TUs",
              r.returncode == 0 and len(warm_bad_gpu) == 0 and len(gpu) >= 1
              and len(cl) == 2
              and all((out2 / (n + ".obj")).is_file()
                      for n in ("bad_simd1", "good_a", "bad_simd2", "good_b"))
              and recs.get("bad_simd1.c", {}).get("route") == "msvc_fallback"
              and recs.get("bad_simd2.c", {}).get("route") == "msvc_fallback"
              and recs.get("bad_simd1.c", {}).get("route_cache_hit") is True
              and recs.get("bad_simd2.c", {}).get("route_cache_hit") is True
              and recs.get("bad_simd1.c", {}).get("reason") == "gpu2exe_unsupported_simd"
              and recs.get("good_a.c", {}).get("route") == "gpu_c"
              and recs.get("good_b.c", {}).get("route") == "gpu_c",
              (r.returncode, r.stderr, gpu, cl, recs))
        summ = h.summary(state2)
        check("negative route cache summary keeps fallback reasons",
              summ.returncode == 0 and "fallback reasons: gpu2exe_unsupported_simd=2" in summ.stdout,
              summ.stdout)

        # 47b. Source content change invalidates only that cached TU.
        (work / "bad_simd1.c").write_text("int bad_simd1_changed(void) { return 7; }\n",
                                          encoding="utf-8")
        out3 = work / "objs3"
        out3.mkdir()
        state3 = base / "route_cache_batch3.jsonl"
        r = h.compile(work, state3, ["/nologo", "/c", "/Fo" + str(out3) + "/",
                                     "bad_simd1.c", "good_a.c", "bad_simd2.c", "good_b.c"],
                      cfg_simd, driver_opts=["--jobs", "2", "--work-dir", str(work_dir)])
        gpu = h.calls("gpu2exe")
        recs = {rec["tu"]: rec for rec in h.read_state(state3)}
        check("negative route cache source change invalidates only that TU",
              r.returncode == 0
              and any("bad_simd1.c" in gpu_arg_names(c) for c in gpu)
              and not any("bad_simd2.c" in gpu_arg_names(c) for c in gpu)
              and recs.get("bad_simd1.c", {}).get("route") == "msvc_fallback"
              and not recs.get("bad_simd1.c", {}).get("route_cache_hit")
              and recs.get("bad_simd2.c", {}).get("route_cache_hit") is True
              and len(route_cache_files(work_dir)) >= 3,
              (r.returncode, r.stderr, gpu, recs, route_cache_files(work_dir)))

        # 47c. Single-source path caches SIMD fallback and invalidates on flag change.
        work = make_work(base, "route_cache_single")
        work_dir = work / "work"
        work_dir.mkdir()
        (work / "sim.c").write_text("int simd_fn(void) { return 1; }\n", encoding="utf-8")
        cfg_sim = {"gpu2exe": {"simd_names": ["sim.c"]}}
        out1 = work / "sim1.obj"
        state1 = base / "route_cache_single1.jsonl"
        r = h.compile(work, state1, ["/nologo", "/c", "/Fo" + str(out1), "sim.c"],
                      cfg_sim, driver_opts=["--work-dir", str(work_dir)])
        gpu1 = h.calls("gpu2exe")
        cl1 = h.calls("cl")
        rec1 = h.read_state(state1)[0]
        out2 = work / "sim2.obj"
        state2 = base / "route_cache_single2.jsonl"
        r2 = h.compile(work, state2, ["/nologo", "/c", "/Fo" + str(out2), "sim.c"],
                       cfg_sim, driver_opts=["--work-dir", str(work_dir)])
        gpu2 = h.calls("gpu2exe")
        cl2 = h.calls("cl")
        rec2 = h.read_state(state2)[0]
        out3 = work / "sim3.obj"
        state3 = base / "route_cache_single3.jsonl"
        r3 = h.compile(work, state3, ["/nologo", "/c", "/Fo" + str(out3), "/DSIMD=2", "sim.c"],
                       cfg_sim, driver_opts=["--work-dir", str(work_dir)])
        gpu3 = h.calls("gpu2exe")
        rec3 = h.read_state(state3)[0]
        check("negative route cache works on single-source path and flag change invalidates",
              r.returncode == 0 and r2.returncode == 0 and r3.returncode == 0
              and out1.is_file() and out2.is_file() and out3.is_file()
              and len(gpu1) == 1 and len(cl1) == 1
              and len(gpu2) == 0 and len(cl2) == 1
              and len(gpu3) == 1
              and rec1.get("route") == "msvc_fallback"
              and rec1.get("reason") == "gpu2exe_unsupported_simd"
              and not rec1.get("route_cache_hit")
              and rec2.get("route_cache_hit") is True
              and rec2.get("reason") == "gpu2exe_unsupported_simd"
              and not rec3.get("route_cache_hit")
              and rec3.get("reason") == "gpu2exe_unsupported_simd",
              (r.returncode, r2.returncode, r3.returncode, gpu1, gpu2, gpu3, cl1, cl2,
               rec1, rec2, rec3))

        # 47d. Header-only GPU error (no source path) still learns after isolation.
        work = make_work(base, "route_cache_header_only")
        for name in ("bad_h1.c", "good_h.c", "bad_h2.c"):
            (work / name).write_text("int %s_fn(void) { return 2; }\n" % name[:-2], encoding="utf-8")
        work_dir = work / "work"
        work_dir.mkdir()
        cfg_hdr = {"gpu2exe": {"simd_names": ["bad_h1.c", "bad_h2.c"], "simd_header_only": True}}
        out1 = work / "objs1"
        out1.mkdir()
        state1 = base / "route_cache_hdr1.jsonl"
        r = h.compile(work, state1, ["/nologo", "/c", "/Fo" + str(out1) + "/",
                                     "bad_h1.c", "good_h.c", "bad_h2.c"],
                      cfg_hdr, driver_opts=["--jobs", "2", "--work-dir", str(work_dir)])
        recs1 = {rec["tu"]: rec for rec in h.read_state(state1)}
        out2 = work / "objs2"
        out2.mkdir()
        state2 = base / "route_cache_hdr2.jsonl"
        r2 = h.compile(work, state2, ["/nologo", "/c", "/Fo" + str(out2) + "/",
                                      "bad_h1.c", "good_h.c", "bad_h2.c"],
                       cfg_hdr, driver_opts=["--jobs", "2", "--work-dir", str(work_dir)])
        gpu2 = h.calls("gpu2exe")
        recs2 = {rec["tu"]: rec for rec in h.read_state(state2)}
        check("negative route cache learns header-only SIMD errors and skips them on rerun",
              r.returncode == 0 and r2.returncode == 0
              and all((out1 / (n + ".obj")).is_file() for n in ("bad_h1", "good_h", "bad_h2"))
              and all((out2 / (n + ".obj")).is_file() for n in ("bad_h1", "good_h", "bad_h2"))
              and len(route_cache_files(work_dir)) == 2
              and recs1.get("good_h.c", {}).get("route") == "gpu_c"
              and recs1.get("bad_h1.c", {}).get("route") == "msvc_fallback"
              and not any(n in ("bad_h1.c", "bad_h2.c")
                          for c in gpu2 for n in gpu_arg_names(c))
              and recs2.get("bad_h1.c", {}).get("route_cache_hit") is True
              and recs2.get("bad_h2.c", {}).get("route_cache_hit") is True
              and recs2.get("good_h.c", {}).get("route") == "gpu_c",
              (r.returncode, r2.returncode, r.stderr, r2.stderr, gpu2, recs1, recs2,
               route_cache_files(work_dir)))

        # 47e. Fallback failure is not cached; strict and env-disable bypass cache hits.
        work = make_work(base, "route_cache_guards")
        work_dir = work / "work"
        work_dir.mkdir()
        (work / "guard.c").write_text("int guard_fn(void) { return 3; }\n", encoding="utf-8")
        cfg_bad = {"gpu2exe": {"simd_names": ["guard.c"]},
                   "cl": {"mode": "fail_parse"}}
        state1 = base / "route_cache_guard1.jsonl"
        r = h.compile(work, state1, ["/nologo", "/c", "/Fo" + str(work / "g1.obj"), "guard.c"],
                      cfg_bad, driver_opts=["--work-dir", str(work_dir)])
        cache_after_fail = route_cache_files(work_dir)
        cfg_ok = {"gpu2exe": {"simd_names": ["guard.c"]}}
        state2 = base / "route_cache_guard2.jsonl"
        r2 = h.compile(work, state2, ["/nologo", "/c", "/Fo" + str(work / "g2.obj"), "guard.c"],
                       cfg_ok, driver_opts=["--work-dir", str(work_dir)])
        gpu2 = h.calls("gpu2exe")
        rec2 = h.read_state(state2)[0]
        state3 = base / "route_cache_guard3.jsonl"
        r3 = h.compile(work, state3, ["/nologo", "/c", "/Fo" + str(work / "g3.obj"), "guard.c"],
                       cfg_ok, driver_opts=["--strict", "--work-dir", str(work_dir)])
        gpu3 = h.calls("gpu2exe")
        cl3 = h.calls("cl")
        rec3 = h.read_state(state3)[0]
        state4 = base / "route_cache_guard4.jsonl"
        r4 = h.compile(work, state4, ["/nologo", "/c", "/Fo" + str(work / "g4.obj"), "guard.c"],
                       cfg_ok, driver_opts=["--work-dir", str(work_dir)],
                       env_extra={"GPU2EXE_ROUTE_CACHE": "0"})
        gpu4 = h.calls("gpu2exe")
        cl4 = h.calls("cl")
        rec4 = h.read_state(state4)[0]
        check("negative route cache only records successful fallbacks and respects strict/env-disable",
              r.returncode != 0 and len(cache_after_fail) == 0
              and r2.returncode == 0 and len(cache_after_fail) == 0 and len(route_cache_files(work_dir)) == 1
              and any("guard.c" in gpu_arg_names(c) for c in gpu2)
              and rec2.get("route") == "msvc_fallback"
              and rec2.get("reason") == "gpu2exe_unsupported_simd"
              and not rec2.get("route_cache_hit")
              and r3.returncode != 0 and len(gpu3) == 1 and len(cl3) == 0
              and rec3.get("route") == "failed"
              and rec3.get("reason") == "gpu2exe_unsupported_simd"
              and r4.returncode == 0 and len(gpu4) == 1 and len(cl4) == 1
              and any("guard.c" in gpu_arg_names(c) for c in gpu4)
              and rec4.get("route") == "msvc_fallback"
              and not rec4.get("route_cache_hit"),
              (r.returncode, cache_after_fail, r2.returncode, r3.returncode, r4.returncode,
               gpu2, gpu3, cl3, gpu4, cl4, rec2, rec3, rec4, route_cache_files(work_dir)))

        # 47f. C++ direct path skips preprocessing/frontend/gpu2exe on cached SIMD hit.
        work = make_work(base, "route_cache_cpp")
        work_dir = work / "work"
        work_dir.mkdir()
        (work / "thing.cpp").write_text("int thing_fn() { return 4; }\n", encoding="utf-8")
        cfg_cpp = {"gpu2exe": {"simd_names": ["tu.c"]}}
        state1 = base / "route_cache_cpp1.jsonl"
        out1 = work / "thing1.obj"
        r = h.compile(work, state1, ["/nologo", "/c", "/Fo" + str(out1), "/std:c++20", "thing.cpp"],
                      cfg_cpp, driver_opts=["--work-dir", str(work_dir)])
        cl1 = h.calls("cl")
        front1 = h.calls("front")
        gpu1 = h.calls("gpu2exe")
        rec1 = h.read_state(state1)[0]
        out2 = work / "thing2.obj"
        state2 = base / "route_cache_cpp2.jsonl"
        r2 = h.compile(work, state2, ["/nologo", "/c", "/Fo" + str(out2), "/std:c++20", "thing.cpp"],
                       cfg_cpp, driver_opts=["--work-dir", str(work_dir)])
        cl2 = h.calls("cl")
        front2 = h.calls("front")
        gpu2 = h.calls("gpu2exe")
        rec2 = h.read_state(state2)[0]
        check("negative route cache C++ hit skips preprocess, frontend and gpu2exe",
              r.returncode == 0 and r2.returncode == 0 and out1.is_file() and out2.is_file()
              and len(cl1) == 2 and len(front1) == 1 and len(gpu1) == 1
              and rec1.get("route") == "msvc_fallback"
              and rec1.get("reason") == "gpu2exe_unsupported_simd"
              and len(cl2) == 1 and len(front2) == 0 and len(gpu2) == 0
              and rec2.get("route") == "msvc_fallback"
              and rec2.get("reason") == "gpu2exe_unsupported_simd"
              and rec2.get("route_cache_hit") is True,
              (r.returncode, r2.returncode, r.stderr, r2.stderr, cl1, front1, gpu1,
               cl2, front2, gpu2, rec1, rec2))

        # 47g. GPU limit/VRAM/OOM classification, gpu_fail_log persistence and limit cache.
        limit_messages = [
            "gpu2exe: error: D:/work/tu.c: in function 'f92': the code is nested too deeply",
            "gpu2exe: error: tu.c: in function 'f1': too many variables, typedefs, or "
            "`case`, `break` or `continue` statements",
            "gpu2exe: error: too many declarations in one batch; compile fewer files at once",
            "gpu2exe: error: tu.c: too many symbols in one source file",
            "gpu2exe: error: tu.c: in function 'f1': function too large",
            "gpu2exe: error: tu.c: in function 'f1': out of memory for generated code; "
            "compile fewer files at once",
            "gpu2exe: error: not enough room for the intermediate code; "
            "compile fewer files at once",
            "gpu2exe: error: not enough room for the machine code; "
            "compile fewer files at once",
        ]
        limit_results = [
            cd.classify_gpu_failure({"timed_out": False, "rc": 1, "log": msg}, "")
            for msg in limit_messages
        ]
        check("GPU classifier maps limit diagnostics to gpu2exe_limit",
              all(reason == "gpu2exe_limit" and log == msg
                  for (reason, log), msg in zip(limit_results, limit_messages)),
              limit_results)
        vram_msg = (
            "gpu2exe: error: GPU VRAM budget exceeded while growing Preprocessed source "
            "(need 1.0 MiB, tracked 1.0 MiB, budget 1 MiB); compile fewer files per wave "
            "(lower --batch-size)"
        )
        check("GPU classifier separates VRAM budget, OOM, SIMD and timeout",
              cd.classify_gpu_failure({"timed_out": False, "rc": 1, "log": vram_msg}, "")[0]
              == "gpu2exe_vram_budget"
              and cd.classify_gpu_failure(
                  {"timed_out": False, "rc": 1, "log": "gpu2exe: error: ir-bundle: out of memory"},
                  "")[0] == "gpu2exe_oom"
              and cd.classify_gpu_failure(
                  {"timed_out": False, "rc": 1,
                   "log": "error: does not support SSE/AVX intrinsics"}, "")[0]
              == "gpu2exe_unsupported_simd"
              and cd.classify_gpu_failure({"timed_out": True, "rc": 1, "log": ""}, "")[0]
              == "gpu2exe_timeout")

        work = make_work(base, "gpu_limit_single")
        work_dir = work / "work"
        work_dir.mkdir()
        (work / "nested.c").write_text("int nested_fn(void) { return 1; }\n", encoding="utf-8")
        nested_template = "gpu2exe: error: {tu}: in function 'f92': the code is nested too deeply"
        cfg_limit = {"gpu2exe": {"fail_text_by_name": {"nested.c": nested_template}}}
        expected_nested_log = nested_template.replace(
            "{tu}", str(work / "nested.c").replace("\\", "/")) + "\n"
        state1 = base / "gpu_limit_single1.jsonl"
        r = h.compile(work, state1,
                      ["/nologo", "/c", "/Fo" + str(work / "nested1.obj"), "nested.c"],
                      cfg_limit, driver_opts=["--work-dir", str(work_dir)])
        recs1 = h.read_state(state1)
        rec1 = recs1[0] if len(recs1) == 1 else {}
        cache_files = route_cache_files(work_dir)
        cache_entry = (json.loads(cache_files[0].read_text(encoding="utf-8"))
                       if len(cache_files) == 1 else {})
        check("gpu2exe_limit fallback persists gpu_fail_log and records negative cache",
              r.returncode == 0 and (work / "nested1.obj").is_file()
              and len(h.calls("gpu2exe")) == 1 and len(h.calls("cl")) == 1
              and rec1.get("route") == "msvc_fallback"
              and rec1.get("reason") == "gpu2exe_limit"
              and rec1.get("gpu_fail_log") == expected_nested_log
              and "route_cache_hit" not in rec1
              and cache_entry.get("reason") == "gpu2exe_limit",
              (r.returncode, r.stderr, rec1, cache_files))
        state2 = base / "gpu_limit_single2.jsonl"
        r2 = h.compile(work, state2,
                       ["/nologo", "/c", "/Fo" + str(work / "nested2.obj"), "nested.c"],
                       cfg_limit, driver_opts=["--work-dir", str(work_dir)])
        recs2 = h.read_state(state2)
        rec2 = recs2[0] if len(recs2) == 1 else {}
        check("gpu2exe_limit negative cache warm hit skips GPU and still runs cl fallback",
              r2.returncode == 0 and (work / "nested2.obj").is_file()
              and len(h.calls("gpu2exe")) == 0 and len(h.calls("cl")) == 1
              and rec2.get("route") == "msvc_fallback"
              and rec2.get("reason") == "gpu2exe_limit"
              and rec2.get("route_cache_hit") is True
              and "gpu_fail_log" not in rec2,
              (r2.returncode, r2.stderr, rec2, h.calls()))
        (work / "nested.c").write_text("int nested_changed(void) { return 2; }\n",
                                      encoding="utf-8")
        state3 = base / "gpu_limit_single3.jsonl"
        r3 = h.compile(work, state3,
                       ["/nologo", "/c", "/Fo" + str(work / "nested3.obj"), "nested.c"],
                       cfg_limit, driver_opts=["--work-dir", str(work_dir)])
        recs3 = h.read_state(state3)
        rec3 = recs3[0] if len(recs3) == 1 else {}
        check("gpu2exe_limit cache invalidates on source change",
              r3.returncode == 0 and len(h.calls("gpu2exe")) == 1
              and len(h.calls("cl")) == 1
              and rec3.get("reason") == "gpu2exe_limit"
              and rec3.get("gpu_fail_log") == expected_nested_log
              and "route_cache_hit" not in rec3
              and len(route_cache_files(work_dir)) == 2,
              (r3.returncode, r3.stderr, rec3, route_cache_files(work_dir)))

        work = make_work(base, "gpu_fail_log_parallel")
        work_dir = work / "work"
        work_dir.mkdir()
        outdir = work / "objs"
        outdir.mkdir()
        for name in ("vram.c", "oom.c"):
            (work / name).write_text("int %s_fn(void) { return 3; }\n" % name[:-2],
                                     encoding="utf-8")
        vram_template = (
            "gpu2exe: error: {tu}: GPU VRAM budget exceeded while growing Preprocessed source "
            "(need 1.0 MiB, tracked 1.0 MiB, budget 1 MiB); compile fewer files per wave "
            "(lower --batch-size)"
        )
        oom_template = "gpu2exe: error: {tu}: out of memory"
        cfg_variants = {"gpu2exe": {"fail_text_by_name": {
            "vram.c": vram_template,
            "oom.c": oom_template,
        }}}
        state1 = base / "gpu_fail_log_parallel1.jsonl"
        r = h.compile(work, state1,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "vram.c", "oom.c"],
                      cfg_variants, driver_opts=["--jobs", "2", "--work-dir", str(work_dir)])
        recs1 = {rec["tu"]: rec for rec in h.read_state(state1)}
        expected_vram = vram_template.replace(
            "{tu}", str(work / "vram.c").replace("\\", "/")) + "\n"
        expected_oom = oom_template.replace(
            "{tu}", str(work / "oom.c").replace("\\", "/")) + "\n"
        check("parallel gpu2exe_vram_budget and gpu2exe_oom fallbacks persist logs uncached",
              r.returncode == 0
              and (outdir / "vram.obj").is_file() and (outdir / "oom.obj").is_file()
              and len(h.calls("cl")) == 2 and len(h.calls("gpu2exe")) >= 2
              and recs1.get("vram.c", {}).get("route") == "msvc_fallback"
              and recs1.get("vram.c", {}).get("reason") == "gpu2exe_vram_budget"
              and recs1.get("vram.c", {}).get("gpu_fail_log") == expected_vram
              and recs1.get("oom.c", {}).get("route") == "msvc_fallback"
              and recs1.get("oom.c", {}).get("reason") == "gpu2exe_oom"
              and recs1.get("oom.c", {}).get("gpu_fail_log") == expected_oom
              and route_cache_files(work_dir) == [],
              (r.returncode, r.stderr, recs1, route_cache_files(work_dir)))

        work = make_work(base, "gpu_limit_batch")
        work_dir = work / "work"
        work_dir.mkdir()
        outdir = work / "objs"
        outdir.mkdir()
        (work / "nested.c").write_text("int nested_batch(void) { return 4; }\n",
                                      encoding="utf-8")
        (work / "good.c").write_text("int good_batch(void) { return 5; }\n",
                                     encoding="utf-8")
        cfg_limit = {"gpu2exe": {"fail_text_by_name": {"nested.c": nested_template}}}
        expected_nested = nested_template.replace(
            "{tu}", str(work / "nested.c").replace("\\", "/")) + "\n"
        state1 = base / "gpu_limit_batch1.jsonl"
        r = h.compile(work, state1,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "nested.c", "good.c"],
                      cfg_limit, driver_opts=["--jobs", "2", "--work-dir", str(work_dir)])
        recs1 = {rec["tu"]: rec for rec in h.read_state(state1)}
        check("parallel gpu2exe_limit fallback persists log and records negative cache",
              r.returncode == 0
              and (outdir / "nested.obj").is_file() and (outdir / "good.obj").is_file()
              and len(h.calls("cl")) == 1
              and recs1.get("nested.c", {}).get("route") == "msvc_fallback"
              and recs1.get("nested.c", {}).get("reason") == "gpu2exe_limit"
              and recs1.get("nested.c", {}).get("gpu_fail_log") == expected_nested
              and recs1.get("nested.c", {}).get("route_cache_hit") is None
              and recs1.get("good.c", {}).get("route") == "gpu_c"
              and len(route_cache_files(work_dir)) == 1,
              (r.returncode, r.stderr, recs1, route_cache_files(work_dir)))
        outdir2 = work / "objs2"
        outdir2.mkdir()
        state2 = base / "gpu_limit_batch2.jsonl"
        r2 = h.compile(work, state2,
                       ["/nologo", "/c", "/Fo" + str(outdir2) + "/", "nested.c", "good.c"],
                       cfg_limit, driver_opts=["--jobs", "2", "--work-dir", str(work_dir)])
        recs2 = {rec["tu"]: rec for rec in h.read_state(state2)}
        gpu_calls = h.calls("gpu2exe")
        check("parallel gpu2exe_limit negative cache skips failed TU on warm build",
              r2.returncode == 0
              and (outdir2 / "nested.obj").is_file() and (outdir2 / "good.obj").is_file()
              and len(h.calls("cl")) == 1
              and all("nested.c" not in gpu_arg_names(call) for call in gpu_calls)
              and any("good.c" in gpu_arg_names(call) for call in gpu_calls)
              and recs2.get("nested.c", {}).get("route") == "msvc_fallback"
              and recs2.get("nested.c", {}).get("reason") == "gpu2exe_limit"
              and recs2.get("nested.c", {}).get("route_cache_hit") is True
              and "gpu_fail_log" not in recs2.get("nested.c", {})
              and recs2.get("good.c", {}).get("route") == "gpu_c",
              (r2.returncode, r2.stderr, recs2, gpu_calls))

        # 48. Memory admission, GPU reservation, OOM backoff and emit cap.
        def profile_events(text):
            out = []
            marker = "gpu2exe-driver-profile: "
            for line in text.splitlines():
                pos = line.find(marker)
                if pos < 0:
                    continue
                parts = line[pos + len(marker):].strip().split()
                if parts and parts[0].startswith("t="):
                    parts = parts[1:]
                if not parts:
                    continue
                event = parts[0]
                kv = {}
                for token in parts[1:]:
                    if "=" in token:
                        key, value = token.split("=", 1)
                        kv[key] = value
                out.append((event, kv))
            return out

        # 48a. Budget override caps slots and serializes overlapping tool work.
        work = make_work(base, "mem_budget_slots")
        for name in ("m1.cpp", "m2.cpp"):
            (work / name).write_text("int %s() { return 1; }\n" % name[:-4], encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "mem_budget_slots.jsonl"
        cfg_slots = {"cl": {"delay_ms": 150}}
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20",
                       "m1.cpp", "m2.cpp"], cfg_slots, driver_opts=["--jobs", "2"],
                      env_extra={"GPU2EXE_MEM_BUDGET_MB": "400",
                                 "GPU2EXE_DRIVER_PROFILE": "1"})
        evs = profile_events(r.stderr)
        budget_evs = [kv for ev, kv in evs if ev == "mem_budget"]
        acq = [kv for ev, kv in evs if ev == "mem_slot" and kv.get("event") == "acquire"]
        rel = [kv for ev, kv in evs if ev == "mem_slot" and kv.get("event") == "release"]
        stats = [kv for ev, kv in evs if ev == "mem_stats"]
        check("memory budget override caps and serializes slots",
              r.returncode == 0
              and all((outdir / (n + ".obj")).is_file() for n in ("m1", "m2"))
              and len(budget_evs) == 1
              and budget_evs[0].get("override_mb") == "400"
              and budget_evs[0].get("budget_mb") == "400"
              and budget_evs[0].get("fraction") == "0.70"
              and budget_evs[0].get("cushion_mb") == "512"
              and len(acq) >= 2 and len(rel) >= 2
              and all(float(kv["reserved"]) <= float(kv["limit"]) for kv in acq)
              and any(float(kv.get("wait_s", "0")) > 0.05 for kv in acq)
              and stats and int(stats[0].get("waits", "0")) >= 1
              and int(stats[0].get("peak_reserved_mb", "9999")) <= 400,
              (r.returncode, r.stderr, budget_evs, acq, rel, stats))

        # 48b. gpu2exe batch and --from-ir calls reserve 512 MB.
        work = make_work(base, "mem_gpu_reserve")
        for name in ("c1.c", "c2.c"):
            (work / name).write_text("int %s(void) { return 2; }\n" % name[:-2], encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "mem_gpu_reserve_batch.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "c1.c", "c2.c"], {},
                      driver_opts=["--jobs", "2"],
                      env_extra={"GPU2EXE_MEM_BUDGET_MB": "2048",
                                 "GPU2EXE_DRIVER_PROFILE": "1"})
        evs = profile_events(r.stderr)
        batch_512 = [kv for ev, kv in evs
                     if ev == "mem_slot" and kv.get("event") == "acquire"
                     and kv.get("mb") == "512"]
        work2 = make_work(base, "mem_gpu_reserve_ir")
        for name in ("i1.cpp", "i2.cpp"):
            (work2 / name).write_text("int %s() { return 3; }\n" % name[:-4], encoding="utf-8")
        outdir2 = work2 / "objs"
        outdir2.mkdir()
        state2 = base / "mem_gpu_reserve_ir.jsonl"
        r2 = h.compile(work2, state2,
                       ["/nologo", "/c", "/Fo" + str(outdir2) + "/", "/std:c++20",
                        "i1.cpp", "i2.cpp"], {},
                       driver_opts=["--jobs", "2", "--direct-ir"],
                       env_extra={"GPU2EXE_MEM_BUDGET_MB": "2048",
                                  "GPU2EXE_DRIVER_PROFILE": "1"})
        evs2 = profile_events(r2.stderr)
        ir_512 = [kv for ev, kv in evs2
                  if ev == "mem_slot" and kv.get("event") == "acquire"
                  and kv.get("mb") == "512"]
        check("memory admission reserves 512 MB for batch and from-IR gpu2exe",
              r.returncode == 0 and r2.returncode == 0
              and all((outdir / (n + ".obj")).is_file() for n in ("c1", "c2"))
              and all((outdir2 / (n + ".obj")).is_file() for n in ("i1", "i2"))
              and len(batch_512) >= 1 and len(ir_512) >= 1,
              (r.returncode, r2.returncode, r.stderr, r2.stderr, batch_512, ir_512))

        # 48c. PCH OOM/crash retry pauses on headroom and still compiles.
        work = make_work(base, "mem_pch_retry_oom")
        sources, cfg_retry = make_pch_clusters(work, ["alpha"])
        cfg_retry["front"]["fail_use_pch_oom"] = True
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "mem_pch_retry_oom.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20", *sources],
                      cfg_retry, driver_opts=["--jobs", "2", "--pch", "--direct-ir",
                                              "--work-dir", str(work / "work")],
                      env_extra={"GPU2EXE_MEM_BUDGET_MB": "4096",
                                 "GPU2EXE_DRIVER_PROFILE": "1"})
        recs = h.read_state(state)
        retry_evs = [kv for ev, kv in profile_events(r.stderr)
                     if ev == "mem_backoff" and kv.get("context") == "pch_retry"]
        work2 = make_work(base, "mem_pch_retry_crash")
        sources2, cfg_crash = make_pch_clusters(work2, ["bravo"])
        cfg_crash["front"]["fail_use_pch_crash"] = True
        outdir2 = work2 / "objs"
        outdir2.mkdir()
        state2 = base / "mem_pch_retry_crash.jsonl"
        r2 = h.compile(work2, state2,
                       ["/nologo", "/c", "/Fo" + str(outdir2) + "/", "/std:c++20", *sources2],
                       cfg_crash, driver_opts=["--jobs", "2", "--pch", "--direct-ir",
                                               "--work-dir", str(work2 / "work")],
                       env_extra={"GPU2EXE_MEM_BUDGET_MB": "4096",
                                  "GPU2EXE_DRIVER_PROFILE": "1"})
        recs2 = h.read_state(state2)
        crash_evs = [kv for ev, kv in profile_events(r2.stderr)
                     if ev == "mem_backoff" and kv.get("context") == "pch_retry"]
        check("memory OOM backoff pauses PCH retry for front_oom and front_crash",
              r.returncode == 0 and r2.returncode == 0
              and len(recs) == 2 and len(recs2) == 2
              and all(rec.get("pch_fallback") == "front_oom" for rec in recs)
              and all(rec.get("route") == "gpu_direct_ir" and not rec.get("pch_used")
                      for rec in recs)
              and all(rec.get("pch_fallback") == "front_crash" for rec in recs2)
              and all(rec.get("route") == "gpu_direct_ir" and not rec.get("pch_used")
                      for rec in recs2)
              and len(retry_evs) >= 2 and len(crash_evs) >= 2
              and all((outdir / (pathlib.Path(n).stem + ".obj")).is_file() for n in sources)
              and all((outdir2 / (pathlib.Path(n).stem + ".obj")).is_file() for n in sources2),
              (r.returncode, r2.returncode, r.stderr, r2.stderr, recs, recs2,
               retry_evs, crash_evs))

        # 48d. gpu2exe_oom and front_oom fallbacks pause before cl fallback.
        work = make_work(base, "mem_oom_gpu_fallback")
        (work / "good.c").write_text("int good_fn(void) { return 1; }\n", encoding="utf-8")
        (work / "bad.c").write_text("int bad_fn(void) { return 2; }\n", encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "mem_oom_gpu_fallback.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "good.c", "bad.c"],
                      {"gpu2exe": {"oom_names": ["bad.c"]}}, driver_opts=["--jobs", "2"],
                      env_extra={"GPU2EXE_MEM_BUDGET_MB": "2048",
                                 "GPU2EXE_DRIVER_PROFILE": "1"})
        recs = {rec["tu"]: rec for rec in h.read_state(state)}
        gpu_backoffs = [kv for ev, kv in profile_events(r.stderr)
                        if ev == "mem_backoff" and kv.get("context") == "cl_fallback"]
        work2 = make_work(base, "mem_oom_front_fallback")
        for name in ("f1.cpp", "f2.cpp"):
            (work2 / name).write_text("int %s() { return 4; }\n" % name[:-4], encoding="utf-8")
        outdir2 = work2 / "objs"
        outdir2.mkdir()
        state2 = base / "mem_oom_front_fallback.jsonl"
        r2 = h.compile(work2, state2,
                       ["/nologo", "/c", "/Fo" + str(outdir2) + "/", "/std:c++20",
                        "f1.cpp", "f2.cpp"], {"front": {"mode": "oom"}},
                       driver_opts=["--jobs", "2"],
                       env_extra={"GPU2EXE_MEM_BUDGET_MB": "2048",
                                  "GPU2EXE_DRIVER_PROFILE": "1"})
        recs2 = h.read_state(state2)
        front_backoffs = [kv for ev, kv in profile_events(r2.stderr)
                          if ev == "mem_backoff" and kv.get("context") == "cl_fallback"]
        check("memory OOM backoff pauses cl fallback for gpu2exe_oom and front_oom",
              r.returncode == 0 and r2.returncode == 0
              and all((outdir / n).is_file() for n in ("good.obj", "bad.obj"))
              and all((outdir2 / (n + ".obj")).is_file() for n in ("f1", "f2"))
              and recs.get("good.c", {}).get("route") == "gpu_c"
              and recs.get("bad.c", {}).get("route") == "msvc_fallback"
              and recs.get("bad.c", {}).get("reason") == "gpu2exe_oom"
              and len(gpu_backoffs) == 1
              and len(recs2) == 2
              and all(rec.get("route") == "msvc_fallback"
                      and rec.get("reason") == "front_oom" for rec in recs2)
              and len(front_backoffs) == 2,
              (r.returncode, r2.returncode, r.stderr, r2.stderr, recs, recs2,
               gpu_backoffs, front_backoffs))

        # 48e. PCH emit worker cap is lowered under <6 GB headroom.
        work = make_work(base, "mem_emit_cap_headroom")
        sources, cfg_emit = make_pch_clusters(work, ["alpha", "bravo", "charl"])
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "mem_emit_cap_headroom.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20", *sources],
                      cfg_emit, driver_opts=["--jobs", "4", "--pch", "--direct-ir",
                                             "--work-dir", str(work / "work")],
                      env_extra={"GPU2EXE_MEM_BUDGET_MB": "4096",
                                 "GPU2EXE_DRIVER_PROFILE": "1"})
        emit_ev = [kv for ev, kv in profile_events(r.stderr) if ev == "pch_emit_start"]
        recs = h.read_state(state)
        work2 = make_work(base, "mem_emit_cap_low")
        sources2, cfg_emit2 = make_pch_clusters(work2, ["alpha", "bravo"])
        outdir2 = work2 / "objs"
        outdir2.mkdir()
        state2 = base / "mem_emit_cap_low.jsonl"
        r2 = h.compile(work2, state2,
                       ["/nologo", "/c", "/Fo" + str(outdir2) + "/", "/std:c++20", *sources2],
                       cfg_emit2, driver_opts=["--jobs", "4", "--pch", "--direct-ir",
                                               "--work-dir", str(work2 / "work")],
                       env_extra={"GPU2EXE_MEM_BUDGET_MB": "1536",
                                  "GPU2EXE_DRIVER_PROFILE": "1"})
        emit_ev2 = [kv for ev, kv in profile_events(r2.stderr) if ev == "pch_emit_start"]
        check("memory admission lowers PCH emit workers under low headroom",
              r.returncode == 0 and r2.returncode == 0
              and len(recs) == 6 and all(rec.get("pch_used") for rec in recs)
              and emit_ev and emit_ev[0].get("workers") == "2"
              and len(h.read_state(state2)) == 4
              and emit_ev2 and emit_ev2[0].get("workers") == "1"
              and all((outdir / (pathlib.Path(n).stem + ".obj")).is_file() for n in sources)
              and all((outdir2 / (pathlib.Path(n).stem + ".obj")).is_file() for n in sources2),
              (r.returncode, r2.returncode, r.stderr, r2.stderr, emit_ev, emit_ev2, recs))

        # 48f. Default budget uses 70 percent minus 512 MB cushion.
        work = make_work(base, "mem_dynamic_budget")
        for name in ("b1.c", "b2.c"):
            (work / name).write_text("int %s(void) { return 5; }\n" % name[:-2], encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "mem_dynamic_budget.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "b1.c", "b2.c"], {},
                      driver_opts=["--jobs", "2"],
                      env_extra={"GPU2EXE_DRIVER_PROFILE": "1"})
        budget_evs = [kv for ev, kv in profile_events(r.stderr) if ev == "mem_budget"]
        expected_budget = None
        if budget_evs and budget_evs[0].get("avail_mb", "none") != "none":
            avail_mb = int(budget_evs[0]["avail_mb"])
            expected_budget = max(512, int(avail_mb * 0.70) - 512)
        check("memory default budget matches 70 percent minus 512 MB cushion",
              r.returncode == 0 and all((outdir / (n + ".obj")).is_file()
                                        for n in ("b1", "b2"))
              and len(budget_evs) == 1
              and budget_evs[0].get("override_mb") == "none"
              and budget_evs[0].get("fraction") == "0.70"
              and budget_evs[0].get("cushion_mb") == "512"
              and expected_budget is not None
              and int(budget_evs[0].get("budget_mb", "-1")) == expected_budget,
              (r.returncode, r.stderr, budget_evs, expected_budget))

        # 49. Direct-IR manifest batching: grouping, chunking, fallback, timeout, retry,
        # path edge cases, and status message escaping.
        work = make_work(base, "ir_batch_success")
        ir_names = ["a.cpp", "b.cpp", "c.cpp"]
        for name in ir_names:
            (work / name).write_text("int %s() { return 49; }\n" % name[:-4],
                                     encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "ir_batch_success.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20", *ir_names],
                      {"gpu2exe": {"from_ir_elapsed_ms": 250}},
                      driver_opts=["--jobs", "3", "--direct-ir",
                                   "--from-ir-batch-wait-ms", "2000"])
        gpu = h.calls("gpu2exe")
        recs = h.read_state(state)
        check("direct-IR batch defaults to one --from-ir-list invocation",
              r.returncode == 0 and len(gpu) == 1
              and "-c" in gpu[0]["argv"] and "--from-ir-list" in gpu[0]["argv"]
              and "--from-ir-status" in gpu[0]["argv"] and "--from-ir" not in gpu[0]["argv"]
              and "-o" not in gpu[0]["argv"], (r.returncode, r.stderr, gpu))
        check("direct-IR batch records GPU_PASS with per-item status timing",
              len(recs) == 3 and all(rec["route"] == "gpu_direct_ir"
                                     and rec["status"] == "GPU_PASS"
                                     and rec["reason"] == "pass"
                                     and rec.get("seconds", {}).get("gpu2exe") == 0.25
                                     for rec in recs)
              and all((outdir / (n + ".obj")).is_file() for n in ("a", "b", "c")),
              recs)

        work = make_work(base, "ir_batch_chunks")
        chunk_names = ["c%d.cpp" % i for i in range(5)]
        for name in chunk_names:
            (work / name).write_text("int %s() { return 50; }\n" % name[:-4],
                                     encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "ir_batch_chunks.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20",
                       *chunk_names], {},
                      driver_opts=["--jobs", "5", "--direct-ir",
                                   "--from-ir-batch-max", "2",
                                   "--from-ir-batch-wait-ms", "2000"])
        gpu = h.calls("gpu2exe")
        batch_calls = [c for c in gpu if "--from-ir-list" in c["argv"]]
        single_calls = [c for c in gpu if "--from-ir" in c["argv"]]
        recs = h.read_state(state)
        check("--from-ir-batch-max chunks 5 TUs into 2 manifest batches and 1 legacy call",
              r.returncode == 0 and len(gpu) == 3 and len(batch_calls) == 2
              and len(single_calls) == 1
              and all(rec["route"] == "gpu_direct_ir" and rec["status"] == "GPU_PASS"
                      for rec in recs) and len(recs) == 5
              and all((outdir / (n + ".obj")).is_file()
                      for n in [pathlib.Path(x).stem for x in chunk_names]),
              (r.returncode, r.stderr, gpu, recs))

        work = make_work(base, "ir_batch_one_fail")
        fail_names = ["good_a.cpp", "bad_b.cpp", "good_c.cpp"]
        pre_by_src = {}
        for name in fail_names:
            (work / name).write_text("int %s() { return 51; }\n" % name[:-4],
                                     encoding="utf-8")
            tag = "bad_marker" if name == "bad_b.cpp" else ("marker_" + name[:-4])
            pre_by_src[name] = '#line 1 "%s"%sint %s;\n' % (
                name, chr(10), tag)
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "ir_batch_one_fail.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20",
                       *fail_names],
                      {"cl": {"preprocess_by_source": pre_by_src},
                       "gpu2exe": {"fail_from_ir_contains": ["bad_marker"]}},
                      driver_opts=["--jobs", "3", "--direct-ir",
                                   "--from-ir-batch-wait-ms", "2000"])
        gpu = h.calls("gpu2exe")
        cl = h.calls("cl")
        recs = h.read_state(state)
        by_tu = {rec["tu"]: rec for rec in recs}
        check("direct-IR batch isolates one failed bundle and falls back",
              r.returncode == 0 and len(gpu) == 1
              and "--from-ir-list" in gpu[0]["argv"]
              and len(cl) == 4
              and by_tu.get("good_a.cpp", {}).get("route") == "gpu_direct_ir"
              and by_tu.get("good_c.cpp", {}).get("route") == "gpu_direct_ir"
              and by_tu.get("bad_b.cpp", {}).get("route") == "msvc_fallback"
              and by_tu.get("bad_b.cpp", {}).get("reason") == "gpu2exe_failed"
              and all((outdir / n).is_file() for n in ("good_a.obj", "bad_b.obj",
                                                       "good_c.obj")),
              (r.returncode, r.stderr, gpu, cl, recs))

        work = make_work(base, "ir_batch_gpu_front_fb")
        gf_names = ["gf_a.cpp", "gf_bad.cpp", "gf_c.cpp"]
        pre_by_src = {}
        for name in gf_names:
            (work / name).write_text("int %s() { return 52; }\n" % name[:-4],
                                     encoding="utf-8")
            tag = "bad_marker" if name == "gf_bad.cpp" else ("marker_" + name[:-4])
            pre_by_src[name] = '#line 1 "%s"%sint %s;\n' % (name, chr(10), tag)
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "ir_batch_gpu_front_fb.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20",
                       *gf_names],
                      {"cl": {"preprocess_by_source": pre_by_src},
                       "gpu2exe": {"fail_from_ir_contains": ["bad_marker"]}},
                      driver_opts=["--jobs", "3", "--gpu-front", "--direct-ir",
                                   "--from-ir-batch-wait-ms", "2000"])
        gpu = h.calls("gpu2exe")
        fg = h.calls("front_gpu")
        fc = h.calls("front")
        cl = h.calls("cl")
        recs = h.read_state(state)
        by_tu = {rec["tu"]: rec for rec in recs}
        check("direct-IR batch GPU-front failure uses CPU C front fallback per item",
              r.returncode == 0 and len(fg) == 3 and len(fc) == 1
              and len(cl) == 3 and all("/P" in c["argv"] for c in cl)
              and len([c for c in gpu if "--from-ir-list" in c["argv"]]) == 1
              and any("--outdir" in c["argv"] for c in gpu)
              and by_tu.get("gf_a.cpp", {}).get("route") == "gpu_direct_ir"
              and by_tu.get("gf_c.cpp", {}).get("route") == "gpu_direct_ir"
              and by_tu.get("gf_bad.cpp", {}).get("route") == "gpu_cpp"
              and by_tu.get("gf_bad.cpp", {}).get("front_fallback") == "gpu2exe_failed"
              and all((outdir / n).is_file() for n in ("gf_a.obj", "gf_bad.obj",
                                                       "gf_c.obj")),
              (r.returncode, r.stderr, gpu, fg, fc, cl, recs))

        work = make_work(base, "ir_batch_timeout")
        to_names = ["to_a.cpp", "to_b.cpp", "to_c.cpp"]
        for name in to_names:
            (work / name).write_text("int %s() { return 53; }\n" % name[:-4],
                                     encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "ir_batch_timeout.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20",
                       *to_names],
                      {"gpu2exe": {"timeout_after": 1, "timeout_sleep_ms": 2000}},
                      driver_opts=["--jobs", "3", "--direct-ir",
                                   "--from-ir-batch-wait-ms", "2000",
                                   "--gpu-timeout", "0.4"])
        gpu = h.calls("gpu2exe")
        recs = h.read_state(state)
        passed = [rec for rec in recs if rec.get("route") == "gpu_direct_ir"]
        timed_out = [rec for rec in recs if rec.get("reason") == "gpu2exe_timeout"]
        check("direct-IR batch timeout salvages completed status lines",
              r.returncode == 0 and len(gpu) == 1
              and "--from-ir-list" in gpu[0]["argv"]
              and len(recs) == 3 and len(passed) == 1 and len(timed_out) == 2
              and all(rec.get("route") == "msvc_fallback" for rec in timed_out)
              and all((outdir / n).is_file() for n in
                      ("to_a.obj", "to_b.obj", "to_c.obj")),
              (r.returncode, r.stderr, gpu, recs))

        work = make_work(base, "ir_batch_old_tool")
        old_names = ["old_a.cpp", "old_b.cpp", "old_c.cpp"]
        for name in old_names:
            (work / name).write_text("int %s() { return 54; }\n" % name[:-4],
                                     encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "ir_batch_old_tool.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20",
                       *old_names],
                      {"gpu2exe": {"no_batch": True}},
                      driver_opts=["--jobs", "3", "--direct-ir",
                                   "--from-ir-batch-wait-ms", "2000"])
        gpu = h.calls("gpu2exe")
        recs = h.read_state(state)
        check("direct-IR batch retries legacy --from-ir when tool rejects --from-ir-list",
              r.returncode == 0 and len(gpu) == 4
              and len([c for c in gpu if "--from-ir-list" in c["argv"]]) == 1
              and len([c for c in gpu if "--from-ir" in c["argv"]]) == 3
              and len(recs) == 3
              and all(rec["route"] == "gpu_direct_ir" and rec["status"] == "GPU_PASS"
                      for rec in recs)
              and all((outdir / n).is_file()
                      for n in ("old_a.obj", "old_b.obj", "old_c.obj")),
              (r.returncode, r.stderr, gpu, recs))

        work = base / "space work" / "ir batch paths"
        work.mkdir(parents=True)
        space_names = ["space one.cpp", "space two.cpp"]
        for name in space_names:
            (work / name).write_text("int space_ir() { return 55; }\n", encoding="utf-8")
        outdir = work / "out dir"
        outdir.mkdir()
        state = base / "ir_batch_paths.jsonl"
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20",
                       *space_names], {},
                      driver_opts=["--jobs", "2", "--direct-ir",
                                   "--from-ir-batch-wait-ms", "2000",
                                   "--work-dir", "rel work"])
        gpu = h.calls("gpu2exe")
        recs = h.read_state(state)
        leftovers = (list((work / "rel work").glob("gpu2exe_driver_*"))
                     if (work / "rel work").is_dir() else [])
        check("direct-IR batch handles spaces/relative work-dir and cleans temp files",
              r.returncode == 0 and len(gpu) == 1
              and "--from-ir-list" in gpu[0]["argv"] and len(recs) == 2
              and all(rec["route"] == "gpu_direct_ir" for rec in recs)
              and (outdir / "space one.obj").is_file()
              and (outdir / "space two.obj").is_file()
              and not leftovers
              and not list(work.rglob("from_ir_list.tsv"))
              and not list(work.rglob("from_ir_status.tsv")),
              (r.returncode, r.stderr, gpu, recs, leftovers))

        work = make_work(base, "ir_batch_escape")
        esc_names = ["esc_a.cpp", "esc_b.cpp"]
        for name in esc_names:
            (work / name).write_text("int esc() { return 56; }\n", encoding="utf-8")
        outdir = work / "objs"
        outdir.mkdir()
        state = base / "ir_batch_escape.jsonl"
        esc_msg = ("gpu2exe: out of memory bad" + chr(92) + "slash" + chr(9) +
                   "line" + chr(13) + chr(10) + "next")
        r = h.compile(work, state,
                      ["/nologo", "/c", "/Fo" + str(outdir) + "/", "/std:c++20",
                       *esc_names],
                      {"gpu2exe": {"fail_from_ir": True,
                                   "fail_from_ir_message": esc_msg}},
                      driver_opts=["--jobs", "2", "--direct-ir", "--strict",
                                   "--from-ir-batch-wait-ms", "2000"])
        gpu = h.calls("gpu2exe")
        recs = h.read_state(state)
        esc_stderr = r.stderr.replace(chr(13), "")
        esc_expected = ("bad" + chr(92) + "slash" + chr(9) + "line")
        check("direct-IR batch unescapes status messages for classification/stderr",
              r.returncode != 0 and len(gpu) == 1
              and "--from-ir-list" in gpu[0]["argv"]
              and len(recs) == 2
              and all(rec.get("route") == "failed"
                      and rec.get("status") == "COMPILE_FAIL"
                      and rec.get("reason") == "gpu2exe_oom" for rec in recs)
              and esc_expected in esc_stderr
              and "next" in esc_stderr
              and "bad" + chr(92) + chr(92) + "slash" not in esc_stderr
              and "line" + chr(92) + "r" not in esc_stderr
              and "line" + chr(92) + "nnext" not in esc_stderr,
              (r.returncode, r.stderr, gpu, recs))

        import importlib.util
        sys.path.insert(0, str(ROOT / "scripts"))
        try:
            spec = importlib.util.spec_from_file_location("_driver_irbatch_parse",
                                                          str(DRIVER))
            ir_mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(ir_mod)
        finally:
            sys.path.remove(str(ROOT / "scripts"))
        ir_defaults, _ = ir_mod.parse_driver_args(["/c", "x.cpp"])
        ir_custom, _ = ir_mod.parse_driver_args(
            ["--from-ir-batch-max", "4", "--from-ir-batch-wait-ms", "25", "/c", "x.cpp"])
        ir_clamped, _ = ir_mod.parse_driver_args(
            ["--from-ir-batch-max", "-2", "--from-ir-batch-wait-ms", "-1", "/c", "x.cpp"])
        bad_ir_batch = False
        try:
            ir_mod.parse_driver_args(["--from-ir-batch-max", "nope", "/c", "x.cpp"])
        except ir_mod.DriverError:
            bad_ir_batch = True
        check("direct-IR batch options parse with defaults and clamps",
              ir_defaults["from_ir_batch_max"] == 8
              and ir_defaults["from_ir_batch_wait_ms"] == 0
              and ir_custom["from_ir_batch_max"] == 4
              and ir_custom["from_ir_batch_wait_ms"] == 25
              and ir_clamped["from_ir_batch_max"] == 0
              and ir_clamped["from_ir_batch_wait_ms"] == 0
              and bad_ir_batch,
              (ir_defaults, ir_custom, ir_clamped, bad_ir_batch))

    failed = 0
    for name, ok, detail in results:
        print(f"ok      {name}" if ok else f"FAILED  {name}\n        {detail}")
        failed += not ok
    print(f"{len(results) - failed} of {len(results)} checks passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
