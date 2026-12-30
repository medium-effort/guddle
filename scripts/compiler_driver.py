#!/usr/bin/env python3
"""Hybrid gpu2exe / MSVC compiler driver (cl.exe drop-in wrapper).

Routes each translation unit through the GPU compiler when it can handle it:

  * C TUs:   gpu2exe.exe -c <file.c> -o <file.obj>
  * C++ TUs: cl.exe /P -> front --cpu --all -> gpu2exe.exe -c
             (or with --direct-ir: cl.exe /P -> front --cpu --ir-bundle ->
              gpu2exe.exe -c --from-ir)
  * Unsupported TUs automatically fall back to cl.exe /c, unless --strict
    (or --no-fallback) is given.
  * TUs named in CPU_O2_TUS / --cpu-o2-list (default: bler_conditioner.cpp,
    gdeflate_compress_avx2_msvc.c, GDeflateCompress.cpp; values are
    comma/semicolon/whitespace
    separated or a .txt/@file list) bypass the GPU and are compiled straight
    with cl.exe /O2. Incoming /Od, /O1, /O2, /Ox, /Os, /Ot flags are replaced
    by /O2 while /arch:AVX2 and other codegen flags are preserved.

ABI consistency: every cl.exe invocation made by the driver preserves the
caller's CRT choice (/MD, /MDd, /MT, /MTd, /LD, ...), defaulting to /MD only
when none is given, and normalizes /D_ITERATOR_DEBUG_LEVEL=0 and /utf-8
(conflicting _ITERATOR_DEBUG_LEVEL defines are replaced). Pass
--no-abi-normalize to keep the incoming flags untouched.

The wrapper accepts the same command line as cl.exe for compiling one or more
source files (/c, /Fo, /D, /I, /std:..., /O2, /arch:AVX2, /showIncludes, ...).
When /showIncludes is present, the driver emits the matching "Note: including
file:" lines for GPU-compiled TUs too, so SCons header dependency scanning
keeps working.

Per-TU outcomes are appended to a shared JSONL state file (default
<TEMP>/gpu2exe_driver/state.jsonl, see --state-file / GPU2EXE_DRIVER_STATE).
Run the driver with --summary at the end of the build to print counts,
fallback reasons and timing:

  python scripts/compiler_driver.py --fallback-msvc --state-file build/state.jsonl <cl args>
  python scripts/compiler_driver.py --summary --state-file build/state.jsonl

Tool discovery: --gpu2exe / --front / --cl, then environment variables
GPU2EXE / GPU2EXE_FRONT / GPU2EXE_CL, then build/gpu2exe.exe (or the
toolchain name from toolchain_paths.py) and build/front.cpu.exe next to
this repository, then PATH. A tool path ending in .py is run with the
current Python interpreter (useful for unit tests).

The driver works from any current directory. Temporary files are created in
the system temporary directory (TEMP/TMP) and removed after every TU. If
scripts/gpu_guard.py exists next to this driver, real (non-.py) gpu2exe runs
are wrapped in its GPU mutex; pass --no-guard to disable that.
"""
from __future__ import annotations

import contextlib
import importlib.util
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import time
from collections import Counter

import toolchain_paths

ROOT = pathlib.Path(__file__).resolve().parents[1]
DEFAULT_CPU_O2_TUS = ("bler_conditioner.cpp", "gdeflate_compress_avx2_msvc.c", "GDeflateCompress.cpp")
GPU_CRASH_CODES = (3221226505, -1073740791, 3221225477, -1073741819)
COFF_MACHINE_X64 = 0x8664

VALUE_OPTIONS = {
    "--cpu-o2-list",
    "--front",
    "--gpu2exe",
    "--cl",
    "--state-file",
    "--timeout",
    "--preprocess-timeout",
    "--front-timeout",
    "--gpu-timeout",
    "--cl-timeout",
    "--work-dir",
}
BOOL_OPTIONS = {
    "--fallback-msvc",
    "--strict",
    "--no-fallback",
    "--direct-ir",
    "--summary",
    "--reset-summary",
    "--verbose",
    "-v",
    "--keep-temp",
    "--no-abi-normalize",
    "--no-default-cpu-o2",
    "--no-guard",
    "--guard",
    "--help",
    "-h",
}


class DriverError(Exception):
    pass


def _parse_name_list(value):
    """Parse comma/semicolon/whitespace separated names, or a .txt/@file list."""
    if not value:
        return []
    candidate = value.strip()
    file_candidate = None
    if candidate.startswith("@") and len(candidate) > 1:
        file_candidate = candidate[1:]
    elif os.path.isfile(candidate) and pathlib.Path(candidate).suffix.lower() in (
        ".txt",
        ".list",
        ".names",
        ".rsp",
    ):
        file_candidate = candidate
    if file_candidate:
        try:
            text = pathlib.Path(file_candidate).read_text(encoding="utf-8", errors="replace")
        except OSError:
            text = ""
        names = []
        for line in text.splitlines():
            line = line.strip()
            if line and not line.startswith("#"):
                names.append(line)
        return names
    names = []
    for item in re.split(r"[,;\s]+", value):
        item = item.strip()
        if item:
            names.append(item)
    return names


def _parse_rsp_text(text):
    """Tokenize a Windows-style response file."""
    tokens = []
    for line in text.splitlines():
        line = line.strip()
        if line and line.startswith("#"):
            continue
        # shlex with posix=False preserves backslashes in Windows paths.
        try:
            import shlex

            for tok in shlex.split(line, posix=False):
                if len(tok) >= 2 and tok[0] == '"' and tok[-1] == '"':
                    tok = tok[1:-1]
                tokens.append(tok)
        except ValueError:
            tokens.extend(line.split())
    return tokens


def expand_response_files(args):
    out = []
    for token in args:
        if len(token) > 1 and token[0] == "@" and os.path.isfile(token[1:]):
            try:
                text = pathlib.Path(token[1:]).read_text(encoding="utf-8", errors="replace")
            except OSError:
                out.append(token)
                continue
            out.extend(expand_response_files(_parse_rsp_text(text)))
        else:
            out.append(token)
    return out


def parse_driver_args(argv):
    opts = {
        "fallback": True,
        "direct_ir": False,
        "cpu_o2": [],
        "cpu_o2_no_default": False,
        "front": None,
        "gpu2exe": None,
        "cl": None,
        "state_file": None,
        "work_dir": None,
        "timeout": None,
        "preprocess_timeout": None,
        "front_timeout": None,
        "gpu_timeout": None,
        "cl_timeout": None,
        "keep_temp": False,
        "verbose": False,
        "normalize_abi": True,
        "summary": False,
        "reset_summary": False,
        "help": False,
        "guard": True,
    }
    cl_args = []
    args = expand_response_files(list(argv))
    i = 0
    while i < len(args):
        arg = args[i]
        if arg == "--":
            cl_args.extend(args[i + 1 :])
            break
        if arg in VALUE_OPTIONS:
            if i + 1 >= len(args):
                raise DriverError("option %s needs a value" % arg)
            value = args[i + 1]
            i += 2
            if arg == "--cpu-o2-list":
                opts["cpu_o2"].extend(_parse_name_list(value))
            elif arg == "--front":
                opts["front"] = value
            elif arg == "--gpu2exe":
                opts["gpu2exe"] = value
            elif arg == "--cl":
                opts["cl"] = value
            elif arg == "--state-file":
                opts["state_file"] = value
            elif arg == "--work-dir":
                opts["work_dir"] = value
            elif arg.startswith("--") and arg.endswith("timeout"):
                try:
                    seconds = float(value)
                except ValueError:
                    raise DriverError("option %s needs a number, got %r" % (arg, value))
                opts[arg[2:].replace("-", "_")] = seconds
            continue
        if arg in BOOL_OPTIONS:
            i += 1
            if arg == "--fallback-msvc":
                opts["fallback"] = True
            elif arg in ("--strict", "--no-fallback"):
                opts["fallback"] = False
            elif arg == "--direct-ir":
                opts["direct_ir"] = True
            elif arg == "--summary":
                opts["summary"] = True
            elif arg == "--reset-summary":
                opts["reset_summary"] = True
            elif arg in ("--verbose", "-v"):
                opts["verbose"] = True
            elif arg == "--keep-temp":
                opts["keep_temp"] = True
            elif arg == "--no-abi-normalize":
                opts["normalize_abi"] = False
            elif arg == "--no-default-cpu-o2":
                opts["cpu_o2_no_default"] = True
            elif arg == "--no-guard":
                opts["guard"] = False
            elif arg == "--guard":
                opts["guard"] = True
            elif arg in ("--help", "-h"):
                opts["help"] = True
            continue
        if arg.startswith("--"):
            raise DriverError("unknown driver option: %s" % arg)
        cl_args.append(arg)
        i += 1

    if opts["timeout"] is not None:
        for key in ("preprocess_timeout", "front_timeout", "gpu_timeout", "cl_timeout"):
            if opts[key] is None:
                opts[key] = opts["timeout"]
    defaults = {
        "preprocess_timeout": 60.0,
        "front_timeout": 60.0,
        "gpu_timeout": 120.0,
        "cl_timeout": 120.0,
    }
    for key, value in defaults.items():
        if opts[key] is None:
            opts[key] = value

    names = []
    if not opts["cpu_o2_no_default"]:
        names.extend(DEFAULT_CPU_O2_TUS)
    for env_name in ("CPU_O2_TUS", "GPU2EXE_CPU_O2_TUS"):
        env_value = os.environ.get(env_name)
        if env_value:
            names.extend(_parse_name_list(env_value))
    names.extend(opts["cpu_o2"])
    # Stable de-duplication while keeping order.
    seen = set()
    unique = []
    for name in names:
        key = _norm_match(name)
        if key not in seen:
            seen.add(key)
            unique.append(name)
    opts["cpu_o2"] = unique
    return opts, cl_args


def _norm_match(text):
    return text.replace("\\", "/").strip().strip('"').strip("'").lower()


def is_cpu_o2(source, entries):
    src = _norm_match(os.path.abspath(source))
    base = os.path.basename(src)
    for entry in entries:
        match = _norm_match(entry)
        if not match:
            continue
        if "/" not in match:
            if base == match:
                return True
        elif src == match or src.endswith("/" + match.lstrip("./")):
            return True
    return False


def _resolve_explicit(value):
    if not value:
        return None
    expanded = os.path.expandvars(os.path.expanduser(value))
    if os.path.isfile(expanded):
        return os.path.abspath(expanded)
    found = shutil.which(expanded)
    if found:
        return os.path.abspath(found)
    return None


def resolve_tool(explicit, env_names, relative_candidates, path_names):
    if explicit:
        candidate = _resolve_explicit(explicit)
        if candidate:
            return candidate
        return None
    for env_name in env_names:
        env_value = os.environ.get(env_name)
        if env_value:
            candidate = _resolve_explicit(env_value)
            if candidate:
                return candidate
    for rel in relative_candidates:
        candidate = ROOT / rel
        if candidate.is_file():
            return str(candidate)
    for name in path_names:
        found = shutil.which(name)
        if found:
            return os.path.abspath(found)
    return None


def tool_command(path):
    if path.lower().endswith(".py"):
        return [sys.executable, path]
    return [path]


def resolve_state_file(opts):
    if opts.get("state_file"):
        return pathlib.Path(opts["state_file"])
    env_value = os.environ.get("GPU2EXE_DRIVER_STATE") or os.environ.get("GPU2EXE_STATE_FILE")
    if env_value:
        return pathlib.Path(env_value)
    return pathlib.Path(tempfile.gettempdir()) / "gpu2exe_driver" / "state.jsonl"


def _lock_file(handle):
    if os.name == "nt":
        import msvcrt

        handle.seek(0, os.SEEK_END)
        if handle.tell() == 0:
            handle.write(b"\0")
            handle.flush()
        handle.seek(0)
        msvcrt.locking(handle.fileno(), msvcrt.LK_LOCK, 1)
    else:
        import fcntl

        fcntl.flock(handle.fileno(), fcntl.LOCK_EX)


def _unlock_file(handle):
    if os.name == "nt":
        import msvcrt

        handle.seek(0)
        msvcrt.locking(handle.fileno(), msvcrt.LK_UNLCK, 1)
    else:
        import fcntl

        fcntl.flock(handle.fileno(), fcntl.LOCK_UN)


def _with_state_lock(state_file, func):
    state_file = pathlib.Path(state_file)
    state_file.parent.mkdir(parents=True, exist_ok=True)
    lock_path = state_file.with_name(state_file.name + ".lock")
    with open(lock_path, "a+b") as lock_handle:
        _lock_file(lock_handle)
        try:
            return func(state_file)
        finally:
            _unlock_file(lock_handle)


def append_record(state_file, record):
    line = json.dumps(record, ensure_ascii=True, sort_keys=True)

    def _write(path):
        with open(path, "a", encoding="utf-8", newline="\n") as handle:
            handle.write(line + "\n")

    try:
        _with_state_lock(state_file, _write)
    except OSError:
        pass


def reset_state(state_file):
    def _clear(path):
        with open(path, "w", encoding="utf-8", newline="\n"):
            pass

    _with_state_lock(state_file, _clear)


def load_records(state_file):
    state_file = pathlib.Path(state_file)
    records = {}
    try:
        text = state_file.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return records
    for line in text.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            rec = json.loads(line)
        except ValueError:
            continue
        if not isinstance(rec, dict):
            continue
        key = rec.get("key") or rec.get("tu") or str(len(records))
        records[key] = rec
    return records


def coff_check(path):
    """Return (ok, reason, size)."""
    try:
        size = os.path.getsize(path)
    except OSError:
        return False, "gpu2exe_no_object", 0
    if size <= 0:
        return False, "gpu2exe_no_object", size
    try:
        with open(path, "rb") as handle:
            header = handle.read(20)
    except OSError:
        return False, "gpu2exe_no_object", size
    if len(header) < 20:
        return False, "bad_coff_magic", size
    machine = int.from_bytes(header[0:2], "little")
    sections = int.from_bytes(header[2:4], "little")
    symbols = int.from_bytes(header[12:16], "little")
    if machine != COFF_MACHINE_X64:
        return False, "bad_coff_magic", size
    if sections == 0 or symbols == 0:
        return False, "empty_object", size
    return True, "", size


def run_tool(cmd, timeout, cwd=None, env=None, guard=False):
    start = time.perf_counter()
    try:
        proc = subprocess.run(
            cmd,
            cwd=cwd,
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            errors="replace",
            timeout=timeout,
        )
        elapsed = time.perf_counter() - start
        return {
            "rc": proc.returncode,
            "out": proc.stdout or "",
            "err": proc.stderr or "",
            "log": (proc.stdout or "") + (proc.stderr or ""),
            "timed_out": False,
            "seconds": elapsed,
            "cmd": cmd,
        }
    except subprocess.TimeoutExpired as exc:
        elapsed = time.perf_counter() - start
        out = exc.stdout or ""
        err = exc.stderr or ""
        if isinstance(out, bytes):
            out = out.decode("utf-8", "replace")
        if isinstance(err, bytes):
            err = err.decode("utf-8", "replace")
        return {
            "rc": -1,
            "out": out,
            "err": err,
            "log": out + err,
            "timed_out": True,
            "seconds": elapsed,
            "cmd": cmd,
        }
    except OSError as exc:
        elapsed = time.perf_counter() - start
        return {
            "rc": 127,
            "out": "",
            "err": str(exc),
            "log": str(exc),
            "timed_out": False,
            "seconds": elapsed,
            "cmd": cmd,
        }


@contextlib.contextmanager
def gpu_guard_context(enabled, tool_path, env):
    if not enabled or os.environ.get("GPU2EXE_GUARD_HELD") == "1":
        with contextlib.nullcontext():
            yield
        return
    if not tool_path or tool_path.lower().endswith(".py"):
        with contextlib.nullcontext():
            yield
        return
    guard_path = ROOT / "scripts" / "gpu_guard.py"
    if not guard_path.is_file():
        with contextlib.nullcontext():
            yield
        return
    guard = None
    try:
        spec = importlib.util.spec_from_file_location("_gpu2exe_guard", str(guard_path))
        if spec is None or spec.loader is None:
            raise RuntimeError("guard spec unavailable")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        guard = module.acquire("gpu", workspace=os.getcwd(), quiet=True)
    except Exception:
        guard = None
    if guard is None:
        with contextlib.nullcontext():
            yield
        return
    with guard:
        yield


def run_gpu_tool(tool_path, cmd, timeout, opts, env):
    with gpu_guard_context(opts.get("guard", True), tool_path, env):
        return run_tool(cmd, timeout, env=env, guard=True)


def parse_cl_args(args):
    """Split cl-style args into sources, base flags and output spec."""
    sources = []
    flags = []
    out_spec = None
    show_includes = False
    is_compile = False
    force_cpp = False
    force_c = False

    def take_output_value(index, attached_index):
        value = args[index][attached_index:]
        if value.startswith(":"):
            value = value[1:]
        if value == "" and index + 1 < len(args):
            return args[index + 1], index + 1
        return value, index

    i = 0
    while i < len(args):
        arg = args[i]
        if not arg:
            i += 1
            continue
        if not arg.startswith("/") and not arg.startswith("-"):
            sources.append(arg)
            i += 1
            continue
        low = arg.lower()
        if low in ("/c", "-c"):
            is_compile = True
            i += 1
        elif low == "/nologo":
            i += 1
        elif low.startswith("/fo"):
            out_spec, i = take_output_value(i, 3)
            i += 1
        elif low.startswith(("/fe", "/fd", "/fm")):
            _, i = take_output_value(i, 3)
            i += 1
        elif low.startswith("/mp"):
            i += 1
        elif low == "/showincludes":
            show_includes = True
            i += 1
        elif arg.startswith("/Fi"):
            # /Fi<file> preprocess output; /FI<header> force include (case matters).
            if len(arg) > 3:
                i += 1
            else:
                i += 2
        elif arg in ("/P", "/E", "/EP"):
            i += 1
        elif low == "/tp":
            force_cpp = True
            flags.append(arg)
            i += 1
        elif low == "/tc":
            force_c = True
            flags.append(arg)
            i += 1
        elif arg in ("/D", "/I", "/FI") and i + 1 < len(args):
            flags.append(arg)
            flags.append(args[i + 1])
            i += 2
        else:
            flags.append(arg)
            i += 1
    return {
        "sources": sources,
        "flags": flags,
        "out_spec": out_spec,
        "show_includes": show_includes,
        "is_compile": is_compile,
        "force_cpp": force_cpp,
        "force_c": force_c,
    }


def normalize_cl_flags(flags, normalize_abi=True):
    out = []
    seen_utf8 = False
    seen_crt = False
    i = 0
    while i < len(flags):
        arg = flags[i]
        low = arg.lower()
        if arg in ("/D", "/I", "/FI") and i + 1 < len(flags):
            value = flags[i + 1]
            if arg == "/D" and normalize_abi and value.lower().startswith("_iterator_debug_level="):
                i += 2
                continue
            if arg == "/D" and value.lower() == "_iterator_debug_level":
                i += 2
                continue
            out.append(arg)
            out.append(value)
            i += 2
            continue
        crt = low[1:] if low[:1] in ("/", "-") else ""
        if normalize_abi and crt in ("md", "mdd", "mt", "mtd", "ld", "ldd"):
            seen_crt = True
            out.append(arg)
            i += 1
            continue
        if normalize_abi and (
            low.startswith("/d_iterator_debug_level") or low.startswith("-d_iterator_debug_level")
        ):
            i += 1
            continue
        if low == "/utf-8" or low == "-utf-8":
            seen_utf8 = True
        out.append(arg)
        i += 1
    if normalize_abi:
        if not seen_crt:
            out.append("/MD")
        out.append("/D_ITERATOR_DEBUG_LEVEL=0")
    if not seen_utf8:
        out.append("/utf-8")
    return out


def force_o2(flags):
    out = []
    for arg in flags:
        if re.match(r"^/(od|o1|o2|ox|os|ot)$", arg, re.IGNORECASE):
            continue
        out.append(arg)
    out.append("/O2")
    return out


def translate_gpu_c_flags(flags):
    out = []
    i = 0
    while i < len(flags):
        arg = flags[i]
        low = arg.lower()
        if arg in ("/I", "/D", "/FI") and i + 1 < len(flags):
            value = flags[i + 1]
            if arg == "/I":
                out.extend(["-I", value])
            elif arg == "/D":
                out.extend(["-D", value])
            else:
                out.extend(["-include", value])
            i += 2
            continue
        if arg.startswith("/I") and len(arg) > 2:
            out.extend(["-I", arg[2:]])
        elif arg.startswith("/D") and len(arg) > 2:
            out.extend(["-D", arg[2:]])
        elif arg.startswith("/FI") and len(arg) > 3:
            out.extend(["-include", arg[3:]])
        elif low.startswith("/std:"):
            value = low.split(":", 1)[1]
            if value in ("c11", "c17", "gnu11", "gnu17"):
                out.append("-std=" + value)
            elif value == "clatest":
                out.append("-std=c17")
        i += 1
    return out


def classify_front_failure(result, output_path, direct_ir=False):
    log = result["log"]
    low = log.lower()
    if result["timed_out"]:
        return "front_timeout"
    if result["rc"] == 9 and "out of memory" in low:
        return "front_oom"
    if result["rc"] in GPU_CRASH_CODES:
        return "front_crash"
    if result["rc"] == 0:
        if direct_ir:
            return "front_ir_gap" if "ir-bundle:" in low else "empty_c_output"
        return "empty_c_output"
    if direct_ir or "ir-bundle:" in low:
        return "front_ir_gap"
    if "unsupported" in low or "not supported" in low or "not understood" in low:
        return "front_unsupported"
    if (
        re.search(r"\.(i|h|hpp|cuh|cpp|xutility|memory|type_traits):\d+", log)
        or "expected" in low
        or "error" in low
        or "near `" in low
        or "this is not" in low
        or "is not a" in low
        or "no function fits" in low
        or "no matching" in low
    ):
        return "front_parse_error"
    return "front_error_other"


def classify_gpu_failure(result, object_path):
    if result["timed_out"]:
        return "gpu2exe_timeout", ""
    if result["rc"] != 0:
        log = result["log"]
        low = log.lower()
        if "does not support sse/avx" in low or "sse/avx" in low:
            return "gpu2exe_unsupported_simd", log
        if "assembler messages" in low:
            return "gpu2exe_assembler_error", log
        if "out of memory" in low:
            return "gpu2exe_oom", log
        if "unresolved external symbol" in low:
            return "gpu2exe_unresolved_symbol", log
        if "not supported" in low or "unsupported" in low or "not understood" in low:
            return "gpu2exe_unsupported", log
        return "gpu2exe_failed", log
    ok, reason, _ = coff_check(object_path)
    if ok:
        return "", ""
    return reason, result["log"]


def show_includes_lines(log):
    return [line.rstrip() for line in log.splitlines() if "including file:" in line.lower()]


def emit_show_includes(log, stream=None):
    stream = stream or sys.stdout
    for line in show_includes_lines(log):
        print(line, file=stream, flush=True)


def forward_cl_output(result):
    if result.get("out"):
        sys.stdout.write(result["out"])
        sys.stdout.flush()
    if result.get("err"):
        sys.stderr.write(result["err"])
        sys.stderr.flush()


def display_tu(source):
    try:
        cwd = os.getcwd()
        absolute = os.path.abspath(source)
        rel = os.path.relpath(absolute, cwd)
        if not rel.startswith("..") and not os.path.isabs(rel):
            return rel.replace("\\", "/")
    except (OSError, ValueError):
        pass
    return os.path.basename(source)


def source_kind(source, cl_info):
    if cl_info["force_cpp"]:
        return "cpp"
    if cl_info["force_c"]:
        return "c"
    ext = os.path.splitext(source)[1].lower()
    if ext in (".cpp", ".cxx", ".cc", ".c++", ".cp", ".cuh"):
        return "cpp"
    return "c"


def output_path_for(source, out_spec, source_count):
    stem = os.path.splitext(os.path.basename(source))[0]
    if out_spec:
        if out_spec.endswith(("/", "\\")) or os.path.isdir(out_spec):
            return os.path.join(out_spec, stem + ".obj")
        if source_count > 1:
            directory = os.path.dirname(out_spec) or "."
            return os.path.join(directory, stem + ".obj")
        return out_spec
    return stem + ".obj"


def build_tools(opts):
    exe_name = toolchain_paths.exe_name()
    gpu2exe = resolve_tool(
        opts.get("gpu2exe"),
        ("GPU2EXE", "GPU2EXE_EXE"),
        ("build/" + exe_name, exe_name),
        (exe_name, os.path.splitext(exe_name)[0]),
    )
    front = resolve_tool(
        opts.get("front"),
        ("GPU2EXE_FRONT", "GPU2EXE_FRONT_EXE"),
        ("build/front.cpu.exe", "front.cpu.exe"),
        ("front.cpu.exe", "front.cpu"),
    )
    cl = resolve_tool(
        opts.get("cl"),
        ("GPU2EXE_CL", "GPU2EXE_CL_EXE"),
        (),
        ("cl.exe", "cl"),
    )
    return {"gpu2exe": gpu2exe, "front": front, "cl": cl}


def compile_tu(source, obj, kind, cl_info, opts, tools, env):
    total_start = time.perf_counter()
    tu_display = display_tu(source)
    obj_abs = os.path.abspath(obj)
    obj_display = display_tu(obj)
    key = os.path.normcase(obj_abs)
    base_flags = list(cl_info["flags"])
    show_includes = cl_info["show_includes"]
    cl_path = tools["cl"]
    gpu_path = tools["gpu2exe"]
    front_path = tools["front"]
    normalized_flags = normalize_cl_flags(base_flags, opts["normalize_abi"])

    os.makedirs(os.path.dirname(obj_abs) or ".", exist_ok=True)
    try:
        os.unlink(obj_abs)
    except OSError:
        pass

    record = {
        "key": key,
        "tu": tu_display,
        "kind": kind,
        "obj": obj_display,
        "ts": round(time.time(), 3),
    }

    # CPU_O2_TUS route: straight to cl /O2, skipping the GPU path.
    if is_cpu_o2(source, opts["cpu_o2"]):
        if cl_path is None:
            message = "gpu2exe-driver: cl.exe not found for CPU_O2_TUS %s" % tu_display
            print(message, file=sys.stderr)
            record.update(
                {
                    "route": "failed",
                    "status": "COMPILE_FAIL",
                    "reason": "cl_missing",
                    "seconds": {"total": round(time.perf_counter() - total_start, 3)},
                }
            )
            append_record(resolve_state_file(opts), record)
            return False, message, 1
        flags = force_o2(normalized_flags)
        cmd = tool_command(cl_path) + ["/nologo", "/c"] + flags
        if show_includes:
            cmd.append("/showIncludes")
        cmd += ["/Fo" + obj_abs, source]
        result = run_tool(cmd, opts["cl_timeout"], env=env)
        forward_cl_output(result)
        ok, _, _ = coff_check(obj_abs)
        elapsed = round(time.perf_counter() - total_start, 3)
        if result["rc"] == 0 and ok:
            record.update(
                {
                    "route": "cpu_o2",
                    "status": "CPU_O2",
                    "reason": "cpu_o2_list",
                    "seconds": {
                        "total": elapsed,
                        "cl": round(result["seconds"], 3),
                    },
                }
            )
            append_record(resolve_state_file(opts), record)
            return True, "", 0
        reason = "cl_timeout" if result["timed_out"] else "cl_failed"
        if result["rc"] == 0 and not ok:
            reason = "cl_bad_object"
        record.update(
            {
                "route": "failed",
                "status": "COMPILE_FAIL",
                "reason": reason,
                "seconds": {"total": elapsed, "cl": round(result["seconds"], 3)},
            }
        )
        append_record(resolve_state_file(opts), record)
        message = "gpu2exe-driver: %s: CPU_O2 compile failed (%s)" % (tu_display, reason)
        print(message, file=sys.stderr)
        rc = result["rc"] if result["rc"] else 1
        return False, message, rc

    # GPU path.
    tmp_root = opts.get("work_dir") or tempfile.gettempdir()
    tmp_dir = tempfile.mkdtemp(prefix="gpu2exe_driver_", dir=tmp_root)
    gpu_fail_reason = ""
    gpu_fail_log = ""
    gpu_seconds = 0.0
    preprocess_seconds = 0.0
    front_seconds = 0.0
    gpu2exe_seconds = 0.0
    pre_summary = ""
    try:
        pre_path = os.path.join(tmp_dir, "tu.i")
        c_path = os.path.join(tmp_dir, "tu.c")
        bundle_path = os.path.join(tmp_dir, "tu.gxir")
        gpu_obj = os.path.join(tmp_dir, "tu.gpu.obj")

        need_preprocess = kind == "cpp" or (kind == "c" and show_includes)
        if need_preprocess:
            if cl_path is None:
                gpu_fail_reason = "preprocess_cl_missing"
                gpu_fail_log = "cl.exe not found for preprocessing"
            else:
                cmd = (
                    tool_command(cl_path)
                    + ["/nologo", "/P", "/Fi" + pre_path]
                    + normalized_flags
                )
                if show_includes:
                    cmd.append("/showIncludes")
                cmd.append(source)
                result = run_tool(cmd, opts["preprocess_timeout"], env=env)
                preprocess_seconds = result["seconds"]
                pre_exists = os.path.isfile(pre_path) and os.path.getsize(pre_path) > 0
                if result["timed_out"]:
                    gpu_fail_reason = "preprocess_timeout"
                    gpu_fail_log = result["log"]
                elif result["rc"] != 0 or not pre_exists:
                    gpu_fail_reason = "preprocess_fail"
                    gpu_fail_log = result["log"]
                else:
                    pre_summary = result["log"]

        if not gpu_fail_reason and kind == "c":
            if gpu_path is None:
                gpu_fail_reason = "gpu2exe_missing"
                gpu_fail_log = "%s not found" % toolchain_paths.exe_name()
            else:
                cmd = tool_command(gpu_path) + ["-c", source, "-o", gpu_obj]
                cmd += translate_gpu_c_flags(base_flags)
                result = run_gpu_tool(gpu_path, cmd, opts["gpu_timeout"], opts, env)
                gpu2exe_seconds = result["seconds"]
                reason, log = classify_gpu_failure(result, gpu_obj)
                if reason:
                    gpu_fail_reason = reason
                    gpu_fail_log = log

        elif not gpu_fail_reason and kind == "cpp":
            if front_path is None:
                gpu_fail_reason = "front_missing"
                gpu_fail_log = "front.cpu.exe not found"
            elif opts["direct_ir"]:
                cmd = tool_command(front_path) + [
                    "--cpu",
                    "--ir-bundle",
                    bundle_path,
                    pre_path,
                ]
                result = run_tool(cmd, opts["front_timeout"], env=env)
                front_seconds = result["seconds"]
                bundle_ok = os.path.isfile(bundle_path) and os.path.getsize(bundle_path) > 0
                if result["timed_out"] or result["rc"] != 0 or not bundle_ok:
                    gpu_fail_reason = classify_front_failure(result, bundle_path, direct_ir=True)
                    gpu_fail_log = result["log"]
                elif gpu_path is None:
                    gpu_fail_reason = "gpu2exe_missing"
                    gpu_fail_log = "%s not found" % toolchain_paths.exe_name()
                else:
                    cmd = tool_command(gpu_path) + [
                        "-c",
                        "--from-ir",
                        bundle_path,
                        "-o",
                        gpu_obj,
                    ]
                    result = run_gpu_tool(gpu_path, cmd, opts["gpu_timeout"], opts, env)
                    gpu2exe_seconds = result["seconds"]
                    reason, log = classify_gpu_failure(result, gpu_obj)
                    if reason:
                        gpu_fail_reason = reason
                        gpu_fail_log = log
            else:
                cmd = tool_command(front_path) + [
                    "--cpu",
                    "--all",
                    "--export-all",
                    pre_path,
                    c_path,
                ]
                result = run_tool(cmd, opts["front_timeout"], env=env)
                front_seconds = result["seconds"]
                c_ok = os.path.isfile(c_path) and os.path.getsize(c_path) > 0
                if result["timed_out"] or result["rc"] != 0 or not c_ok:
                    gpu_fail_reason = classify_front_failure(result, c_path)
                    gpu_fail_log = result["log"]
                elif gpu_path is None:
                    gpu_fail_reason = "gpu2exe_missing"
                    gpu_fail_log = "%s not found" % toolchain_paths.exe_name()
                else:
                    cmd = tool_command(gpu_path) + ["-c", c_path, "-o", gpu_obj]
                    result = run_gpu_tool(gpu_path, cmd, opts["gpu_timeout"], opts, env)
                    gpu2exe_seconds = result["seconds"]
                    reason, log = classify_gpu_failure(result, gpu_obj)
                    if reason:
                        gpu_fail_reason = reason
                        gpu_fail_log = log

        if not gpu_fail_reason:
            ok, _, _ = coff_check(gpu_obj)
            if ok:
                try:
                    os.replace(gpu_obj, obj_abs)
                except OSError:
                    shutil.copyfile(gpu_obj, obj_abs)
                emit_show_includes(pre_summary)
                if kind == "c":
                    route = "gpu_c"
                elif opts["direct_ir"]:
                    route = "gpu_direct_ir"
                else:
                    route = "gpu_cpp"
                elapsed = round(time.perf_counter() - total_start, 3)
                gpu_total = round(preprocess_seconds + front_seconds + gpu2exe_seconds, 3)
                record.update(
                    {
                        "route": route,
                        "status": "GPU_PASS",
                        "reason": "pass",
                        "seconds": {
                            "total": elapsed,
                            "gpu": gpu_total,
                            "preprocess": round(preprocess_seconds, 3),
                            "front": round(front_seconds, 3),
                            "gpu2exe": round(gpu2exe_seconds, 3),
                            "cl": 0.0,
                        },
                    }
                )
                append_record(resolve_state_file(opts), record)
                return True, "", 0
            gpu_fail_reason = "empty_object"

        # GPU path failed. Either fail loudly or fall back to cl /c.
        gpu_total = round(preprocess_seconds + front_seconds + gpu2exe_seconds, 3)
        if not opts["fallback"]:
            if gpu_fail_log:
                sys.stderr.write(gpu_fail_log)
                if not gpu_fail_log.endswith("\n"):
                    sys.stderr.write("\n")
                sys.stderr.flush()
            elapsed = round(time.perf_counter() - total_start, 3)
            record.update(
                {
                    "route": "failed",
                    "status": "COMPILE_FAIL",
                    "reason": gpu_fail_reason or "gpu2exe_failed",
                    "seconds": {
                        "total": elapsed,
                        "gpu": gpu_total,
                        "preprocess": round(preprocess_seconds, 3),
                        "front": round(front_seconds, 3),
                        "gpu2exe": round(gpu2exe_seconds, 3),
                        "cl": 0.0,
                    },
                }
            )
            append_record(resolve_state_file(opts), record)
            message = "gpu2exe-driver: %s: GPU compile failed (%s); fallback disabled" % (
                tu_display,
                gpu_fail_reason or "gpu2exe_failed",
            )
            print(message, file=sys.stderr)
            return False, message, 1

        if cl_path is None:
            message = "gpu2exe-driver: %s: GPU path failed (%s) and cl.exe was not found for fallback" % (
                tu_display,
                gpu_fail_reason or "gpu2exe_failed",
            )
            print(message, file=sys.stderr)
            elapsed = round(time.perf_counter() - total_start, 3)
            record.update(
                {
                    "route": "failed",
                    "status": "COMPILE_FAIL",
                    "reason": gpu_fail_reason or "gpu2exe_failed",
                    "seconds": {"total": elapsed, "gpu": gpu_total, "cl": 0.0},
                }
            )
            append_record(resolve_state_file(opts), record)
            return False, message, 1

        try:
            os.unlink(obj_abs)
        except OSError:
            pass
        cmd = tool_command(cl_path) + ["/nologo", "/c"] + normalized_flags
        if show_includes:
            cmd.append("/showIncludes")
        cmd += ["/Fo" + obj_abs, source]
        result = run_tool(cmd, opts["cl_timeout"], env=env)
        forward_cl_output(result)
        ok, _, _ = coff_check(obj_abs)
        elapsed = round(time.perf_counter() - total_start, 3)
        cl_seconds = round(result["seconds"], 3)
        if result["rc"] == 0 and ok:
            record.update(
                {
                    "route": "msvc_fallback",
                    "status": "MSVC_FALLBACK",
                    "reason": gpu_fail_reason or "gpu2exe_failed",
                    "seconds": {
                        "total": elapsed,
                        "gpu": gpu_total,
                        "preprocess": round(preprocess_seconds, 3),
                        "front": round(front_seconds, 3),
                        "gpu2exe": round(gpu2exe_seconds, 3),
                        "cl": cl_seconds,
                    },
                }
            )
            append_record(resolve_state_file(opts), record)
            return True, "", 0
        reason = "cl_timeout" if result["timed_out"] else "cl_failed"
        if result["rc"] == 0 and not ok:
            reason = "cl_bad_object"
        record.update(
            {
                "route": "failed",
                "status": "COMPILE_FAIL",
                "reason": gpu_fail_reason or "gpu2exe_failed",
                "seconds": {
                    "total": elapsed,
                    "gpu": gpu_total,
                    "preprocess": round(preprocess_seconds, 3),
                    "front": round(front_seconds, 3),
                    "gpu2exe": round(gpu2exe_seconds, 3),
                    "cl": cl_seconds,
                },
                "cl_reason": reason,
            }
        )
        append_record(resolve_state_file(opts), record)
        message = "gpu2exe-driver: %s: compile failed after GPU fallback (%s; cl %s)" % (
            tu_display,
            gpu_fail_reason or "gpu2exe_failed",
            reason,
        )
        print(message, file=sys.stderr)
        rc = result["rc"] if result["rc"] else 1
        return False, message, rc
    finally:
        if opts.get("keep_temp"):
            print("gpu2exe-driver: kept temp dir %s" % tmp_dir, file=sys.stderr)
        else:
            shutil.rmtree(tmp_dir, ignore_errors=True)


def _join_names(names, limit=12):
    if len(names) <= limit:
        return ", ".join(names)
    return ", ".join(names[:limit]) + " (+%d more)" % (len(names) - limit)


def print_summary(state_file, verbose=False, stream=None):
    stream = stream or sys.stdout
    records = load_records(state_file)
    recs = list(records.values())
    if not recs:
        print("gpu2exe hybrid driver summary: no TUs recorded", file=stream)
        return 0
    counts = Counter(rec.get("route", "failed") for rec in recs)
    gpu_c = counts.get("gpu_c", 0)
    gpu_cpp = counts.get("gpu_cpp", 0)
    gpu_dir = counts.get("gpu_direct_ir", 0)
    gpu_total = gpu_c + gpu_cpp + gpu_dir
    cpu_o2 = counts.get("cpu_o2", 0)
    fallback = counts.get("msvc_fallback", 0)
    failed = counts.get("failed", 0)
    total_seconds = 0.0
    gpu_seconds = 0.0
    cl_seconds = 0.0
    for rec in recs:
        seconds = rec.get("seconds") or {}
        try:
            total_seconds += float(seconds.get("total", 0.0))
            gpu_seconds += float(seconds.get("gpu", 0.0))
            cl_seconds += float(seconds.get("cl", 0.0))
        except (TypeError, ValueError):
            pass
    header = (
        "gpu2exe hybrid driver summary: %d TUs | GPU %d (C %d, C++ %d, direct-IR %d) | "
        "CPU-O2 %d | MSVC fallback %d | failed %d | total %.2fs (GPU %.2fs, CPU %.2fs)"
        % (
            len(recs),
            gpu_total,
            gpu_c,
            gpu_cpp,
            gpu_dir,
            cpu_o2,
            fallback,
            failed,
            total_seconds,
            gpu_seconds,
            cl_seconds,
        )
    )
    print(header, file=stream)
    fb_reasons = Counter(
        rec.get("reason", "unknown") for rec in recs if rec.get("route") == "msvc_fallback"
    )
    if fb_reasons:
        reason_text = ", ".join(
            "%s=%d" % (name, count)
            for name, count in sorted(fb_reasons.items(), key=lambda item: (-item[1], item[0]))
        )
    else:
        reason_text = "none"
    print("  fallback reasons: " + reason_text, file=stream)
    fb_tus = sorted(rec.get("tu", "?") for rec in recs if rec.get("route") == "msvc_fallback")
    if fb_tus:
        print("  fallback TUs: " + _join_names(fb_tus), file=stream)
    o2_tus = sorted(rec.get("tu", "?") for rec in recs if rec.get("route") == "cpu_o2")
    if o2_tus:
        print("  CPU-O2 TUs: " + _join_names(o2_tus), file=stream)
    failed_tus = sorted(
        "%s (%s)" % (rec.get("tu", "?"), rec.get("reason", "unknown"))
        for rec in recs
        if rec.get("route") == "failed"
    )
    if failed_tus:
        print("  failed TUs: " + _join_names(failed_tus), file=stream)
    if verbose:
        for rec in sorted(recs, key=lambda item: item.get("tu", "")):
            seconds = rec.get("seconds") or {}
            print(
                "  [%s] %s%s total=%.2fs gpu=%.2fs cpu=%.2fs"
                % (
                    rec.get("route", "?"),
                    rec.get("tu", "?"),
                    (" reason=" + rec["reason"]) if rec.get("reason") else "",
                    float(seconds.get("total", 0.0)),
                    float(seconds.get("gpu", 0.0)),
                    float(seconds.get("cl", 0.0)),
                ),
                file=stream,
            )
    return 0


def print_help(stream=None):
    stream = stream or sys.stdout
    print(__doc__.strip(), file=stream)
    return 0


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    try:
        opts, cl_args = parse_driver_args(argv)
    except DriverError as exc:
        print("gpu2exe-driver: %s" % exc, file=sys.stderr)
        return 2
    if opts["help"]:
        return print_help()
    state_file = resolve_state_file(opts)
    if opts["reset_summary"]:
        reset_state(state_file)
        if not opts["summary"]:
            print("gpu2exe-driver: cleared %s" % state_file)
            return 0
    if opts["summary"]:
        return print_summary(state_file, verbose=opts["verbose"])

    if not cl_args:
        print("gpu2exe-driver: no compiler arguments (use --help)", file=sys.stderr)
        return 2

    cl_info = parse_cl_args(cl_args)
    tools = build_tools(opts)
    env = dict(os.environ)

    # Non-compile invocations (for example link/exe calls) pass through to cl.
    if not cl_info["is_compile"]:
        if tools["cl"] is None:
            print("gpu2exe-driver: cl.exe not found for pass-through", file=sys.stderr)
            return 1
        cmd = tool_command(tools["cl"]) + cl_args
        result = run_tool(cmd, max(opts["cl_timeout"], 600.0), env=env)
        forward_cl_output(result)
        return result["rc"]

    if not cl_info["sources"]:
        print("gpu2exe-driver: no source files in compiler arguments", file=sys.stderr)
        return 2

    overall = 0
    for source in cl_info["sources"]:
        kind = source_kind(source, cl_info)
        obj = output_path_for(source, cl_info["out_spec"], len(cl_info["sources"]))
        ok, _message, rc = compile_tu(source, obj, kind, cl_info, opts, tools, env)
        if not ok:
            overall = rc or 1
    return overall


if __name__ == "__main__":
    sys.exit(main())
