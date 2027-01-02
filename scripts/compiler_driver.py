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
keeps working. With multiple sources, --jobs N runs preprocessing, frontend
translation and MSVC fallback compiles in parallel CPU workers while a GPU
worker compiles C and generated-C TUs in batched gpu2exe --outdir waves
(one CUDA context per wave; failing TUs named by gpu2exe's error output are
retried to MSVC fallback without recompiling the rest). --max-gpu-c-bytes N
optionally routes C++ frontend outputs larger than N bytes straight to the
MSVC fallback (default 0 = no cap, full GPU coverage). --max-gpu-preprocessed-bytes N
skips frontend+GPU entirely for C++ TUs whose preprocessed .i exceeds N bytes
(also default 0 = no cap).

Optional CPU shared-header PCH snapshots (--pch, default off): for multi-source
C++ builds the driver preprocesses candidates with the same cl.exe /P command
as the normal path, finds shared #line include anchors across candidate clusters
(for example godot-cpp TUs vs compression TUs), emits or reuses up to twelve
content/frontend-keyed GXPCH001 snapshots with front.cpu.exe --emit-pch (cold
snapshots are emitted by up to four parallel workers with private attempt
directories), and runs matching TUs (including --direct-ir bundles) with
--use-pch when the text before the anchor is token-free. Trivial, non-inert,
or unmatched prefixes are skipped; any PCH emit or use failure falls back to
the normal path; GPU frontend builds and single-source invocations skip PCH.

Optional warm per-TU object cache (enabled by default; disable with
--no-obj-cache or the contract OBJ_CACHE variable set to 0): caches final COFF
objects under <work_dir>/gpu2exe_obj_cache keyed by source content, normalized
flags, toolchain/frontend fingerprints, contract cache-key variables, and
validated header dependency mtimes. Cache hits copy the cached object, record
route cached_obj with cache_hit=true, and skip cl preprocessing, frontend and
gpu2exe. --obj-cache-limit-mb sets the LRU budget (default 2048 MB).

Persistent negative route cache (enabled by default; disable with the contract
ROUTE_CACHE variable set to 0): deterministic gpu2exe_unsupported_simd and
gpu2exe_limit rejections are recorded under <work_dir>/gpu2exe_route_cache
keyed by source content, normalized flags, mode, contract cache-key variables
and toolchain fingerprints. A later matching TU is routed straight to the
normal cl.exe fallback, skipping repeated GPU attempts while still compiling
the original source with MSVC. GPU failure records preserve the captured
diagnostic output in an optional gpu_fail_log state field (including after
successful cl fallback).

Direct-IR manifest batching (multi-source parallel --direct-ir path; enabled by
default): two or more pending --from-ir bundles are passed to one
`gpu2exe -c --from-ir-list <manifest> --from-ir-status <status>` call using
the GXIRLIST1 TSV protocol. Status lines map back to each item for per-item
success, fallback, timeout/failure, and timing attribution; chunks are capped
by `--from-ir-batch-max N` (default 8, 0/1 disables batching and keeps legacy
per-item `--from-ir` calls). `--from-ir-batch-wait-ms N` (default 0) optionally
lets the GPU worker wait briefly for in-flight frontend work to enqueue more
direct-IR items before dispatching a chunk. If the batch invocation fails with
no status lines (old gpu2exe or unsupported option), the driver retries those
items once with legacy `--from-ir`.

Memory admission (multi-source parallel path): tool processes reserve memory
from a pool derived from available commit memory at 70 percent minus a 512 MB
cushion; the limit is re-clamped at each acquisition against current free
commit. The contract MEM_BUDGET_MB variable overrides the automatic limit for
testing or explicit control. Direct-IR and batch gpu2exe calls reserve 512 MB.
After a front_oom, front_crash or gpu2exe_oom failure, PCH retry and cl fallback
wait for memory headroom before starting. The contract DRIVER_PROFILE variable
set to 1 logs memory budget, slot and backoff events as gpu2exe-driver-profile
lines.

Optional heterogeneous CPU+GPU work-stealing (--work-steal or --cpu-steal,
default off): when multi-source --jobs workers are idle, they can claim
large/heavy GPU-pending TUs from the shared queue and compile them with cl.exe
in parallel while the GPU wave processes the rest. A TU is considered heavy
when its source, preprocessed or generated-C size is at least --steal-min-bytes
(default 65536). Stolen TUs are recorded with route cpu_steal; if their cl.exe
compile fails the TU is retried once on the GPU without being stealable again.
CPU_O2_TUS, fallback and the max-gpu-*-bytes caps keep their normal behavior.

Per-TU outcomes are appended to a shared JSONL state file (default
<TEMP>/<tool>_driver/state.jsonl, see --state-file and the contract
DRIVER_STATE/STATE_FILE variables). Run the driver with --summary at the end of
the build to print counts, fallback reasons and timing:

  python scripts/compiler_driver.py --fallback-msvc --state-file build/state.jsonl <cl args>
  python scripts/compiler_driver.py --summary --state-file build/state.jsonl

Tool discovery: --gpu2exe / --front / --cl, then the contract EXE / FRONT /
FRONT_CPU / CL variables, then the toolchain artifacts from toolchain_paths.py
next to this repository, then PATH. A tool path ending in .py is run with the
current Python interpreter (useful for unit tests).

The driver works from any current directory. Temporary files are created in
the system temporary directory (TEMP/TMP) and removed after every TU. If
scripts/gpu_guard.py exists next to this driver, real (non-.py) gpu2exe runs
are wrapped in its GPU mutex; pass --no-guard to disable that.
"""
from __future__ import annotations

import contextlib
import hashlib
import importlib.util
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import traceback
from collections import Counter, deque

import toolchain_paths
import tool_env

ROOT = pathlib.Path(__file__).resolve().parents[1]
DEFAULT_CPU_O2_TUS = ("bler_conditioner.cpp", "gdeflate_compress_avx2_msvc.c", "GDeflateCompress.cpp")
GPU_CRASH_CODES = (3221226505, -1073740791, 3221225477, -1073741819)
COFF_MACHINE_X64 = 0x8664

VALUE_OPTIONS = {
    "--cpu-o2-list",
    "--front",
    "--front-gpu",
    "--gpu2exe",
    "--cl",
    "--state-file",
    "--timeout",
    "--preprocess-timeout",
    "--front-timeout",
    "--gpu-timeout",
    "--cl-timeout",
    "--work-dir",
    "--jobs",
    "--gpu-batch-size",
    "--from-ir-batch-max",
    "--from-ir-batch-wait-ms",
    "--max-gpu-c-bytes",
    "--max-gpu-preprocessed-bytes",
    "--steal-min-bytes",
    "--obj-cache-limit-mb",
    "--obj-cache-limit-bytes",
    "--obj-cache-dir",
}
BOOL_OPTIONS = {
    "--fallback-msvc",
    "--strict",
    "--no-fallback",
    "--direct-ir",
    "--gpu-front",
    "--summary",
    "--reset-summary",
    "--verbose",
    "-v",
    "--keep-temp",
    "--no-abi-normalize",
    "--no-default-cpu-o2",
    "--no-guard",
    "--guard",
    "--work-steal",
    "--cpu-steal",
    "--pch",
    "--no-obj-cache",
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
        "gpu_front": False,
        "cpu_o2": [],
        "cpu_o2_no_default": False,
        "front": None,
        "front_gpu": None,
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
        "jobs": 1,
        "gpu_batch_size": 64,
        "from_ir_batch_max": 8,
        "from_ir_batch_wait_ms": 0,
        "max_gpu_c_bytes": 0,
        "max_gpu_preprocessed_bytes": 0,
        "work_steal": False,
        "steal_min_bytes": 65536,
        "pch": False,
        "obj_cache": True,
        "obj_cache_limit_mb": None,
        "obj_cache_limit_bytes": None,
        "obj_cache_dir": None,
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
            elif arg == "--front-gpu":
                opts["front_gpu"] = value
            elif arg == "--gpu2exe":
                opts["gpu2exe"] = value
            elif arg == "--cl":
                opts["cl"] = value
            elif arg == "--state-file":
                opts["state_file"] = value
            elif arg == "--work-dir":
                opts["work_dir"] = value
            elif arg == "--obj-cache-dir":
                opts["obj_cache_dir"] = value
            elif arg == "--jobs":
                try:
                    opts["jobs"] = max(1, int(value))
                except ValueError:
                    raise DriverError("option %s needs an integer, got %r" % (arg, value))
            elif arg == "--gpu-batch-size":
                try:
                    opts["gpu_batch_size"] = max(1, int(value))
                except ValueError:
                    raise DriverError("option %s needs an integer, got %r" % (arg, value))
            elif arg in ("--from-ir-batch-max", "--from-ir-batch-wait-ms"):
                try:
                    number = max(0, int(value))
                except ValueError:
                    raise DriverError("option %s needs an integer, got %r" % (arg, value))
                opts[arg[2:].replace("-", "_")] = number
            elif arg == "--max-gpu-c-bytes":
                try:
                    opts["max_gpu_c_bytes"] = max(0, int(value))
                except ValueError:
                    raise DriverError("option %s needs an integer, got %r" % (arg, value))
            elif arg == "--max-gpu-preprocessed-bytes":
                try:
                    opts["max_gpu_preprocessed_bytes"] = max(0, int(value))
                except ValueError:
                    raise DriverError("option %s needs an integer, got %r" % (arg, value))
            elif arg == "--steal-min-bytes":
                try:
                    opts["steal_min_bytes"] = max(0, int(value))
                except ValueError:
                    raise DriverError("option %s needs an integer, got %r" % (arg, value))
            elif arg in ("--obj-cache-limit-mb", "--obj-cache-limit-bytes"):
                try:
                    number = float(value)
                except ValueError:
                    raise DriverError("option %s needs a number, got %r" % (arg, value))
                opts[arg[2:].replace("-", "_")] = max(0.0, number)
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
            elif arg == "--gpu-front":
                opts["gpu_front"] = True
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
            elif arg in ("--work-steal", "--cpu-steal"):
                opts["work_steal"] = True
            elif arg == "--pch":
                opts["pch"] = True
            elif arg == "--no-obj-cache":
                opts["obj_cache"] = False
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
    for env_name in tool_env.env_names("CPU_O2_TUS"):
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
    env_value = tool_env.get_string("DRIVER_STATE") or tool_env.get_string("STATE_FILE")
    if env_value:
        return pathlib.Path(env_value)
    return pathlib.Path(tempfile.gettempdir()) / (toolchain_paths.tool_name() + "_driver") / "state.jsonl"


OBJ_CACHE_VERSION = 1
OBJ_CACHE_DIR_NAME = "gpu2exe_obj_cache"
OBJ_CACHE_MANIFEST = "manifest.json"
OBJ_CACHE_OBJECT = "object.obj"
OBJ_CACHE_DEFAULT_LIMIT_MB = 2048
_OBJ_CACHE_LOCK = threading.Lock()
_BINARY_HASH_CACHE = {}


def _hash_file(path):
    h = hashlib.sha256()
    try:
        with open(path, "rb") as handle:
            while True:
                block = handle.read(1 << 20)
                if not block:
                    break
                h.update(block)
        return h.hexdigest()
    except OSError:
        return ""


def _cached_binary_hash(path):
    if not path:
        return ""
    try:
        stat = os.stat(path)
    except OSError:
        return ""
    key = (os.path.normcase(os.path.abspath(path)), stat.st_size, stat.st_mtime_ns)
    cached = _BINARY_HASH_CACHE.get(key)
    if cached is not None:
        return cached
    digest = _hash_file(path)
    _BINARY_HASH_CACHE[key] = digest
    return digest


def _obj_cache_enabled(opts):
    if not opts.get("obj_cache", True):
        return False
    if tool_env.is_disabled("OBJ_CACHE"):
        return False
    return True


def _obj_cache_limit_bytes(opts):
    raw_bytes = opts.get("obj_cache_limit_bytes")
    if raw_bytes is None:
        env_bytes = tool_env.raw_env("OBJ_CACHE_LIMIT_BYTES")
        if env_bytes:
            try:
                raw_bytes = float(env_bytes)
            except ValueError:
                raw_bytes = None
    if raw_bytes is not None:
        return max(0, int(raw_bytes))
    raw_mb = opts.get("obj_cache_limit_mb")
    if raw_mb is None:
        env_mb = tool_env.raw_env("OBJ_CACHE_LIMIT_MB")
        if env_mb:
            try:
                raw_mb = float(env_mb)
            except ValueError:
                raw_mb = None
    if raw_mb is None:
        raw_mb = OBJ_CACHE_DEFAULT_LIMIT_MB
    return max(0, int(float(raw_mb) * 1024 * 1024))


def _flag_include_dirs(flags):
    dirs = []
    i = 0
    while i < len(flags):
        flag = flags[i]
        if flag in ("/I", "-I") and i + 1 < len(flags):
            dirs.append(flags[i + 1])
            i += 2
            continue
        if len(flag) > 2 and flag[:2].lower() in ("/i", "-i"):
            dirs.append(flag[2:])
        i += 1
    return dirs


def _resolve_dep_path(raw_path, source, include_dirs, cwd):
    if not raw_path:
        return None
    clean = raw_path.replace("\\\\", "\\")
    candidates = [clean] if os.path.isabs(clean) else []
    if not os.path.isabs(clean):
        candidates.append(os.path.join(cwd, clean))
        for inc in include_dirs:
            candidates.append(os.path.join(inc, clean))
        candidates.append(os.path.join(os.path.dirname(os.path.abspath(source)), clean))
    source_abs = os.path.normcase(os.path.abspath(source))
    for candidate in candidates:
        try:
            abs_path = os.path.abspath(candidate)
            if os.path.normcase(abs_path) == source_abs:
                continue
            stat = os.stat(abs_path)
            if os.path.isfile(abs_path):
                return (abs_path, int(stat.st_mtime_ns), int(stat.st_size))
        except OSError:
            continue
    return None


def _obj_cache_deps_from_pre(pre_path, source, include_dirs, include_log="", cwd=None):
    cwd = cwd or os.getcwd()
    deps = {}
    try:
        with open(pre_path, "rb") as handle:
            for raw in handle:
                if not (raw.startswith(b"#line ") or raw.startswith(b"# ")):
                    continue
                q1 = raw.find(b'"')
                q2 = raw.rfind(b'"')
                if q1 < 0 or q2 <= q1:
                    continue
                path = raw[q1 + 1:q2].decode("utf-8", "replace")
                dep = _resolve_dep_path(path, source, include_dirs, cwd)
                if dep is not None:
                    deps[os.path.normcase(dep[0])] = dep
    except OSError:
        pass
    for line in (include_log or "").splitlines():
        marker = "including file:"
        pos = line.lower().find(marker)
        if pos < 0:
            continue
        path = line[pos + len(marker):].strip()
        dep = _resolve_dep_path(path, source, include_dirs, cwd)
        if dep is not None:
            deps[os.path.normcase(dep[0])] = dep
    return [[deps[key][0], deps[key][1], deps[key][2], _cached_binary_hash(deps[key][0])]
            for key in sorted(deps)]


class ObjectCache:
    """Content-addressed per-TU object cache under work_dir/gpu2exe_obj_cache."""

    def __init__(self, opts, tools, normalized_flags, env, show_includes=False):
        self.opts = opts
        self.tools = tools or {}
        self.flags = tuple(normalized_flags or ())
        self.env = env or {}
        self.show_includes = bool(show_includes)
        self.include_dirs = _flag_include_dirs(self.flags)
        self.limit_bytes = _obj_cache_limit_bytes(opts)
        self.enabled = _obj_cache_enabled(opts) and self.limit_bytes > 0
        base = opts.get("obj_cache_dir") or tool_env.get_string("OBJ_CACHE_DIR", self.env) or opts.get("work_dir") or tempfile.gettempdir()
        if not os.path.basename(base).lower().startswith(OBJ_CACHE_DIR_NAME):
            self.root = os.path.join(base, OBJ_CACHE_DIR_NAME)
        else:
            self.root = base
        self.tool_fingerprint = ""
        if self.enabled:
            fp = hashlib.sha256()
            for label in ("front", "front_gpu", "gpu2exe", "cl"):
                fp.update(label.encode("ascii"))
                fp.update(b"=")
                fp.update(_cached_binary_hash(self.tools.get(label)).encode("ascii"))
                fp.update(b"\0")
            self.tool_fingerprint = fp.hexdigest()

    def lookup_key(self, source, kind):
        source_abs = os.path.normcase(os.path.abspath(source))
        h = hashlib.sha256()
        h.update(("v%d\0" % OBJ_CACHE_VERSION).encode("ascii"))
        h.update(source_abs.encode("utf-8", "replace"))
        h.update(b"\0")
        h.update(_hash_file(source).encode("ascii"))
        h.update(b"\0")
        h.update((kind or "").encode("ascii"))
        h.update(b"\0")
        for flag in self.flags:
            h.update(flag.encode("utf-8", "replace"))
            h.update(b"\0")
        mode = (
            "pch=%d\ngpu_front=%d\ndirect_ir=%d\nnormalize_abi=%d\nshow_includes=%d\ncpu_o2=%d\n"
            % (
                int(bool(self.opts.get("pch"))),
                int(bool(self.opts.get("gpu_front"))),
                int(bool(self.opts.get("direct_ir"))),
                int(bool(self.opts.get("normalize_abi", True))),
                int(self.show_includes),
                int(is_cpu_o2(source, self.opts.get("cpu_o2") or [])),
            )
        ).encode("ascii")
        h.update(mode)
        h.update(("cpu_o2_list=" + "|".join(sorted(self.opts.get("cpu_o2") or []))).encode("utf-8", "replace"))
        h.update(b"\0include=")
        h.update((self.env.get("INCLUDE") or "").encode("utf-8", "replace"))
        h.update(b"\0tools=")
        h.update(self.tool_fingerprint.encode("ascii"))
        h.update(b"\0env=")
        for suffix, value in tool_env.cache_key_env_pairs(self.env):
            h.update(("%s=%s\0" % (suffix, value)).encode("utf-8", "replace"))
        return h.hexdigest()

    def lookup(self, source, kind):
        if not self.enabled:
            return None
        key = self.lookup_key(source, kind)
        entry_dir = os.path.join(self.root, key)
        manifest_path = os.path.join(entry_dir, OBJ_CACHE_MANIFEST)
        try:
            with _OBJ_CACHE_LOCK:
                with open(manifest_path, "r", encoding="utf-8") as handle:
                    manifest = json.load(handle)
                if not isinstance(manifest, dict):
                    return None
                if manifest.get("version") != OBJ_CACHE_VERSION or manifest.get("key") != key:
                    return None
                if manifest.get("source_sha256") != _hash_file(source):
                    return None
                deps = manifest.get("deps")
                if not isinstance(deps, list):
                    return None
                for dep in deps:
                    if not isinstance(dep, (list, tuple)) or len(dep) not in (3, 4):
                        return None
                    try:
                        st = os.stat(str(dep[0]))
                        if int(st.st_mtime_ns) != int(dep[1]) or int(st.st_size) != int(dep[2]):
                            return None
                        if len(dep) == 4 and _cached_binary_hash(str(dep[0])) != str(dep[3]):
                            return None
                    except (OSError, ValueError, TypeError):
                        return None
                object_name = manifest.get("object") or OBJ_CACHE_OBJECT
                object_path = os.path.join(entry_dir, object_name)
                size = os.path.getsize(object_path)
                if size <= 0 or size != int(manifest.get("size", -1)):
                    return None
                notes = manifest.get("include_notes") or []
                if not isinstance(notes, list):
                    notes = []
                try:
                    os.utime(entry_dir, None)
                except OSError:
                    pass
                return {
                    "entry_dir": entry_dir,
                    "object_path": object_path,
                    "manifest": manifest,
                    "include_notes": [str(x) for x in notes],
                }
        except (OSError, ValueError, TypeError):
            return None

    def restore(self, hit, obj_abs):
        if not hit:
            return False
        try:
            out_dir = os.path.dirname(obj_abs) or "."
            os.makedirs(out_dir, exist_ok=True)
            with _OBJ_CACHE_LOCK:
                if not os.path.isfile(hit["object_path"]):
                    return False
                fd, tmp = tempfile.mkstemp(prefix=".objcache_", dir=out_dir)
                os.close(fd)
                try:
                    shutil.copyfile(hit["object_path"], tmp)
                    os.replace(tmp, obj_abs)
                    return True
                except OSError:
                    try:
                        os.unlink(tmp)
                    except OSError:
                        pass
                    return False
        except OSError:
            return False

    def _deps_from_pre(self, pre_path, source, include_log):
        return _obj_cache_deps_from_pre(
            pre_path, source, self.include_dirs, include_log=include_log, cwd=os.getcwd()
        )

    def store(self, source, kind, obj_abs, pre_path=None, pch_digest="", include_log=""):
        if not self.enabled:
            return False
        if not pre_path or not os.path.isfile(pre_path):
            return False
        try:
            obj_size = os.path.getsize(obj_abs)
        except OSError:
            return False
        if obj_size <= 0 or obj_size > self.limit_bytes:
            return False
        key = self.lookup_key(source, kind)
        source_sha = _hash_file(source)
        pre_sha = _hash_file(pre_path)
        deps = self._deps_from_pre(pre_path, source, include_log) if pre_sha else []
        notes = show_includes_lines(include_log) if include_log else []
        full = hashlib.sha256()
        full.update(key.encode("ascii"))
        full.update((pre_sha or "").encode("ascii"))
        full.update((pch_digest or "").encode("ascii"))
        for dep in deps:
            dep_text = "%s|%s|%s|%s|" % (dep[0], dep[1], dep[2],
                                         dep[3] if len(dep) > 3 else "")
            full.update(dep_text.encode("utf-8", "replace"))
        entry_dir = os.path.join(self.root, key)
        manifest = {
            "version": OBJ_CACHE_VERSION,
            "key": key,
            "full_key": full.hexdigest(),
            "object": OBJ_CACHE_OBJECT,
            "object_path": os.path.join(entry_dir, OBJ_CACHE_OBJECT),
            "size": int(obj_size),
            "output_size": int(obj_size),
            "object_sha256": _hash_file(obj_abs),
            "source": os.path.abspath(source),
            "source_sha256": source_sha,
            "preprocessed_sha256": pre_sha,
            "flags": list(self.flags),
            "kind": kind,
            "pch_digest": pch_digest or "",
            "tool_fingerprint": self.tool_fingerprint,
            "deps": deps,
            "include_notes": notes,
            "created_ns": time.time_ns(),
        }
        try:
            with _OBJ_CACHE_LOCK:
                os.makedirs(self.root, exist_ok=True)
                entry_dir = os.path.join(self.root, key)
                os.makedirs(entry_dir, exist_ok=True)
                obj_path = os.path.join(entry_dir, OBJ_CACHE_OBJECT)
                tmp_obj = os.path.join(entry_dir, ".object.%d.%d.tmp" % (os.getpid(), threading.get_ident()))
                tmp_manifest = os.path.join(entry_dir, ".manifest.%d.%d.tmp" % (os.getpid(), threading.get_ident()))
                try:
                    shutil.copyfile(obj_abs, tmp_obj)
                    os.replace(tmp_obj, obj_path)
                    with open(tmp_manifest, "w", encoding="utf-8", newline="\n") as handle:
                        json.dump(manifest, handle, ensure_ascii=True, sort_keys=True, separators=(",", ":"))
                    os.replace(tmp_manifest, os.path.join(entry_dir, OBJ_CACHE_MANIFEST))
                finally:
                    for tmp in (tmp_obj, tmp_manifest):
                        try:
                            if os.path.exists(tmp):
                                os.unlink(tmp)
                        except OSError:
                            pass
                self._evict_locked()
                return True
        except OSError:
            return False

    def _evict_locked(self):
        if not os.path.isdir(self.root):
            return
        entries = []
        total = 0
        try:
            with os.scandir(self.root) as it:
                for entry in it:
                    if not entry.is_dir():
                        continue
                    size = 0
                    for dirpath, _dirnames, filenames in os.walk(entry.path):
                        for name in filenames:
                            try:
                                size += os.path.getsize(os.path.join(dirpath, name))
                            except OSError:
                                pass
                    try:
                        mtime = entry.stat().st_mtime_ns
                    except OSError:
                        mtime = 0
                    entries.append((mtime, size, entry.path))
                    total += size
        except OSError:
            return
        if total <= self.limit_bytes:
            return
        for _mtime, size, path in sorted(entries):
            if total <= self.limit_bytes:
                break
            shutil.rmtree(path, ignore_errors=True)
            total -= size


NEG_ROUTE_CACHE_VERSION = 1
NEG_ROUTE_CACHE_DIR_NAME = "gpu2exe_route_cache"
NEG_ROUTE_CACHEABLE_REASONS = ("gpu2exe_unsupported_simd", "gpu2exe_limit")


def _route_cache_enabled(opts):
    if not opts.get("route_cache", True):
        return False
    return not tool_env.is_disabled("ROUTE_CACHE")


class NegativeRouteCache:
    """Content-keyed cache for deterministic GPU route rejections.

    Only reasons in NEG_ROUTE_CACHEABLE_REASONS are stored. Entries live under
    <work_dir>/gpu2exe_route_cache; a hit still runs the normal cl.exe fallback
    so correctness never depends on the cache.
    """

    def __init__(self, opts, tools, normalized_flags, env, show_includes=False):
        self.opts = opts
        self.tools = tools or {}
        self.flags = tuple(normalized_flags or ())
        self.env = env or {}
        self.show_includes = bool(show_includes)
        self.enabled = _route_cache_enabled(opts)
        base = opts.get("work_dir") or tempfile.gettempdir()
        self.root = os.path.join(base, NEG_ROUTE_CACHE_DIR_NAME)
        self.tool_fingerprint = ""
        if self.enabled:
            fp = hashlib.sha256()
            for label in ("gpu2exe", "front", "front_gpu"):
                path = self.tools.get(label)
                fp.update(label.encode("ascii"))
                fp.update(b"=")
                if path:
                    fp.update(os.path.normcase(os.path.abspath(path)).encode("utf-8", "replace"))
                fp.update(b"|")
                fp.update(_cached_binary_hash(path).encode("ascii"))
                fp.update(b"\0")
            self.tool_fingerprint = fp.hexdigest()

    def _entry_key(self, source, kind):
        source_sha = _hash_file(source)
        source_abs = os.path.normcase(os.path.abspath(source))
        h = hashlib.sha256()
        h.update(("v%d\0" % NEG_ROUTE_CACHE_VERSION).encode("ascii"))
        h.update(source_abs.encode("utf-8", "replace"))
        h.update(b"\0")
        h.update(source_sha.encode("ascii"))
        h.update(b"\0")
        h.update((kind or "").encode("ascii"))
        h.update(b"\0")
        for flag in self.flags:
            h.update(flag.encode("utf-8", "replace"))
            h.update(b"\0")
        mode = (
            "pch=%d\ngpu_front=%d\ndirect_ir=%d\nnormalize_abi=%d\nshow_includes=%d\ncpu_o2=%d\n"
            % (
                int(bool(self.opts.get("pch"))),
                int(bool(self.opts.get("gpu_front"))),
                int(bool(self.opts.get("direct_ir"))),
                int(bool(self.opts.get("normalize_abi", True))),
                int(self.show_includes),
                int(is_cpu_o2(source, self.opts.get("cpu_o2") or [])),
            )
        ).encode("ascii")
        h.update(mode)
        h.update(("cpu_o2_list=" + "|".join(sorted(self.opts.get("cpu_o2") or []))).encode(
            "utf-8", "replace"))
        h.update(b"\0include=")
        h.update((self.env.get("INCLUDE") or "").encode("utf-8", "replace"))
        h.update(b"\0tools=")
        h.update(self.tool_fingerprint.encode("ascii"))
        h.update(b"\0env=")
        for suffix, value in tool_env.cache_key_env_pairs(self.env):
            h.update(("%s=%s\0" % (suffix, value)).encode("utf-8", "replace"))
        return h.hexdigest(), source_sha

    def key(self, source, kind):
        return self._entry_key(source, kind)[0]

    def _path_for(self, key):
        return os.path.join(self.root, key + ".json")

    def lookup(self, source, kind):
        if not self.enabled:
            return ""
        key, source_sha = self._entry_key(source, kind)
        path = self._path_for(key)
        try:
            with open(path, "r", encoding="utf-8") as handle:
                entry = json.load(handle)
            if not isinstance(entry, dict):
                return ""
            if entry.get("version") != NEG_ROUTE_CACHE_VERSION or entry.get("key") != key:
                return ""
            reason = entry.get("reason")
            if reason not in NEG_ROUTE_CACHEABLE_REASONS:
                return ""
            if entry.get("source_sha256") != source_sha:
                return ""
            try:
                os.utime(path, None)
            except OSError:
                pass
            return str(reason)
        except (OSError, ValueError, TypeError):
            return ""

    def record(self, source, kind, reason):
        if not self.enabled or reason not in NEG_ROUTE_CACHEABLE_REASONS:
            return False
        key, source_sha = self._entry_key(source, kind)
        entry = {
            "version": NEG_ROUTE_CACHE_VERSION,
            "key": key,
            "reason": reason,
            "source": os.path.abspath(source),
            "source_sha256": source_sha,
            "flags": list(self.flags),
            "kind": kind,
            "tool_fingerprint": self.tool_fingerprint,
            "created_ns": time.time_ns(),
        }
        try:
            with _OBJ_CACHE_LOCK:
                os.makedirs(self.root, exist_ok=True)
                path = self._path_for(key)
                tmp = os.path.join(
                    self.root,
                    ".%s.%d.%d.tmp" % (key[:16], os.getpid(), threading.get_ident()),
                )
                try:
                    with open(tmp, "w", encoding="utf-8", newline="\n") as handle:
                        json.dump(entry, handle, ensure_ascii=True, sort_keys=True,
                                  separators=(",", ":"))
                    os.replace(tmp, path)
                finally:
                    try:
                        if os.path.exists(tmp):
                            os.unlink(tmp)
                    except OSError:
                        pass
            return True
        except OSError:
            return False


def _obj_cache_hit_record(item, hit, elapsed, show_includes):
    record = item["record"]
    record.update({
        "route": "cached_obj",
        "status": "CACHE_HIT",
        "reason": "object_cache",
        "cache_hit": True,
        "seconds": {
            "total": round(elapsed, 3),
            "gpu": 0.0,
            "preprocess": 0.0,
            "front": 0.0,
            "gpu2exe": 0.0,
            "cl": 0.0,
        },
    })
    return record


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
            if len(header) < 20:
                return False, "bad_coff_magic", size
            machine = int.from_bytes(header[0:2], "little")
            sections = int.from_bytes(header[2:4], "little")
            symptr = int.from_bytes(header[8:12], "little")
            symbols = int.from_bytes(header[12:16], "little")
            if machine != COFF_MACHINE_X64:
                return False, "bad_coff_magic", size
            if sections == 0 or symbols == 0:
                return False, "empty_object", size
            table = handle.read(40 * sections)
            if len(table) < 40 * sections:
                return False, "truncated_object", size
            raw_payload = 0
            for i in range(sections):
                sec = table[40 * i : 40 * (i + 1)]
                raw_size = int.from_bytes(sec[16:20], "little")
                raw_ptr = int.from_bytes(sec[20:24], "little")
                if raw_size and raw_ptr + raw_size <= size:
                    raw_payload += raw_size
            if raw_payload == 0:
                return False, "empty_object", size
            if symptr == 0 or symptr + 18 * symbols > size:
                return False, "truncated_object", size
    except OSError:
        return False, "gpu2exe_no_object", size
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
    if not enabled or tool_env.get_bool("GUARD_HELD"):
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


def front_c_command(front_path, is_gpu, pre_path, c_path, pch_path=None):
    cmd = tool_command(front_path) + ([] if is_gpu else ["--cpu"])
    if pch_path and not is_gpu:
        cmd += ["--use-pch", pch_path]
    return cmd + ["--all", "--export-all", pre_path, c_path]


def front_ir_command(front_path, is_gpu, bundle_path, pre_path, pch_path=None):
    cmd = tool_command(front_path) + ([] if is_gpu else ["--cpu"])
    if pch_path and not is_gpu:
        cmd += ["--use-pch", pch_path]
    return cmd + ["--export-all", "--ir-bundle", bundle_path, pre_path]


PCH_MAGIC = b"GXPCH001"


def pch_cache_file_valid(path):
    """Check the GXPCH001 header version, endianness, and payload length."""
    try:
        size = os.path.getsize(path)
        with open(path, "rb") as f:
            blob = f.read(168)
    except OSError:
        return False
    if size < 168 or len(blob) < 168 or blob[:8] != PCH_MAGIC:
        return False
    version = int.from_bytes(blob[8:12], "little")
    endian = int.from_bytes(blob[12:16], "little")
    if version != 1 or endian != 0x01020304:
        return False
    payload_size = int.from_bytes(blob[52:60], "little")
    nseg = int.from_bytes(blob[164:168], "little")
    payload_at = 168 + 12 * nseg
    return payload_at <= size and payload_at + payload_size == size


def longest_common_prefix_len(paths, skips=None):
    """Length of the longest byte prefix shared by every file, streamed in chunks."""
    handles = []
    try:
        for i, p in enumerate(paths):
            f = open(p, "rb")
            handles.append(f)
            if skips and i < len(skips) and skips[i]:
                f.seek(skips[i])
        total = 0
        chunk = 1 << 16
        while handles:
            blocks = [f.read(chunk) for f in handles]
            if any(not b for b in blocks):
                break
            base = blocks[0]
            diff = len(base)
            for b in blocks[1:]:
                if b != base:
                    n = min(len(base), len(b), diff)
                    i = 0
                    while i < n and base[i] == b[i]:
                        i += 1
                    if i < diff:
                        diff = i
            total += diff
            if diff < len(base):
                break
            if chunk < (1 << 20):
                chunk *= 2
        return total
    finally:
        for f in handles:
            try:
                f.close()
            except OSError:
                pass


def pch_front_fingerprint(front_path):
    h = hashlib.sha256()
    h.update(PCH_MAGIC)
    try:
        with open(front_path, "rb") as f:
            while True:
                block = f.read(1 << 20)
                if not block:
                    break
                h.update(block)
    except OSError:
        h.update(os.path.abspath(str(front_path)).encode("utf-8", "replace"))
    return h.hexdigest()


def pch_marker_offsets(path):
    """Return [(byte offset, quoted path)] for every #line marker in a preprocessed file."""
    result = []
    try:
        with open(path, "rb") as f:
            data = f.read()
    except OSError:
        return result
    cur = 0
    for raw_line in data.splitlines(keepends=True):
        if raw_line.startswith(b"#line "):
            q1 = raw_line.find(b'"')
            q2 = raw_line.rfind(b'"')
            if q1 != -1 and q2 > q1:
                try:
                    marker_path = raw_line[q1 + 1:q2].decode("utf-8", "replace")
                except UnicodeDecodeError:
                    marker_path = raw_line[q1 + 1:q2].decode("latin-1")
                result.append((cur, marker_path))
        cur += len(raw_line)
    return result


def pch_common_anchor(files):
    """Return (anchor path, skip offsets) for the earliest shared include marker."""
    marker_lists = [pch_marker_offsets(p) for p in files]
    return pch_common_anchor_from_markers(marker_lists)


def pch_common_anchor_from_markers(marker_lists):
    if not marker_lists or any(not ml for ml in marker_lists):
        return None, [0] * len(marker_lists)
    common = set(path for _, path in marker_lists[0])
    for ml in marker_lists[1:]:
        common &= set(path for _, path in ml)
    if not common:
        return None, [0] * len(marker_lists)
    best_anchor = None
    best_max_offset = None
    for anchor in common:
        offsets = []
        ok = True
        for ml in marker_lists:
            pos = None
            for off, path in ml:
                if path == anchor:
                    pos = off
                    break
            if pos is None:
                ok = False
                break
            offsets.append(pos)
        if not ok:
            continue
        max_offset = max(offsets)
        if best_max_offset is None or max_offset < best_max_offset:
            best_max_offset = max_offset
            best_anchor = anchor
            best_offsets = offsets
    if best_anchor is None:
        return None, [0] * len(marker_lists)
    return best_anchor, best_offsets


def pch_leading_is_inert_bytes(data):
    """Mirror the front guard: only whitespace, comments, #line and non-pack pragmas."""
    i = 0
    n = len(data)
    name = b"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_"
    while i < n:
        c = data[i]
        if c in b" \t\r\n\f\v":
            i += 1
            continue
        if data.startswith(b"//", i):
            e = data.find(b"\n", i)
            i = n if e < 0 else e + 1
            continue
        if data.startswith(b"/*", i):
            e = data.find(b"*/", i + 2)
            if e < 0:
                return False
            i = e + 2
            continue
        if c == 35:  # '#'
            e = data.find(b"\n", i)
            line = data[i + 1:(n if e < 0 else e)].lstrip(b" \t")
            if line.startswith(b"pragma"):
                rest = line[6:]
                if not rest or rest[0] not in name:
                    rest = rest.lstrip(b" \t")
                    if rest.startswith(b"pack") and (len(rest) == 4 or rest[4] not in name):
                        return False
            i = n if e < 0 else e + 1
            continue
        return False
    return True


def pch_prelude_is_inert(path, limit):
    if limit <= 0:
        return True
    data = read_prefix_bytes(path, limit)
    return data is not None and pch_leading_is_inert_bytes(data)


def pch_prefix_skip_reason(prefix):
    """Return why a PCH prefix is unusable, or an empty string when meaningful."""
    if not prefix:
        return "empty prefix"
    if len(prefix) < 8:
        return "prefix shorter than 8 bytes"
    if not prefix.endswith(b"\n"):
        return "prefix does not end at a complete line"
    nonws = sum(1 for b in prefix if b not in b" \t\r\n\f\v")
    if nonws < 8:
        return "prefix has too few non-whitespace bytes"
    for raw_line in prefix.splitlines():
        line = raw_line.strip()
        if not line or line.startswith(b"#") or line.startswith(b"//") or line.startswith(b"/*") or line.startswith(b"*"):
            continue
        return ""
    return "prefix has no declaration-like lines"


def pch_prefix_is_meaningful(prefix):
    """Reject empty, whitespace-only, comment/directive-only, or partial-line prefixes."""
    return not pch_prefix_skip_reason(prefix)


PCH_MAX_GROUPS = 12
PCH_MARKER_SCAN = 256
PCH_CANDIDATE_LIMIT = 24
PCH_EMIT_MAX_PARALLEL = 4
PCH_EMIT_MEM_UNIT_MB = 512


def pch_emit_reserve_mb(prefix):
    return max(300, int((len(prefix) / (1024 * 1024)) * 110))


def pch_plan_groups(files, marker_lists=None):
    """Return candidate shared-prefix groups ordered by covered bytes.

    Each plan is (anchor, indices, offsets, prefix, common). Different include
    clusters in one build (for example godot-cpp TUs and compression TUs) can
    share much larger prefixes than the intersection of every candidate.
    """
    if len(files) < 2:
        return []
    if marker_lists is None:
        marker_lists = [pch_marker_offsets(p) for p in files]
    anchor_offsets = {}
    for idx, ml in enumerate(marker_lists):
        seen = set()
        for off, path in ml[:PCH_MARKER_SCAN]:
            if path in seen:
                continue
            seen.add(path)
            anchor_offsets.setdefault(path, {})[idx] = off
    paths = [p for p, d in anchor_offsets.items() if len(d) >= 2]
    by_count = sorted(
        paths, key=lambda p: (-len(anchor_offsets[p]), min(anchor_offsets[p].values()), p)
    )[:PCH_CANDIDATE_LIMIT]
    by_offset = sorted(
        paths, key=lambda p: (min(anchor_offsets[p].values()), -len(anchor_offsets[p]), p)
    )[:PCH_CANDIDATE_LIMIT]
    ordered = []
    for p in by_count + by_offset:
        if p not in ordered:
            ordered.append(p)
    if any(not ml for ml in marker_lists) or not ordered:
        ordered.append(None)
    best_by_digest = {}
    for anchor in ordered:
        if anchor is None:
            idxs = list(range(len(files)))
            offsets = [0] * len(files)
        else:
            offsets_by_idx = anchor_offsets[anchor]
            idxs = sorted(offsets_by_idx)
            offsets = [offsets_by_idx[i] for i in idxs]
        group_paths = [files[i] for i in idxs]
        common = longest_common_prefix_len(group_paths, offsets)
        if common <= 0:
            continue
        data = read_prefix_bytes(group_paths[0], common, offsets[0])
        if not data:
            continue
        cut = data.rfind(b"\n") + 1
        if cut <= 0:
            continue
        prefix = data[:cut]
        if pch_prefix_skip_reason(prefix):
            continue
        digest = hashlib.sha256(prefix).digest()
        plan = (len(prefix) * len(idxs), anchor, idxs, offsets, prefix, common)
        old = best_by_digest.get(digest)
        if old is None or plan[0] > old[0]:
            best_by_digest[digest] = plan
    plans = sorted(best_by_digest.values(),
                   key=lambda p: (-len(p[4]), -p[0], len(p[2]), p[1] or ""))
    return [(p[1], p[2], p[3], p[4], p[5]) for p in plans]


def build_cached_pch(prefix_bytes, front_path, opts, env, tmp_root, verbose=False, meta=None,
                     *, front_fingerprint=None, log=None):
    """Return a cached GXPCH001 path for prefix_bytes, or None on any PCH error."""
    def say(message):
        if not verbose:
            return
        if log is not None:
            log(message)
        else:
            print(message, file=sys.stderr)

    skip_reason = pch_prefix_skip_reason(prefix_bytes)
    if skip_reason:
        say("gpu2exe-driver: PCH skipped: %s (%d bytes prefix)" % (skip_reason, len(prefix_bytes)))
        return None
    key = hashlib.sha256()
    key.update(PCH_MAGIC)
    key.update(hashlib.sha256(prefix_bytes).digest())
    key.update((front_fingerprint or pch_front_fingerprint(front_path)).encode("ascii"))
    digest = key.hexdigest()
    base_dir = opts.get("work_dir") or tempfile.gettempdir()
    cache_dir = os.path.join(base_dir, "gpu2exe_pch_cache")
    try:
        os.makedirs(cache_dir, exist_ok=True)
    except OSError:
        say("gpu2exe-driver: PCH skipped: cannot create cache directory (%d bytes prefix)" % len(prefix_bytes))
        return None
    cache_path = os.path.join(cache_dir, "pch_" + digest[:32] + ".pch")
    if pch_cache_file_valid(cache_path):
        if meta is not None:
            meta["cache_hit"] = True
            meta["digest"] = digest
        say("gpu2exe-driver: PCH cache hit %s (%d bytes prefix)" % (cache_path, len(prefix_bytes)))
        return cache_path
    if not front_path:
        say("gpu2exe-driver: PCH skipped: frontend path unavailable (%d bytes prefix)" % len(prefix_bytes))
        return None
    try:
        os.makedirs(tmp_root, exist_ok=True)
        attempt_dir = tempfile.mkdtemp(prefix="pch_", dir=tmp_root)
    except OSError:
        say("gpu2exe-driver: PCH skipped: cannot create temporary directory (%d bytes prefix)" % len(prefix_bytes))
        return None
    prefix_path = os.path.join(attempt_dir, "prefix.i")
    tmp_pch = os.path.join(attempt_dir, "out.pch")
    result = None
    publish_failed = False
    try:
        with open(prefix_path, "wb") as f:
            f.write(prefix_bytes)
        cmd = tool_command(front_path) + ["--cpu", "--emit-pch", tmp_pch, prefix_path]
        result = run_tool(cmd, opts["front_timeout"], env=env)
        good = pch_cache_file_valid(tmp_pch)
        if result["rc"] == 0 and not result["timed_out"] and good:
            try:
                os.replace(tmp_pch, cache_path)
            except OSError:
                if not pch_cache_file_valid(cache_path):
                    publish_failed = True
                    raise
            if meta is not None:
                meta["cache_hit"] = False
                meta["digest"] = digest
            say("gpu2exe-driver: PCH built %s (%d bytes prefix)" % (cache_path, len(prefix_bytes)))
            return cache_path
    except OSError:
        pass
    finally:
        shutil.rmtree(attempt_dir, ignore_errors=True)
    detail = ""
    if publish_failed:
        detail = " publish failed"
    elif result is not None:
        detail = " rc=%s" % result["rc"]
        if result["timed_out"]:
            detail += " timeout"
        log_lines = [ln.strip() for ln in result.get("log", "").splitlines() if ln.strip()]
        if log_lines:
            detail += ": " + log_lines[-1][:200]
    say("gpu2exe-driver: PCH emit failed%s; using normal frontend path (%d bytes prefix)" % (detail, len(prefix_bytes)))
    return None


def read_prefix_bytes(path, limit, offset=0):
    try:
        with open(path, "rb") as f:
            if offset:
                f.seek(offset)
            return f.read(limit)
    except OSError:
        return None


def pch_group_eligible(files, plan):
    """Return [(idx, skip)] whose prefix matches and prelude is inert."""
    _anchor, idxs, offsets, prefix, _common = plan
    out = []
    for idx, skip in zip(idxs, offsets):
        if read_prefix_bytes(files[idx], len(prefix), skip) != prefix:
            continue
        if not pch_prelude_is_inert(files[idx], skip):
            continue
        out.append((idx, skip))
    return out


def run_front_tool(front_path, is_gpu, cmd, opts, env):
    if is_gpu:
        return run_gpu_tool(front_path, cmd, opts["front_timeout"], opts, env)
    return run_tool(cmd, opts["front_timeout"], env=env)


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
    if "pch:" in low:
        return "front_pch_error"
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


def gpu_vram_budget_error(low):
    return (
        "vram budget" in low
        or "vram limit" in low
        or "out of vram" in low
        or "vram exhausted" in low
        or "vram is exhausted" in low
        or "vram exceeded" in low
        or "exceeds vram" in low
        or "insufficient vram" in low
        or "not enough vram" in low
        or "vram allocation" in low
        or "gpu memory budget" in low
        or "gpu memory limit" in low
        or "out of gpu memory" in low
    )


def gpu_limit_error(low):
    if (
        "nested too deeply" in low
        or "function too large" in low
        or "too many " in low
        or "table full" in low
        or "table is full" in low
        or "out of memory for generated code" in low
        or "not enough room" in low
        or "source too large after preprocessing" in low
    ):
        return True
    return "table " in low and " is full" in low


def gpu_oom_error(low):
    return (
        "out of memory" in low
        or "not enough memory" in low
        or "cudaerrormemoryallocation" in low
        or "memory allocation failed" in low
    )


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
        if gpu_vram_budget_error(low):
            return "gpu2exe_vram_budget", log
        if gpu_limit_error(low):
            return "gpu2exe_limit", log
        if gpu_oom_error(low):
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


def _tool_layout():
    script_dir = pathlib.Path(__file__).resolve().parent
    layout = toolchain_paths.artifact_names()
    for manifest in (script_dir / "build-manifest.json", ROOT / "build" / "build-manifest.json"):
        if manifest.is_file():
            layout = toolchain_paths.layout_from_manifest(manifest)
            break
    return layout, script_dir


def _env_names_for(*suffixes):
    names = []
    for suffix in suffixes:
        for name in tool_env.env_names(suffix):
            if name not in names:
                names.append(name)
    return tuple(names)


def build_tools(opts):
    layout, script_dir = _tool_layout()
    exe_name = layout["tool"]
    front_cpu = layout["front_cpu"]
    front_gpu_name = layout["front"]
    gpu2exe = resolve_tool(
        opts.get("gpu2exe"),
        _env_names_for("EXE"),
        (str(script_dir / exe_name), "build/" + exe_name, exe_name),
        (exe_name, os.path.splitext(exe_name)[0]),
    )
    front = resolve_tool(
        opts.get("front"),
        _env_names_for("FRONT_CPU", "FRONT", "FRONT_EXE"),
        (str(script_dir / front_cpu), "build/" + front_cpu, front_cpu),
        (front_cpu, os.path.splitext(front_cpu)[0]),
    )
    front_gpu = resolve_tool(
        opts.get("front_gpu"),
        _env_names_for("FRONT_GPU", "GPU_FRONT_EXE", "GPU_FRONT"),
        (str(script_dir / front_gpu_name), "build/" + front_gpu_name, front_gpu_name),
        (front_gpu_name, os.path.splitext(front_gpu_name)[0]),
    )
    cl = resolve_tool(
        opts.get("cl"),
        _env_names_for("CL", "CL_EXE"),
        (),
        ("cl.exe", "cl"),
    )
    return {"gpu2exe": gpu2exe, "front": front, "front_gpu": front_gpu, "cl": cl}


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
    front_gpu_path = tools.get("front_gpu")
    normalized_flags = normalize_cl_flags(base_flags, opts["normalize_abi"])
    object_cache = ObjectCache(opts, tools, normalized_flags, env, show_includes)
    route_cache = NegativeRouteCache(opts, tools, normalized_flags, env, show_includes)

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
        "cache_hit": False,
        "ts": round(time.time(), 3),
    }

    def store_cached_object(pre_path=None, pre_summary=""):
        if not object_cache.enabled:
            return
        if not pre_path or not os.path.isfile(pre_path):
            return
        try:
            object_cache.store(
                source,
                kind,
                obj_abs,
                pre_path=pre_path,
                include_log=pre_summary,
            )
        except Exception:
            pass

    if object_cache.enabled:
        hit = None
        try:
            hit = object_cache.lookup(source, kind)
        except Exception:
            hit = None
        if hit and object_cache.restore(hit, obj_abs):
            elapsed = time.perf_counter() - total_start
            record = _obj_cache_hit_record({"record": record}, hit, elapsed, show_includes)
            if show_includes:
                for line in hit.get("include_notes") or []:
                    print(line, flush=True)
            append_record(resolve_state_file(opts), record)
            return True, "", 0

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
        o2_tmp_dir = None
        o2_pre_path = None
        o2_pre_summary = ""
        if object_cache.enabled:
            try:
                o2_tmp_root = opts.get("work_dir") or tempfile.gettempdir()
                os.makedirs(o2_tmp_root, exist_ok=True)
                o2_tmp_dir = tempfile.mkdtemp(prefix="gpu2exe_driver_", dir=o2_tmp_root)
                o2_pre_path = os.path.join(o2_tmp_dir, "tu.i")
                pre_cmd = (
                    tool_command(cl_path)
                    + ["/nologo", "/P", "/Fi" + o2_pre_path]
                    + normalized_flags
                )
                if show_includes:
                    pre_cmd.append("/showIncludes")
                pre_cmd.append(source)
                pre_result = run_tool(pre_cmd, opts["preprocess_timeout"], env=env)
                if pre_result["rc"] == 0 and os.path.isfile(o2_pre_path) and os.path.getsize(o2_pre_path) > 0:
                    o2_pre_summary = pre_result["log"]
            except OSError:
                pass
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
            store_cached_object(o2_pre_path, o2_pre_summary)
            if o2_tmp_dir:
                shutil.rmtree(o2_tmp_dir, ignore_errors=True)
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
        if o2_tmp_dir:
            shutil.rmtree(o2_tmp_dir, ignore_errors=True)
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
    if opts["fallback"] and cl_path is not None:
        cached_reason = route_cache.lookup(source, kind)
        if cached_reason:
            gpu_fail_reason = cached_reason
            record["route_cache_hit"] = True
    try:
        pre_path = os.path.join(tmp_dir, "tu.i")
        c_path = os.path.join(tmp_dir, "tu.c")
        bundle_path = os.path.join(tmp_dir, "tu.gxir")
        gpu_obj = os.path.join(tmp_dir, "tu.gpu.obj")

        need_preprocess = kind == "cpp" or (kind == "c" and (show_includes or object_cache.enabled))
        if not gpu_fail_reason and need_preprocess:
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

        if not gpu_fail_reason and kind == "cpp" and opts.get("max_gpu_preprocessed_bytes"):
            try:
                pre_bytes = os.path.getsize(pre_path)
            except OSError:
                pre_bytes = 0
            if pre_bytes > opts["max_gpu_preprocessed_bytes"]:
                gpu_fail_reason = "preprocessed_too_large"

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
            route_override = ""
            use_gpu_front = bool(opts.get("gpu_front") and front_gpu_path)

            def run_cpu_c_front(fallback_reason, fallback_log):
                nonlocal gpu_fail_reason, gpu_fail_log, front_seconds, gpu2exe_seconds, route_override
                if front_path is None:
                    gpu_fail_reason = fallback_reason
                    gpu_fail_log = fallback_log or "front.cpu.exe not found"
                    return False
                cmd = front_c_command(front_path, False, pre_path, c_path)
                r = run_tool(cmd, opts["front_timeout"], env=env)
                front_seconds += r["seconds"]
                c_ok = os.path.isfile(c_path) and os.path.getsize(c_path) > 0
                if r["timed_out"] or r["rc"] != 0 or not c_ok:
                    gpu_fail_reason = classify_front_failure(r, c_path)
                    gpu_fail_log = r["log"]
                    return False
                if opts.get("max_gpu_c_bytes") and os.path.getsize(c_path) > opts["max_gpu_c_bytes"]:
                    gpu_fail_reason = "front_c_too_large"
                    gpu_fail_log = ""
                    return False
                if gpu_path is None:
                    gpu_fail_reason = "gpu2exe_missing"
                    gpu_fail_log = "%s not found" % toolchain_paths.exe_name()
                    return False
                cmd = tool_command(gpu_path) + ["-c", c_path, "-o", gpu_obj]
                r = run_gpu_tool(gpu_path, cmd, opts["gpu_timeout"], opts, env)
                gpu2exe_seconds += r["seconds"]
                reason, log = classify_gpu_failure(r, gpu_obj)
                if reason:
                    gpu_fail_reason = reason
                    gpu_fail_log = log
                    return False
                gpu_fail_reason = ""
                gpu_fail_log = ""
                route_override = "gpu_cpp"
                return True

            if not use_gpu_front and front_path is None:
                gpu_fail_reason = "front_missing"
                gpu_fail_log = "front.cpu.exe not found"
            elif opts["direct_ir"]:
                ir_front = front_gpu_path if use_gpu_front else front_path
                cmd = front_ir_command(ir_front, use_gpu_front, bundle_path, pre_path)
                result = run_front_tool(ir_front, use_gpu_front, cmd, opts, env)
                front_seconds += result["seconds"]
                bundle_ok = os.path.isfile(bundle_path) and os.path.getsize(bundle_path) > 0
                if result["timed_out"] or result["rc"] != 0 or not bundle_ok:
                    reason = classify_front_failure(result, bundle_path, direct_ir=True)
                    log = result["log"]
                    if use_gpu_front:
                        record["front_fallback"] = reason
                        run_cpu_c_front(reason, log)
                    else:
                        gpu_fail_reason = reason
                        gpu_fail_log = log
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
                    gpu2exe_seconds += result["seconds"]
                    reason, log = classify_gpu_failure(result, gpu_obj)
                    if reason:
                        if use_gpu_front:
                            record["front_fallback"] = reason
                            run_cpu_c_front(reason, log)
                        else:
                            gpu_fail_reason = reason
                            gpu_fail_log = log
                    else:
                        ok_obj, empty_reason, _ = coff_check(gpu_obj)
                        if not ok_obj:
                            empty_reason = empty_reason or "empty_object"
                            if use_gpu_front:
                                record["front_fallback"] = empty_reason
                                run_cpu_c_front(empty_reason, "")
                            else:
                                gpu_fail_reason = empty_reason
                        else:
                            route_override = "gpu_direct_ir"
            elif use_gpu_front:
                cmd = front_c_command(front_gpu_path, True, pre_path, c_path)
                result = run_front_tool(front_gpu_path, True, cmd, opts, env)
                front_seconds += result["seconds"]
                c_ok = os.path.isfile(c_path) and os.path.getsize(c_path) > 0
                if result["timed_out"] or result["rc"] != 0 or not c_ok:
                    reason = classify_front_failure(result, c_path)
                    record["front_fallback"] = reason
                    run_cpu_c_front(reason, result["log"])
                elif opts.get("max_gpu_c_bytes") and os.path.getsize(c_path) > opts["max_gpu_c_bytes"]:
                    gpu_fail_reason = "front_c_too_large"
                    gpu_fail_log = ""
                elif gpu_path is None:
                    gpu_fail_reason = "gpu2exe_missing"
                    gpu_fail_log = "%s not found" % toolchain_paths.exe_name()
                else:
                    cmd = tool_command(gpu_path) + ["-c", c_path, "-o", gpu_obj]
                    result = run_gpu_tool(gpu_path, cmd, opts["gpu_timeout"], opts, env)
                    gpu2exe_seconds += result["seconds"]
                    reason, log = classify_gpu_failure(result, gpu_obj)
                    if reason:
                        record["front_fallback"] = reason
                        run_cpu_c_front(reason, log)
            else:
                cmd = front_c_command(front_path, False, pre_path, c_path)
                result = run_tool(cmd, opts["front_timeout"], env=env)
                front_seconds += result["seconds"]
                c_ok = os.path.isfile(c_path) and os.path.getsize(c_path) > 0
                if result["timed_out"] or result["rc"] != 0 or not c_ok:
                    gpu_fail_reason = classify_front_failure(result, c_path)
                    gpu_fail_log = result["log"]
                elif opts.get("max_gpu_c_bytes") and os.path.getsize(c_path) > opts["max_gpu_c_bytes"]:
                    gpu_fail_reason = "front_c_too_large"
                elif gpu_path is None:
                    gpu_fail_reason = "gpu2exe_missing"
                    gpu_fail_log = "%s not found" % toolchain_paths.exe_name()
                else:
                    cmd = tool_command(gpu_path) + ["-c", c_path, "-o", gpu_obj]
                    result = run_gpu_tool(gpu_path, cmd, opts["gpu_timeout"], opts, env)
                    gpu2exe_seconds += result["seconds"]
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
                elif route_override:
                    route = route_override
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
                store_cached_object(pre_path, pre_summary)
                append_record(resolve_state_file(opts), record)
                return True, "", 0
            gpu_fail_reason = "empty_object"

        # GPU path failed. Either fail loudly or fall back to cl /c.
        gpu_total = round(preprocess_seconds + front_seconds + gpu2exe_seconds, 3)
        if gpu_fail_log:
            record["gpu_fail_log"] = gpu_fail_log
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
            route_cache.record(source, kind, gpu_fail_reason or "gpu2exe_failed")
            store_cached_object(pre_path, pre_summary)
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


def available_memory_mb():
    """Available physical and commit memory (the smaller), in MiB."""
    if os.name == "nt":
        try:
            import ctypes

            class _MemoryStatusEx(ctypes.Structure):
                _fields_ = [
                    ("dwLength", ctypes.c_ulong),
                    ("dwMemoryLoad", ctypes.c_ulong),
                    ("ullTotalPhys", ctypes.c_ulonglong),
                    ("ullAvailPhys", ctypes.c_ulonglong),
                    ("ullTotalPageFile", ctypes.c_ulonglong),
                    ("ullAvailPageFile", ctypes.c_ulonglong),
                    ("ullTotalVirtual", ctypes.c_ulonglong),
                    ("ullAvailVirtual", ctypes.c_ulonglong),
                    ("ullAvailExtendedVirtual", ctypes.c_ulonglong),
                ]

            status = _MemoryStatusEx()
            status.dwLength = ctypes.sizeof(_MemoryStatusEx)
            if ctypes.windll.kernel32.GlobalMemoryStatusEx(ctypes.byref(status)):
                return int(min(status.ullAvailPhys, status.ullAvailPageFile) // (1024 * 1024))
        except Exception:
            pass
    try:
        import psutil  # type: ignore

        return int(psutil.virtual_memory().available // (1024 * 1024))
    except Exception:
        return None


MEM_BUDGET_FRACTION = 0.70
MEM_BUDGET_CUSHION_MB = 512
MEM_BUDGET_MIN_MB = 128
GPU_WORK_RESERVE_MB = 512
MEM_PRESSURE_REASONS = ("front_oom", "front_crash", "gpu2exe_oom")
MEM_BACKOFF_MAX_WAIT_S = 30.0
PCH_EMIT_LOW_HEADROOM_MB = 6144
PCH_EMIT_LOW_HEADROOM_LIMIT = 2


def _parse_mem_budget_mb(env):
    raw = tool_env.raw_env("MEM_BUDGET_MB", env)
    if raw is None:
        return None
    text = str(raw).strip()
    if not text:
        return None
    try:
        value = float(text)
    except ValueError:
        return None
    if value <= 0:
        return None
    return max(MEM_BUDGET_MIN_MB, int(value))


def _driver_gpu_stem(path):
    p = str(path).replace("\\", "/")
    start = p.rfind("/") + 1
    dot = p.rfind(".")
    if dot > start:
        return p[start:dot]
    return p[start:]


def _safe_file_size(path):
    try:
        return int(os.path.getsize(path))
    except (OSError, TypeError, ValueError):
        return 0


def compile_many_parallel(sources, cl_info, opts, tools, env):
    """Compile several sources from one cl invocation with parallel CPU work and GPU batch waves."""
    from concurrent.futures import ThreadPoolExecutor

    jobs = max(1, int(opts.get("jobs", 1)))
    batch_limit = max(1, int(opts.get("gpu_batch_size", 64)))
    from_ir_batch_max = max(0, int(opts.get("from_ir_batch_max", 8)))
    from_ir_batch_wait_ms = max(0, int(opts.get("from_ir_batch_wait_ms", 0)))
    state_file = resolve_state_file(opts)
    tmp_root = opts.get("work_dir") or tempfile.gettempdir()
    os.makedirs(tmp_root, exist_ok=True)
    batch_root = tempfile.mkdtemp(prefix="gpu2exe_driver_batch_", dir=tmp_root)

    def ensure_item_paths(item):
        if item.get("tmp_dir"):
            return item["tmp_dir"], item["pre"], item["c"], item["bundle"], item["gpu_obj"]
        tmp_dir = tempfile.mkdtemp(prefix="gpu2exe_driver_", dir=tmp_root)
        stem = "tu_%04d" % item["idx"]
        pre_path = os.path.join(tmp_dir, stem + ".i")
        c_path = os.path.join(tmp_dir, stem + ".c")
        bundle_path = os.path.join(tmp_dir, stem + ".gxir")
        gpu_obj = os.path.join(tmp_dir, stem + ".gpu.obj")
        item.update({
            "tmp_dir": tmp_dir, "pre": pre_path, "c": c_path,
            "bundle": bundle_path, "gpu_obj": gpu_obj,
            "preprocess_seconds": 0.0, "front_seconds": 0.0,
            "pre_summary": "",
        })
        return tmp_dir, pre_path, c_path, bundle_path, gpu_obj
    normalized_flags = normalize_cl_flags(cl_info["flags"], opts["normalize_abi"])
    base_flags = list(cl_info["flags"])
    show_includes = cl_info["show_includes"]
    cl_path = tools["cl"]
    gpu_path = tools["gpu2exe"]
    front_path = tools["front"]
    front_gpu_path = tools.get("front_gpu")
    object_cache = ObjectCache(opts, tools, normalized_flags, env, show_includes)
    route_cache = NegativeRouteCache(opts, tools, normalized_flags, env, show_includes)

    cond = threading.Condition()
    state = {"cpu": 0, "gpu": 0, "stop": False}
    gpu_queue = deque()
    print_lock = threading.Lock()
    overall_rc = [0]
    seq = [0]
    batch_dirs = []
    profile_enabled = tool_env.get_bool("DRIVER_PROFILE", env)
    profile_start = time.perf_counter()

    def mem_profile(message):
        if not profile_enabled:
            return
        with print_lock:
            sys.stderr.write("gpu2exe-driver-profile: t=%.4f %s\n" % (
                time.perf_counter() - profile_start, message))
            sys.stderr.flush()

    mem_cond = threading.Condition()
    mem_reserved = [0]
    mem_override_mb = _parse_mem_budget_mb(env)
    avail_start_mb = available_memory_mb()
    mem_stats = {
        "acquires": 0, "waits": 0, "timeouts": 0,
        "backoffs": 0, "backoff_timeouts": 0, "peak": 0,
    }

    def current_mem_limit_mb():
        if mem_override_mb is not None:
            return max(MEM_BUDGET_MIN_MB, int(mem_override_mb))
        avail = available_memory_mb()
        if avail is None:
            return None
        return max(512, int(avail * MEM_BUDGET_FRACTION) - MEM_BUDGET_CUSHION_MB)

    if mem_override_mb is not None:
        mem_budget = max(MEM_BUDGET_MIN_MB, int(mem_override_mb))
    elif avail_start_mb is None:
        mem_budget = None
    else:
        mem_budget = max(
            512, int(avail_start_mb * MEM_BUDGET_FRACTION) - MEM_BUDGET_CUSHION_MB)
    mem_profile(
        "mem_budget avail_mb=%s budget_mb=%s override_mb=%s fraction=%.2f cushion_mb=%d"
        % (
            "none" if avail_start_mb is None else str(avail_start_mb),
            "none" if mem_budget is None else str(mem_budget),
            "none" if mem_override_mb is None else str(mem_override_mb),
            MEM_BUDGET_FRACTION,
            MEM_BUDGET_CUSHION_MB,
        )
    )

    def memory_pressure_reason(reason):
        return reason in MEM_PRESSURE_REASONS

    @contextlib.contextmanager
    def memory_slot(mb, max_wait=60.0):
        start = time.perf_counter()
        deadline = start + max_wait
        got = False
        clamped = 0
        waited = False
        limit = current_mem_limit_mb()
        reserved_after = 0
        with mem_cond:
            while True:
                limit = current_mem_limit_mb()
                if limit is None:
                    got = True
                    clamped = 0
                    break
                clamped = max(MEM_BUDGET_MIN_MB, min(int(mb), limit))
                if mem_reserved[0] + clamped <= limit:
                    mem_reserved[0] += clamped
                    got = True
                    if mem_reserved[0] > mem_stats["peak"]:
                        mem_stats["peak"] = mem_reserved[0]
                    mem_stats["acquires"] += 1
                    reserved_after = mem_reserved[0]
                    break
                waited = True
                if time.perf_counter() >= deadline:
                    mem_stats["timeouts"] += 1
                    reserved_after = mem_reserved[0]
                    break
                mem_cond.wait(0.1)
        elapsed = time.perf_counter() - start
        if waited:
            mem_stats["waits"] += 1
        if got and clamped > 0:
            mem_profile(
                "mem_slot event=acquire mb=%d reserved=%d limit=%s wait_s=%.3f"
                % (clamped, reserved_after, "none" if limit is None else str(limit), elapsed)
            )
        elif waited:
            mem_profile(
                "mem_slot event=timeout mb=%d reserved=%d limit=%s wait_s=%.3f"
                % (clamped, reserved_after, "none" if limit is None else str(limit), elapsed)
            )
        try:
            yield
        finally:
            if got and clamped > 0:
                with mem_cond:
                    mem_reserved[0] -= clamped
                    remaining = mem_reserved[0]
                    mem_cond.notify_all()
                mem_profile("mem_slot event=release mb=%d reserved=%d" % (clamped, remaining))

    def wait_for_memory_headroom(mb, context, max_wait=MEM_BACKOFF_MAX_WAIT_S):
        start = time.perf_counter()
        deadline = start + max_wait
        timed_out = False
        waited = False
        reserved_now = 0
        limit_now = None
        with mem_cond:
            while True:
                limit_now = current_mem_limit_mb()
                if limit_now is None:
                    break
                need = max(MEM_BUDGET_MIN_MB, min(int(mb), limit_now))
                reserved_now = mem_reserved[0]
                if reserved_now + need <= limit_now:
                    break
                waited = True
                if time.perf_counter() >= deadline:
                    timed_out = True
                    break
                mem_cond.wait(0.05)
        elapsed = time.perf_counter() - start
        mem_stats["backoffs"] += 1
        if timed_out:
            mem_stats["backoff_timeouts"] += 1
        mem_profile(
            "mem_backoff context=%s mb=%d wait_s=%.3f waited=%d timed_out=%d reserved=%d limit=%s"
            % (
                context,
                int(mb),
                elapsed,
                int(waited),
                int(timed_out),
                reserved_now,
                "none" if limit_now is None else str(limit_now),
            )
        )
        return elapsed

    def lock_print(message, stream=None):
        with print_lock:
            print(message, file=stream or sys.stderr, flush=True)

    def set_failure(rc):
        if rc and not overall_rc[0]:
            overall_rc[0] = rc

    def make_cpu_wrapper(fn, fn_args):
        def wrapped():
            try:
                fn(*fn_args)
            except Exception:
                traceback.print_exc()
            finally:
                with cond:
                    state["cpu"] -= 1
                    cond.notify_all()

        return wrapped

    def submit_cpu(fn, *fn_args):
        with cond:
            state["cpu"] += 1

        try:
            pool.submit(make_cpu_wrapper(fn, fn_args))
        except Exception:
            with cond:
                state["cpu"] -= 1
                cond.notify_all()
            raise

    def submit_gpu(item):
        item["_gpu_done"] = False
        if opts.get("work_steal"):
            item["tu_bytes"] = max(
                [int(item.get("source_bytes") or 0)]
                + [
                    _safe_file_size(item.get(key))
                    for key in ("pre", "c", "bundle")
                    if item.get(key)
                ]
            )
            if (
                not item.get("steal_retry")
                and cl_path is not None
                and not opts.get("direct_ir")
                and item["tu_bytes"] >= int(opts.get("steal_min_bytes", 0))
            ):
                item["stealable"] = True
            else:
                item["stealable"] = False
        with cond:
            state["gpu"] += 1
            gpu_queue.append(item)
            cond.notify_all()

    def finish_gpu_only(item=None):
        if item is not None:
            item["_gpu_done"] = True
        with cond:
            state["gpu"] -= 1
            cond.notify_all()

    def cleanup_item(item):
        tmp = item.get("tmp_dir")
        if not tmp:
            return
        if opts.get("keep_temp"):
            lock_print("gpu2exe-driver: kept temp dir %s" % tmp)
        else:
            shutil.rmtree(tmp, ignore_errors=True)

    def prepare_obj(obj_abs):
        try:
            os.makedirs(os.path.dirname(obj_abs) or ".", exist_ok=True)
        except OSError:
            pass
        try:
            os.unlink(obj_abs)
        except OSError:
            pass

    def make_base_record(idx, source, obj, kind):
        obj_abs = os.path.abspath(obj)
        tu_display = display_tu(source)
        return {
            "key": os.path.normcase(obj_abs),
            "tu": tu_display,
            "kind": kind,
            "obj": display_tu(obj),
            "cache_hit": False,
            "ts": round(time.time(), 3),
        }

    def cache_store_item(item):
        if object_cache is None or item["record"].get("cache_hit"):
            return
        pre_path = item.get("pre")
        if not pre_path or not os.path.isfile(pre_path):
            return
        try:
            object_cache.store(
                item["source"],
                item["kind"],
                item["obj_abs"],
                pre_path=pre_path,
                pch_digest=item.get("pch_digest", ""),
                include_log=item.get("pre_summary", ""),
            )
        except Exception:
            if opts.get("verbose"):
                lock_print("gpu2exe-driver: object cache store failed for %s" % item["tu_display"])

    def pch_record_fields(item):
        if "pch_path" not in item and "pch_used" not in item:
            return {}
        out = {"pch_used": bool(item.get("pch_used"))}
        if item.get("pch_path"):
            out["pch_prefix_len"] = item.get("pch_prefix_len", 0)
            out["pch_cache_hit"] = bool(item.get("pch_cache_hit"))
            if item.get("pch_anchor"):
                out["pch_anchor"] = item["pch_anchor"]
        return out

    def run_fallback_and_finalize(item, reason, log, gpu2exe_seconds):
        record = item["record"]
        record.update(pch_record_fields(item))
        if log:
            record["gpu_fail_log"] = log
        if item.get("route_cache_hit"):
            record["route_cache_hit"] = True
        source = item["source"]
        obj_abs = item["obj_abs"]
        started = item["started"]
        pre_s = item.get("preprocess_seconds", 0.0)
        front_s = item.get("front_seconds", 0.0)
        gpu_s = item.get("gpu2exe_seconds", 0.0) + gpu2exe_seconds
        gpu_total = round(pre_s + front_s + gpu_s, 3)
        reason = reason or "gpu2exe_failed"
        if not opts["fallback"]:
            if log:
                with print_lock:
                    sys.stderr.write(log)
                    if not log.endswith("\n"):
                        sys.stderr.write("\n")
                    sys.stderr.flush()
            elapsed = round(time.perf_counter() - started, 3)
            record.update({
                "route": "failed",
                "status": "COMPILE_FAIL",
                "reason": reason,
                "seconds": {
                    "total": elapsed, "gpu": gpu_total,
                    "preprocess": round(pre_s, 3), "front": round(front_s, 3),
                    "gpu2exe": round(gpu_s, 3), "cl": 0.0,
                },
            })
            append_record(state_file, record)
            lock_print("gpu2exe-driver: %s: GPU compile failed (%s); fallback disabled"
                       % (item["tu_display"], reason))
            set_failure(1)
            cleanup_item(item)
            return
        if cl_path is None:
            elapsed = round(time.perf_counter() - started, 3)
            record.update({
                "route": "failed", "status": "COMPILE_FAIL", "reason": reason,
                "seconds": {"total": elapsed, "gpu": gpu_total, "cl": 0.0},
            })
            append_record(state_file, record)
            lock_print("gpu2exe-driver: %s: GPU path failed (%s) and cl.exe was not found for fallback"
                       % (item["tu_display"], reason))
            set_failure(1)
            cleanup_item(item)
            return
        if memory_pressure_reason(reason):
            wait_for_memory_headroom(500, "cl_fallback")
        prepare_obj(obj_abs)
        cmd = tool_command(cl_path) + ["/nologo", "/c"] + normalized_flags
        if show_includes:
            cmd.append("/showIncludes")
        cmd += ["/Fo" + obj_abs, source]
        with memory_slot(500):
            result = run_tool(cmd, opts["cl_timeout"], env=env)
        with print_lock:
            forward_cl_output(result)
        ok, _, _ = coff_check(obj_abs)
        elapsed = round(time.perf_counter() - started, 3)
        cl_seconds = round(result["seconds"], 3)
        if result["rc"] == 0 and ok:
            record.update({
                "route": "msvc_fallback", "status": "MSVC_FALLBACK", "reason": reason,
                "seconds": {
                    "total": elapsed, "gpu": gpu_total,
                    "preprocess": round(pre_s, 3), "front": round(front_s, 3),
                    "gpu2exe": round(gpu_s, 3), "cl": cl_seconds,
                },
            })
            route_cache.record(source, item.get("kind"), reason)
            cache_store_item(item)
            append_record(state_file, record)
            cleanup_item(item)
            return
        cl_reason = "cl_timeout" if result["timed_out"] else "cl_failed"
        if result["rc"] == 0 and not ok:
            cl_reason = "cl_bad_object"
        record.update({
            "route": "failed", "status": "COMPILE_FAIL", "reason": reason,
            "seconds": {
                "total": elapsed, "gpu": gpu_total,
                "preprocess": round(pre_s, 3), "front": round(front_s, 3),
                "gpu2exe": round(gpu_s, 3), "cl": cl_seconds,
            },
            "cl_reason": cl_reason,
        })
        append_record(state_file, record)
        lock_print("gpu2exe-driver: %s: compile failed after GPU fallback (%s; cl %s)"
                   % (item["tu_display"], reason, cl_reason))
        set_failure(result["rc"] if result["rc"] else 1)
        cleanup_item(item)

    def finalize_gpu_success(item, out_path, gpu2exe_seconds):
        record = item["record"]
        record.update(pch_record_fields(item))
        obj_abs = item["obj_abs"]
        try:
            os.replace(out_path, obj_abs)
        except OSError:
            shutil.copyfile(out_path, obj_abs)
        if show_includes and item.get("pre_summary"):
            with print_lock:
                emit_show_includes(item["pre_summary"])
        if item["kind"] == "c":
            route = "gpu_c"
        elif item.get("route_hint"):
            route = item["route_hint"]
        elif opts["direct_ir"]:
            route = "gpu_direct_ir"
        else:
            route = "gpu_cpp"
        elapsed = round(time.perf_counter() - item["started"], 3)
        pre_s = item.get("preprocess_seconds", 0.0)
        front_s = item.get("front_seconds", 0.0)
        gpu_s = item.get("gpu2exe_seconds", 0.0) + gpu2exe_seconds
        gpu_total = round(pre_s + front_s + gpu_s, 3)
        record.update({
            "route": route, "status": "GPU_PASS", "reason": "pass",
            "seconds": {
                "total": elapsed, "gpu": gpu_total,
                "preprocess": round(pre_s, 3), "front": round(front_s, 3),
                "gpu2exe": round(gpu_s, 3), "cl": 0.0,
            },
        })
        cache_store_item(item)
        append_record(state_file, record)
        cleanup_item(item)

    def compile_o2_task(item):
        record = item["record"]
        obj_abs = item["obj_abs"]
        source = item["source"]
        started = item["started"]
        if cl_path is None:
            message = "gpu2exe-driver: cl.exe not found for CPU_O2_TUS %s" % item["tu_display"]
            lock_print(message)
            record.update({
                "route": "failed", "status": "COMPILE_FAIL", "reason": "cl_missing",
                "seconds": {"total": round(time.perf_counter() - started, 3)},
            })
            append_record(state_file, record)
            set_failure(1)
            return
        if object_cache.enabled:
            try:
                _tmp_dir, pre_path, _c_path, _bundle, _gpu_obj = ensure_item_paths(item)
                pre_cmd = tool_command(cl_path) + ["/nologo", "/P", "/Fi" + pre_path] + normalized_flags
                if show_includes:
                    pre_cmd.append("/showIncludes")
                pre_cmd.append(source)
                with memory_slot(300):
                    pre_result = run_tool(pre_cmd, opts["preprocess_timeout"], env=env)
                item["preprocess_seconds"] = pre_result["seconds"]
                if pre_result["rc"] == 0 and os.path.isfile(pre_path) and os.path.getsize(pre_path) > 0:
                    item["pre_summary"] = pre_result["log"]
            except OSError:
                pass
        flags = force_o2(normalized_flags)
        cmd = tool_command(cl_path) + ["/nologo", "/c"] + flags
        if show_includes:
            cmd.append("/showIncludes")
        cmd += ["/Fo" + obj_abs, source]
        with memory_slot(500):
            result = run_tool(cmd, opts["cl_timeout"], env=env)
        with print_lock:
            forward_cl_output(result)
        ok, _, _ = coff_check(obj_abs)
        elapsed = round(time.perf_counter() - started, 3)
        if result["rc"] == 0 and ok:
            record.update({
                "route": "cpu_o2", "status": "CPU_O2", "reason": "cpu_o2_list",
                "seconds": {"total": elapsed, "cl": round(result["seconds"], 3)},
            })
            cache_store_item(item)
            cleanup_item(item)
            append_record(state_file, record)
            return
        reason = "cl_timeout" if result["timed_out"] else "cl_failed"
        if result["rc"] == 0 and not ok:
            reason = "cl_bad_object"
        record.update({
            "route": "failed", "status": "COMPILE_FAIL", "reason": reason,
            "seconds": {"total": elapsed, "cl": round(result["seconds"], 3)},
        })
        cleanup_item(item)
        append_record(state_file, record)
        lock_print("gpu2exe-driver: %s: CPU_O2 compile failed (%s)"
                   % (item["tu_display"], reason))
        set_failure(result["rc"] if result["rc"] else 1)

    def run_cpu_c_front_worker(item, fallback_reason, fallback_log):
        pre_path = item["pre"]
        c_path = item["c"]
        record = item["record"]
        if front_path is None:
            run_fallback_and_finalize(item, fallback_reason,
                                      fallback_log or "front.cpu.exe not found",
                                      item.get("gpu2exe_seconds", 0.0))
            return
        cmd = front_c_command(front_path, False, pre_path, c_path)
        try:
            pre_mb = max(0.1, os.path.getsize(pre_path) / (1024 * 1024))
        except OSError:
            pre_mb = 4.0
        with memory_slot(max(300, int(pre_mb * 110))):
            result = run_tool(cmd, opts["front_timeout"], env=env)
        item["front_seconds"] = item.get("front_seconds", 0.0) + result["seconds"]
        c_ok = os.path.isfile(c_path) and os.path.getsize(c_path) > 0
        if result["timed_out"] or result["rc"] != 0 or not c_ok:
            run_fallback_and_finalize(item, classify_front_failure(result, c_path),
                                      result["log"], item.get("gpu2exe_seconds", 0.0))
            return
        if opts.get("max_gpu_c_bytes") and os.path.getsize(c_path) > opts["max_gpu_c_bytes"]:
            run_fallback_and_finalize(item, "front_c_too_large", "",
                                      item.get("gpu2exe_seconds", 0.0))
            return
        if gpu_path is None:
            run_fallback_and_finalize(item, "gpu2exe_missing",
                                      "%s not found" % toolchain_paths.exe_name(),
                                      item.get("gpu2exe_seconds", 0.0))
            return
        item["mode"] = "cpp"
        item["gpu_src"] = c_path
        item["extra_flags"] = tuple()
        item["route_hint"] = "gpu_cpp"
        try:
            c_size = os.path.getsize(c_path)
        except OSError:
            c_size = 0
        item["batchable"] = c_size <= 65536
        submit_gpu(item)

    def requeue_gpu_after_steal(item):
        item["steal_retry"] = True
        item["stealable"] = False
        with cond:
            state["gpu"] += 1
            gpu_queue.append(item)
            cond.notify_all()

    def compile_steal_task(item):
        record = item["record"]
        obj_abs = item["obj_abs"]
        source = item["source"]
        started = item["started"]
        pre_s = item.get("preprocess_seconds", 0.0)
        front_s = item.get("front_seconds", 0.0)
        gpu_s = item.get("gpu2exe_seconds", 0.0)
        gpu_total = round(pre_s + front_s + gpu_s, 3)
        if cl_path is None:
            if gpu_path is not None and not item.get("steal_retry"):
                requeue_gpu_after_steal(item)
                return
            message = "gpu2exe-driver: cl.exe not found for stolen TU %s" % item["tu_display"]
            lock_print(message)
            record.update({
                "route": "failed", "status": "COMPILE_FAIL", "reason": "cl_missing",
                "seconds": {"total": round(time.perf_counter() - started, 3), "cl": 0.0},
            })
            append_record(state_file, record)
            set_failure(1)
            cleanup_item(item)
            return
        prepare_obj(obj_abs)
        cmd = tool_command(cl_path) + ["/nologo", "/c"] + normalized_flags
        if show_includes:
            cmd.append("/showIncludes")
        cmd += ["/Fo" + obj_abs, source]
        with memory_slot(500):
            result = run_tool(cmd, opts["cl_timeout"], env=env)
        with print_lock:
            forward_cl_output(result)
        ok, _, _ = coff_check(obj_abs)
        elapsed = round(time.perf_counter() - started, 3)
        cl_seconds = round(result["seconds"], 3)
        if result["rc"] == 0 and ok:
            record.update({
                "route": "cpu_steal", "status": "CPU_STEAL", "reason": "work_steal",
                "tu_bytes": item.get("tu_bytes", 0),
                "seconds": {
                    "total": elapsed, "gpu": gpu_total,
                    "preprocess": round(pre_s, 3), "front": round(front_s, 3),
                    "gpu2exe": round(gpu_s, 3), "cl": cl_seconds,
                },
            })
            cache_store_item(item)
            append_record(state_file, record)
            cleanup_item(item)
            return
        cl_reason = "cl_timeout" if result["timed_out"] else "cl_failed"
        if result["rc"] == 0 and not ok:
            cl_reason = "cl_bad_object"
        if gpu_path is not None and not item.get("steal_retry"):
            requeue_gpu_after_steal(item)
            return
        record.update({
            "route": "failed", "status": "COMPILE_FAIL", "reason": cl_reason,
            "tu_bytes": item.get("tu_bytes", 0),
            "seconds": {
                "total": elapsed, "gpu": gpu_total,
                "preprocess": round(pre_s, 3), "front": round(front_s, 3),
                "gpu2exe": round(gpu_s, 3), "cl": cl_seconds,
            },
            "cl_reason": cl_reason,
        })
        append_record(state_file, record)
        lock_print("gpu2exe-driver: %s: work-steal CPU compile failed (%s)"
                   % (item["tu_display"], cl_reason))
        set_failure(result["rc"] if result["rc"] else 1)
        cleanup_item(item)

    def preprocess_front_task(item):
        kind = item["kind"]
        source = item["source"]
        record = item["record"]
        started = item["started"]
        cached_reason = item.get("route_cache_reason") or ""
        if cached_reason:
            item["route_cache_hit"] = True
            run_fallback_and_finalize(item, cached_reason, "", 0.0)
            return
        tmp_dir, pre_path, c_path, bundle_path, gpu_obj = ensure_item_paths(item)
        item["started"] = started
        gpu_fail_reason = ""
        gpu_fail_log = ""
        need_preprocess = kind == "cpp" or (kind == "c" and (show_includes or object_cache.enabled))
        if item.get("preprocess_done"):
            gpu_fail_reason = item.get("pre_fail_reason", "")
            gpu_fail_log = item.get("pre_fail_log", "")
        elif need_preprocess:
            if cl_path is None:
                gpu_fail_reason = "preprocess_cl_missing"
                gpu_fail_log = "cl.exe not found for preprocessing"
            else:
                cmd = (tool_command(cl_path) + ["/nologo", "/P", "/Fi" + pre_path]
                       + normalized_flags)
                if show_includes:
                    cmd.append("/showIncludes")
                cmd.append(source)
                with memory_slot(300):
                    result = run_tool(cmd, opts["preprocess_timeout"], env=env)
                item["preprocess_seconds"] = result["seconds"]
                pre_exists = os.path.isfile(pre_path) and os.path.getsize(pre_path) > 0
                if result["timed_out"]:
                    gpu_fail_reason = "preprocess_timeout"
                    gpu_fail_log = result["log"]
                elif result["rc"] != 0 or not pre_exists:
                    gpu_fail_reason = "preprocess_fail"
                    gpu_fail_log = result["log"]
                else:
                    item["pre_summary"] = result["log"]
        if not gpu_fail_reason and kind == "cpp" and opts.get("max_gpu_preprocessed_bytes"):
            try:
                pre_bytes = os.path.getsize(pre_path)
            except OSError:
                pre_bytes = 0
            if pre_bytes > opts["max_gpu_preprocessed_bytes"]:
                gpu_fail_reason = "preprocessed_too_large"
        if not gpu_fail_reason and kind == "c":
            item["mode"] = "c"
            item["gpu_src"] = source
            item["extra_flags"] = tuple(translate_gpu_c_flags(base_flags))
            if gpu_path is None:
                run_fallback_and_finalize(
                    item, "gpu2exe_missing", "%s not found" % toolchain_paths.exe_name(),
                    round(item.get("preprocess_seconds", 0.0), 3))
                return
            submit_gpu(item)
            return
        if not gpu_fail_reason and kind == "cpp":
            use_gpu_front = bool(opts.get("gpu_front") and front_gpu_path)
            try:
                pre_mb = max(0.1, os.path.getsize(pre_path) / (1024 * 1024))
            except OSError:
                pre_mb = 4.0
            front_reserve = max(300, int(pre_mb * 110))
            if not use_gpu_front and front_path is None:
                gpu_fail_reason = "front_missing"
                gpu_fail_log = "front.cpu.exe not found"
            elif opts["direct_ir"]:
                ir_front = front_gpu_path if use_gpu_front else front_path
                pch_path = item.get("pch_path") if not use_gpu_front else None
                used_pch = bool(pch_path)
                cmd = front_ir_command(ir_front, use_gpu_front, bundle_path, pre_path, pch_path)
                with memory_slot(front_reserve):
                    result = run_front_tool(ir_front, use_gpu_front, cmd, opts, env)
                item["front_seconds"] = item.get("front_seconds", 0.0) + result["seconds"]
                bundle_ok = os.path.isfile(bundle_path) and os.path.getsize(bundle_path) > 0
                if pch_path and (result["timed_out"] or result["rc"] != 0 or not bundle_ok):
                    used_pch = False
                    pch_reason = classify_front_failure(result, bundle_path, direct_ir=True)
                    record["pch_fallback"] = pch_reason
                    try:
                        os.unlink(bundle_path)
                    except OSError:
                        pass
                    if memory_pressure_reason(pch_reason):
                        wait_for_memory_headroom(front_reserve, "pch_retry")
                    cmd = front_ir_command(ir_front, use_gpu_front, bundle_path, pre_path, None)
                    with memory_slot(front_reserve):
                        result = run_front_tool(ir_front, use_gpu_front, cmd, opts, env)
                    item["front_seconds"] += result["seconds"]
                    bundle_ok = os.path.isfile(bundle_path) and os.path.getsize(bundle_path) > 0
                if used_pch and not (result["timed_out"] or result["rc"] != 0 or not bundle_ok):
                    item["pch_used"] = True
                if result["timed_out"] or result["rc"] != 0 or not bundle_ok:
                    reason = classify_front_failure(result, bundle_path, direct_ir=True)
                    if use_gpu_front:
                        record["front_fallback"] = reason
                        run_cpu_c_front_worker(item, reason, result["log"])
                        return
                    gpu_fail_reason = reason
                    gpu_fail_log = result["log"]
                elif gpu_path is None:
                    gpu_fail_reason = "gpu2exe_missing"
                    gpu_fail_log = "%s not found" % toolchain_paths.exe_name()
                else:
                    item["mode"] = "from_ir"
                    item["gpu_src"] = source
                    item["extra_flags"] = tuple()
                    item["batchable"] = False
                    item["used_gpu_front"] = use_gpu_front
                    if use_gpu_front:
                        item["route_hint"] = "gpu_direct_ir"
                    submit_gpu(item)
                    return
            elif use_gpu_front:
                cmd = front_c_command(front_gpu_path, True, pre_path, c_path)
                with memory_slot(front_reserve):
                    result = run_front_tool(front_gpu_path, True, cmd, opts, env)
                item["front_seconds"] = result["seconds"]
                c_ok = os.path.isfile(c_path) and os.path.getsize(c_path) > 0
                if result["timed_out"] or result["rc"] != 0 or not c_ok:
                    reason = classify_front_failure(result, c_path)
                    record["front_fallback"] = reason
                    run_cpu_c_front_worker(item, reason, result["log"])
                    return
                if opts.get("max_gpu_c_bytes") and os.path.getsize(c_path) > opts["max_gpu_c_bytes"]:
                    gpu_fail_reason = "front_c_too_large"
                elif gpu_path is None:
                    gpu_fail_reason = "gpu2exe_missing"
                    gpu_fail_log = "%s not found" % toolchain_paths.exe_name()
                else:
                    item["mode"] = "cpp"
                    item["gpu_src"] = c_path
                    item["extra_flags"] = tuple()
                    item["route_hint"] = "gpu_cpp"
                    item["used_gpu_front"] = True
                    try:
                        c_size = os.path.getsize(c_path)
                    except OSError:
                        c_size = 0
                    item["batchable"] = c_size <= 65536
                    submit_gpu(item)
                    return
            else:
                pch_path = item.get("pch_path")
                used_pch = bool(pch_path)
                cmd = front_c_command(front_path, False, pre_path, c_path, pch_path)
                with memory_slot(front_reserve):
                    result = run_tool(cmd, opts["front_timeout"], env=env)
                item["front_seconds"] = item.get("front_seconds", 0.0) + result["seconds"]
                c_ok = os.path.isfile(c_path) and os.path.getsize(c_path) > 0
                if pch_path and (result["timed_out"] or result["rc"] != 0 or not c_ok):
                    used_pch = False
                    pch_reason = classify_front_failure(result, c_path)
                    record["pch_fallback"] = pch_reason
                    try:
                        os.unlink(c_path)
                    except OSError:
                        pass
                    if memory_pressure_reason(pch_reason):
                        wait_for_memory_headroom(front_reserve, "pch_retry")
                    cmd = front_c_command(front_path, False, pre_path, c_path, None)
                    with memory_slot(front_reserve):
                        result = run_tool(cmd, opts["front_timeout"], env=env)
                    item["front_seconds"] += result["seconds"]
                    c_ok = os.path.isfile(c_path) and os.path.getsize(c_path) > 0
                if used_pch and not (result["timed_out"] or result["rc"] != 0 or not c_ok):
                    item["pch_used"] = True
                if result["timed_out"] or result["rc"] != 0 or not c_ok:
                    gpu_fail_reason = classify_front_failure(result, c_path)
                    gpu_fail_log = result["log"]
                elif opts.get("max_gpu_c_bytes") and os.path.getsize(c_path) > opts["max_gpu_c_bytes"]:
                    gpu_fail_reason = "front_c_too_large"
                elif gpu_path is None:
                    gpu_fail_reason = "gpu2exe_missing"
                    gpu_fail_log = "%s not found" % toolchain_paths.exe_name()
                else:
                    item["mode"] = "cpp"
                    item["gpu_src"] = c_path
                    item["extra_flags"] = tuple()
                    try:
                        c_size = os.path.getsize(c_path)
                    except OSError:
                        c_size = 0
                    item["batchable"] = c_size <= 65536
                    submit_gpu(item)
                    return
        run_fallback_and_finalize(item, gpu_fail_reason, gpu_fail_log, 0.0)

    def match_failed_items(items, log):
        matched = set()
        lines = [ln.replace("\\", "/").lower() for ln in log.splitlines()]
        prefixes = ("gpu2exe: error: ", "gpu2exe: error:", "gpu2exe: ")
        for ln in lines:
            rest = ""
            for prefix in prefixes:
                pos = ln.find(prefix)
                if pos >= 0:
                    rest = ln[pos + len(prefix):].lstrip()
                    break
            if not rest:
                continue
            if rest.startswith('"'):
                rest = rest[1:]
            for i, it in enumerate(items):
                candidates = {
                    str(it["gpu_src"]).replace("\\", "/").lower(),
                    os.path.abspath(it["gpu_src"]).replace("\\", "/").lower(),
                }
                if any(
                    rest.startswith(cand + delimiter)
                    for cand in candidates
                    if cand
                    for delimiter in (":", "(", '"')
                ):
                    matched.add(i)
                    break
        return matched

    def run_batch_call(items):
        d = os.path.join(batch_root, "b%04d" % seq[0])
        seq[0] += 1
        os.makedirs(d, exist_ok=True)
        batch_dirs.append(d)
        counts = Counter(_driver_gpu_stem(it["gpu_src"]) for it in items)
        outpaths = []
        for i, it in enumerate(items):
            stem = _driver_gpu_stem(it["gpu_src"])
            fname = ("%04d_" % i + stem + ".o") if counts[stem] > 1 else stem + ".o"
            outpaths.append(os.path.join(d, fname))
        cmd = (tool_command(gpu_path) + ["-c", "--outdir", d]
               + [str(it["gpu_src"]) for it in items]
               + list(items[0]["extra_flags"]))
        with memory_slot(GPU_WORK_RESERVE_MB):
            result = run_gpu_tool(gpu_path, cmd, opts["gpu_timeout"], opts, env)
        return d, outpaths, result

    def fail_gpu_item_submit(item, reason, log, gpu2exe_seconds):
        submit_cpu(run_fallback_and_finalize, item, reason, log, gpu2exe_seconds)
        finish_gpu_only(item)

    def success_gpu_item(item, out_path, gpu2exe_seconds):
        finalize_gpu_success(item, out_path, gpu2exe_seconds)
        finish_gpu_only(item)

    def process_batch_group(items):
        if len(items) > 1:
            batchable = [it for it in items if it.get("batchable", True)]
            single = [it for it in items if not it.get("batchable", True)]
            if single:
                for it in single:
                    process_batch_group([it])
                if batchable:
                    process_batch_group(batchable)
                return
        remaining = list(items)
        while remaining:
            if len(remaining) > batch_limit:
                for start in range(0, len(remaining), batch_limit):
                    process_batch_group(remaining[start:start + batch_limit])
                return
            d, outpaths, result = run_batch_call(remaining)
            gpu_s = round(result["seconds"], 3)
            if result["rc"] == 0 and not result["timed_out"]:
                for it, out in zip(remaining, outpaths):
                    if not it.get("_gpu_done"):
                        ok, reason_empty, _ = coff_check(out)
                        if ok:
                            success_gpu_item(it, out, gpu_s)
                        else:
                            fail_gpu_item_submit(it, reason_empty or "gpu2exe_failed",
                                                 result["log"], gpu_s)
                shutil.rmtree(d, ignore_errors=True)
                return
            if result["timed_out"]:
                for it in remaining:
                    fail_gpu_item_submit(it, "gpu2exe_timeout", result["log"], gpu_s)
                shutil.rmtree(d, ignore_errors=True)
                return
            matched = match_failed_items(remaining, result["log"])
            batch_reason, batch_log = classify_gpu_failure(result, "")
            batch_reason = batch_reason or "gpu2exe_failed"
            batch_log = batch_log or result["log"]
            if matched:
                for i in sorted(matched):
                    fail_gpu_item_submit(remaining[i], batch_reason, batch_log, gpu_s)
                remaining = [it for i, it in enumerate(remaining) if i not in matched]
                shutil.rmtree(d, ignore_errors=True)
                continue
            if len(remaining) == 1:
                fail_gpu_item_submit(remaining[0], batch_reason, batch_log, gpu_s)
                shutil.rmtree(d, ignore_errors=True)
                return
            shutil.rmtree(d, ignore_errors=True)
            mid = len(remaining) // 2
            process_batch_group(remaining[:mid])
            process_batch_group(remaining[mid:])
            return

    def from_ir_batch_paths_safe(items):
        for it in items:
            for key in ("bundle", "gpu_obj"):
                path = it.get(key) or ""
                if not path or any(ch in path for ch in ("\t", "\r", "\n")):
                    return False
        return True

    def unescape_from_ir_status_field(text):
        out = []
        i = 0
        while i < len(text):
            ch = text[i]
            if ch == "\\" and i + 1 < len(text):
                nxt = text[i + 1]
                if nxt == "\\":
                    out.append("\\")
                    i += 2
                    continue
                if nxt == "t":
                    out.append("\t")
                    i += 2
                    continue
                if nxt == "r":
                    out.append("\r")
                    i += 2
                    continue
                if nxt == "n":
                    out.append("\n")
                    i += 2
                    continue
                out.append("\\")
                out.append(nxt)
                i += 2
                continue
            out.append(ch)
            i += 1
        return "".join(out)

    def write_from_ir_manifest(manifest, items):
        lines = ["GXIRLIST1"]
        for idx, it in enumerate(items):
            lines.append("%d\t%s\t%s" % (idx, it["gpu_obj"], it["bundle"]))
        pathlib.Path(manifest).write_bytes(("\n".join(lines) + "\n").encode("utf-8"))

    def parse_from_ir_status(status_path, count):
        statuses = {}
        try:
            text = pathlib.Path(status_path).read_text(encoding="utf-8", errors="replace")
        except OSError:
            return statuses
        for raw_line in text.split("\n"):
            line = raw_line[:-1] if raw_line.endswith("\r") else raw_line
            if not line:
                continue
            parts = line.split("\t", 3)
            if len(parts) != 4:
                continue
            idx_text, kind, ms_text, payload = parts
            if not idx_text or not all("0" <= c <= "9" for c in idx_text):
                continue
            if ms_text and not all("0" <= c <= "9" for c in ms_text):
                continue
            idx = int(idx_text)
            if idx >= count or idx in statuses:
                continue
            if kind not in ("ok", "fail"):
                continue
            elapsed_ms = int(ms_text) if ms_text else None
            statuses[idx] = (kind, elapsed_ms, payload)
        return statuses

    def fail_from_ir_batch_item(item, reason, log, gpu_s):
        reason = reason or "gpu2exe_failed"
        if item.get("used_gpu_front") and not item.get("cpu_c_tried"):
            item["cpu_c_tried"] = True
            item["record"]["front_fallback"] = reason
            item["gpu2exe_seconds"] = item.get("gpu2exe_seconds", 0.0) + gpu_s
            submit_cpu(run_cpu_c_front_worker, item, reason, log)
            finish_gpu_only(item)
        else:
            fail_gpu_item_submit(item, reason, log, gpu_s)

    def process_from_ir_batch(items):
        if not items:
            return
        if len(items) < 2 or from_ir_batch_max <= 1 or not from_ir_batch_paths_safe(items):
            for it in items:
                if not it.get("_gpu_done"):
                    process_from_ir_item(it)
            return
        d = os.path.join(batch_root, "ir%04d" % seq[0])
        seq[0] += 1
        os.makedirs(d, exist_ok=True)
        manifest = os.path.join(d, "from_ir_list.tsv")
        status_path = os.path.join(d, "from_ir_status.tsv")
        try:
            write_from_ir_manifest(manifest, items)
            cmd = tool_command(gpu_path) + [
                "-c", "--from-ir-list", manifest, "--from-ir-status", status_path,
            ]
            with memory_slot(GPU_WORK_RESERVE_MB):
                result = run_gpu_tool(gpu_path, cmd, opts["gpu_timeout"], opts, env)
            whole_s = round(result["seconds"], 3)
            statuses = parse_from_ir_status(status_path, len(items))
            if not statuses and not result["timed_out"] and result["rc"] != 0:
                for it in items:
                    if not it.get("_gpu_done"):
                        process_from_ir_item(it)
                return
            for i, it in enumerate(items):
                if it.get("_gpu_done"):
                    continue
                if i in statuses:
                    kind, elapsed_ms, payload = statuses[i]
                    item_s = (round(elapsed_ms / 1000.0, 3)
                              if elapsed_ms is not None else whole_s)
                    if kind == "ok":
                        ok, reason_empty, _ = coff_check(it["gpu_obj"])
                        if ok:
                            success_gpu_item(it, it["gpu_obj"], item_s)
                        else:
                            fail_from_ir_batch_item(it, reason_empty or "gpu2exe_failed",
                                                    result["log"], item_s)
                    else:
                        message = unescape_from_ir_status_field(payload)
                        fake = {"rc": 1, "log": message, "timed_out": False}
                        reason, log = classify_gpu_failure(fake, it["gpu_obj"])
                        fail_from_ir_batch_item(it, reason or "gpu2exe_failed",
                                                log or message, item_s)
                else:
                    if result["timed_out"]:
                        fail_from_ir_batch_item(it, "gpu2exe_timeout", result["log"], whole_s)
                    elif result["rc"] != 0:
                        reason, log = classify_gpu_failure(result, it["gpu_obj"])
                        fail_from_ir_batch_item(it, reason or "gpu2exe_failed",
                                                log or result["log"], whole_s)
                    else:
                        fail_from_ir_batch_item(it, "gpu2exe_failed", result["log"], whole_s)
        finally:
            shutil.rmtree(d, ignore_errors=True)

    def process_from_ir_item(item):
        cmd = tool_command(gpu_path) + [
            "-c", "--from-ir", item["bundle"], "-o", item["gpu_obj"],
        ]
        with memory_slot(GPU_WORK_RESERVE_MB):
            result = run_gpu_tool(gpu_path, cmd, opts["gpu_timeout"], opts, env)
        gpu_s = round(result["seconds"], 3)
        reason, log = classify_gpu_failure(result, item["gpu_obj"])
        if reason:
            if item.get("used_gpu_front") and not item.get("cpu_c_tried"):
                item["cpu_c_tried"] = True
                item["record"]["front_fallback"] = reason
                item["gpu2exe_seconds"] = item.get("gpu2exe_seconds", 0.0) + gpu_s
                submit_cpu(run_cpu_c_front_worker, item, reason, log)
                finish_gpu_only(item)
            else:
                fail_gpu_item_submit(item, reason, log, gpu_s)
        else:
            success_gpu_item(item, item["gpu_obj"], gpu_s)

    def dispatch_gpu_items(items):
        from_ir_items = []
        batch_groups = {}
        for it in items:
            if it.get("mode") == "from_ir":
                from_ir_items.append(it)
            else:
                key = tuple(it.get("extra_flags", ()))
                batch_groups.setdefault(key, []).append(it)
        chunks = []
        if from_ir_items:
            if len(from_ir_items) >= 2 and from_ir_batch_max > 1:
                for start in range(0, len(from_ir_items), from_ir_batch_max):
                    chunks.append(from_ir_items[start:start + from_ir_batch_max])
            else:
                chunks = [[it] for it in from_ir_items]
        for chunk in chunks:
            try:
                if len(chunk) >= 2:
                    process_from_ir_batch(chunk)
                else:
                    process_from_ir_item(chunk[0])
            except Exception:
                traceback.print_exc()
                for it in chunk:
                    if not it.get("_gpu_done"):
                        fail_gpu_item_submit(it, "gpu2exe_failed", "", 0.0)
        for group in batch_groups.values():
            try:
                process_batch_group(group)
            except Exception:
                traceback.print_exc()
                for it in group:
                    if not it.get("_gpu_done"):
                        fail_gpu_item_submit(it, "gpu2exe_failed", "", 0.0)

    def wait_for_from_ir_batch_locked():
        if from_ir_batch_wait_ms <= 0 or from_ir_batch_max <= 1:
            return
        deadline = time.perf_counter() + from_ir_batch_wait_ms / 1000.0
        while not state["stop"]:
            ir_count = sum(1 for it in gpu_queue if it.get("mode") == "from_ir")
            if ir_count == 0 or ir_count >= from_ir_batch_max:
                return
            if state["cpu"] <= 0:
                return
            remaining = deadline - time.perf_counter()
            if remaining <= 0:
                return
            cond.wait(remaining)

    def gpu_worker_loop():
        while True:
            with cond:
                while not gpu_queue and not state["stop"]:
                    cond.wait()
                if not gpu_queue and state["stop"]:
                    return
                wait_for_from_ir_batch_locked()
                items = list(gpu_queue)
                gpu_queue.clear()
            dispatch_gpu_items(items)

    def claim_gpu_chunk(prefer_nonsteal=True):
        if not gpu_queue:
            return []
        eligible = (
            [it for it in gpu_queue if not it.get("stealable")]
            if prefer_nonsteal
            else list(gpu_queue)
        )
        if not eligible:
            eligible = list(gpu_queue)
        seed = eligible[0]
        if seed.get("mode") == "from_ir":
            chunk = [seed]
            if from_ir_batch_max > 1:
                for it in eligible:
                    if it is seed or it.get("mode") != "from_ir":
                        continue
                    chunk.append(it)
                    if len(chunk) >= from_ir_batch_max:
                        break
        elif not seed.get("batchable", True):
            chunk = [seed]
        else:
            flags = tuple(seed.get("extra_flags", ()))
            chunk = []
            for it in eligible:
                if it.get("mode") == "from_ir" or not it.get("batchable", True):
                    continue
                if tuple(it.get("extra_flags", ())) != flags:
                    continue
                chunk.append(it)
                if len(chunk) >= batch_limit:
                    break
        ids = {id(it) for it in chunk}
        kept = [it for it in gpu_queue if id(it) not in ids]
        gpu_queue.clear()
        gpu_queue.extend(kept)
        return chunk

    def gpu_worker_loop_steal():
        while True:
            with cond:
                while not gpu_queue and not state["stop"]:
                    cond.wait()
                if not gpu_queue and state["stop"]:
                    return
                if (
                    cl_path is not None
                    and steal_thread is not None
                    and steal_thread.is_alive()
                    and all(it.get("stealable") for it in gpu_queue)
                ):
                    deadline = time.perf_counter() + 0.5
                    while (
                        gpu_queue
                        and all(it.get("stealable") for it in gpu_queue)
                        and not state["stop"]
                        and state["cpu"] < jobs
                        and time.perf_counter() < deadline
                    ):
                        cond.wait(0.05)
                if not gpu_queue:
                    if state["stop"]:
                        return
                    continue
                wait_for_from_ir_batch_locked()
                chunk = claim_gpu_chunk(prefer_nonsteal=True)
            if not chunk:
                continue
            dispatch_gpu_items(chunk)

    def steal_worker_loop():
        while True:
            item = None
            with cond:
                while True:
                    if state["stop"]:
                        return
                    if state["cpu"] < jobs and gpu_queue:
                        candidates = [
                            (idx, it)
                            for idx, it in enumerate(gpu_queue)
                            if it.get("stealable")
                        ]
                        if candidates:
                            idx, item = max(
                                candidates,
                                key=lambda pair: int(pair[1].get("tu_bytes") or 0),
                            )
                            kept = [
                                it for j, it in enumerate(gpu_queue) if j != idx
                            ]
                            gpu_queue.clear()
                            gpu_queue.extend(kept)
                            state["gpu"] -= 1
                            state["cpu"] += 1
                            cond.notify_all()
                            break
                    cond.wait(0.05)
            wrapped = make_cpu_wrapper(compile_steal_task, (item,))
            try:
                pool.submit(wrapped)
            except Exception:
                traceback.print_exc()
                with cond:
                    state["cpu"] -= 1
                    state["gpu"] += 1
                    item["stealable"] = False
                    gpu_queue.append(item)
                    cond.notify_all()

    items = []
    for idx, source in enumerate(sources):
        kind = source_kind(source, cl_info)
        obj = output_path_for(source, cl_info["out_spec"], len(sources))
        obj_abs = os.path.abspath(obj)
        prepare_obj(obj_abs)
        item = {
            "idx": idx,
            "source": source,
            "obj_abs": obj_abs,
            "obj": obj,
            "kind": kind,
            "tu_display": display_tu(source),
            "record": make_base_record(idx, source, obj, kind),
            "started": time.perf_counter(),
            "tmp_dir": None,
            "preprocess_seconds": 0.0,
            "front_seconds": 0.0,
            "pre_summary": "",
            "source_bytes": _safe_file_size(source),
            "tu_bytes": 0,
            "stealable": False,
        }
        items.append(item)

    for item in items:
        if not object_cache.enabled:
            break
        try:
            hit = object_cache.lookup(item["source"], item["kind"])
        except Exception:
            hit = None
        if hit and object_cache.restore(hit, item["obj_abs"]):
            elapsed = time.perf_counter() - item["started"]
            record = _obj_cache_hit_record(item, hit, elapsed, show_includes)
            if show_includes:
                for line in hit.get("include_notes") or []:
                    print(line, flush=True)
            append_record(state_file, record)
            item["cached_hit"] = True

    if opts["fallback"] and cl_path is not None:
        for item in items:
            if item.get("cached_hit") or is_cpu_o2(item["source"], opts["cpu_o2"]):
                continue
            try:
                item["route_cache_reason"] = route_cache.lookup(item["source"], item["kind"])
            except Exception:
                item["route_cache_reason"] = ""

    pool = ThreadPoolExecutor(max_workers=jobs)
    pch_tmp_root = None
    pch_verbose = bool(opts.get("verbose"))

    def log_pch_skip(reason):
        if pch_verbose:
            print("gpu2exe-driver: PCH skipped: %s" % reason, file=sys.stderr)

    if opts.get("pch"):
        if opts.get("gpu_front"):
            log_pch_skip("--gpu-front does not support PCH (prefix=0 bytes)")
        elif front_path is None:
            log_pch_skip("frontend path unavailable (prefix=0 bytes)")
        else:
            candidates = [
                it for it in items
                if not it.get("cached_hit")
                and it["kind"] == "cpp"
                and not is_cpu_o2(it["source"], opts["cpu_o2"])
            ]
            if len(candidates) < 2:
                log_pch_skip("fewer than 2 eligible C++ TUs (%d) (prefix=0 bytes)" % len(candidates))
            else:
                def pch_preprocess_task(item):
                    _tmp_dir, pre_path, _c, _b, _g = ensure_item_paths(item)
                    item["preprocess_done"] = True
                    item["pre_fail_reason"] = ""
                    item["pre_fail_log"] = ""
                    if cl_path is None:
                        item["pre_fail_reason"] = "preprocess_cl_missing"
                        item["pre_fail_log"] = "cl.exe not found for preprocessing"
                        return
                    cmd = tool_command(cl_path) + ["/nologo", "/P", "/Fi" + pre_path] + normalized_flags
                    if show_includes:
                        cmd.append("/showIncludes")
                    cmd.append(item["source"])
                    with memory_slot(300):
                        result = run_tool(cmd, opts["preprocess_timeout"], env=env)
                    item["preprocess_seconds"] = result["seconds"]
                    pre_exists = os.path.isfile(pre_path) and os.path.getsize(pre_path) > 0
                    if result["timed_out"]:
                        item["pre_fail_reason"] = "preprocess_timeout"
                        item["pre_fail_log"] = result["log"]
                    elif result["rc"] != 0 or not pre_exists:
                        item["pre_fail_reason"] = "preprocess_fail"
                        item["pre_fail_log"] = result["log"]
                    else:
                        item["pre_summary"] = result["log"]
                futs = [pool.submit(pch_preprocess_task, it) for it in candidates]
                for fut in futs:
                    fut.result()
                good = [it for it in candidates if not it.get("pre_fail_reason") and _safe_file_size(it.get("pre")) > 0]
                max_pre = opts.get("max_gpu_preprocessed_bytes") or 0
                if max_pre:
                    good = [it for it in good if _safe_file_size(it["pre"]) <= max_pre]
                if len(good) < 2:
                    log_pch_skip("only %d of %d preprocessed candidate(s) remain eligible (prefix=0 bytes)" % (len(good), len(candidates)))
                else:
                    files = [it["pre"] for it in good]
                    plans = pch_plan_groups(files)
                    if not plans:
                        log_pch_skip("preprocessed TUs share no meaningful prefix (prefix=0 bytes)")
                    else:
                        optimistic = set(range(len(good)))
                        eligible_by_plan = {}
                        requests = []
                        for plan_idx, plan in enumerate(plans):
                            if len(optimistic) < 2 or len(requests) >= PCH_MAX_GROUPS:
                                break
                            eligible = pch_group_eligible(files, plan)
                            matches = [(idx, skip) for idx, skip in eligible if idx in optimistic]
                            if len(matches) < 2:
                                continue
                            eligible_by_plan[plan_idx] = eligible
                            requests.append((plan_idx, plan[3], pch_emit_reserve_mb(plan[3])))
                            optimistic.difference_update(idx for idx, _ in matches)

                        attempts = {}
                        front_fp = None
                        if requests:
                            try:
                                pch_tmp_root = tempfile.mkdtemp(prefix="gpu2exe_pch_", dir=tmp_root)
                            except OSError:
                                pch_tmp_root = None
                                log_pch_skip("cannot create temporary PCH directory")
                        if requests and pch_tmp_root is not None:
                            front_fp = pch_front_fingerprint(front_path)
                            emit_workers = min(jobs, PCH_EMIT_MAX_PARALLEL, len(requests))
                            emit_cap_mem = None
                            headroom_cap = None
                            if mem_budget is not None:
                                emit_cap_mem = max(
                                    1, (mem_budget - MEM_BUDGET_CUSHION_MB) // 1024)
                                emit_workers = min(emit_workers, emit_cap_mem)
                                headroom_mb = (mem_override_mb if mem_override_mb is not None
                                               else avail_start_mb)
                                if (headroom_mb is not None and
                                        headroom_mb < PCH_EMIT_LOW_HEADROOM_MB):
                                    emit_workers = min(
                                        emit_workers, PCH_EMIT_LOW_HEADROOM_LIMIT)
                                    headroom_cap = PCH_EMIT_LOW_HEADROOM_LIMIT
                            emit_workers = max(1, emit_workers)
                            mem_profile(
                                "pch_emit_start workers=%d requests=%d mem_budget_mb=%s avail_mb=%s cap_mem=%s headroom_cap=%s"
                                % (
                                    emit_workers,
                                    len(requests),
                                    "none" if mem_budget is None else str(mem_budget),
                                    "none" if avail_start_mb is None else str(avail_start_mb),
                                    "none" if emit_cap_mem is None else str(emit_cap_mem),
                                    "none" if headroom_cap is None else str(headroom_cap),
                                )
                            )

                            def emit_one(plan_idx, prefix, reserve_mb):
                                meta = {}
                                messages = []
                                path = None
                                try:
                                    with memory_slot(reserve_mb):
                                        path = build_cached_pch(
                                            prefix, front_path, opts, env, pch_tmp_root,
                                            pch_verbose, meta,
                                            front_fingerprint=front_fp,
                                            log=messages.append,
                                        )
                                except Exception:
                                    meta["failed"] = True
                                    path = None
                                return plan_idx, {
                                    "path": path,
                                    "meta": meta,
                                    "messages": messages,
                                }

                            try:
                                if emit_workers <= 1:
                                    for request in requests:
                                        plan_idx, result = emit_one(*request)
                                        attempts[plan_idx] = result
                                else:
                                    with ThreadPoolExecutor(max_workers=emit_workers) as emit_pool:
                                        future_map = {}
                                        for request in requests:
                                            try:
                                                future_map[emit_pool.submit(emit_one, *request)] = request[0]
                                            except Exception:
                                                continue
                                        for future, plan_idx in future_map.items():
                                            try:
                                                result_idx, result = future.result()
                                                attempts[result_idx] = result
                                            except Exception:
                                                attempts[plan_idx] = {
                                                    "path": None,
                                                    "meta": {"failed": True},
                                                    "messages": [],
                                                }
                            except Exception:
                                # Executor construction/teardown failure: leave
                                # missing requests for serial replay below.
                                pass

                        remaining = set(range(len(good)))
                        groups_used = 0
                        for plan_idx, plan in enumerate(plans):
                            if len(remaining) < 2 or groups_used >= PCH_MAX_GROUPS:
                                break
                            anchor, _idxs, _offsets, prefix, common = plan
                            eligible = eligible_by_plan.get(plan_idx)
                            if eligible is None:
                                eligible = pch_group_eligible(files, plan)
                                eligible_by_plan[plan_idx] = eligible
                            matches = [(idx, skip) for idx, skip in eligible if idx in remaining]
                            if len(matches) < 2:
                                continue
                            result = attempts.get(plan_idx)
                            if result is None:
                                if pch_tmp_root is None:
                                    log_pch_skip("snapshot unavailable (common=%d bytes, prefix=%d bytes)" % (common, len(prefix)))
                                    continue
                                if front_fp is None:
                                    front_fp = pch_front_fingerprint(front_path)
                                meta = {}
                                messages = []
                                pch_path = None
                                try:
                                    with memory_slot(pch_emit_reserve_mb(prefix)):
                                        pch_path = build_cached_pch(
                                            prefix, front_path, opts, env, pch_tmp_root,
                                            pch_verbose, meta,
                                            front_fingerprint=front_fp,
                                            log=messages.append,
                                        )
                                except Exception:
                                    pch_path = None
                                result = {"path": pch_path, "meta": meta, "messages": messages}
                                attempts[plan_idx] = result
                            for message in result.get("messages") or []:
                                print(message, file=sys.stderr)
                            pch_path = result.get("path")
                            if not pch_path:
                                log_pch_skip("snapshot unavailable (common=%d bytes, prefix=%d bytes)" % (common, len(prefix)))
                                continue
                            pch_meta = result.get("meta") or {}
                            if anchor and pch_verbose:
                                print("gpu2exe-driver: PCH anchor %s (skip offsets %s)" % (
                                    anchor, [skip for _, skip in matches]), file=sys.stderr)
                            for idx, skip in matches:
                                it = good[idx]
                                it["pch_path"] = pch_path
                                it["pch_prefix_len"] = len(prefix)
                                it["pch_cache_hit"] = bool(pch_meta.get("cache_hit"))
                                it["pch_digest"] = pch_meta.get("digest", "")
                                it["pch_anchor"] = anchor
                                it["pch_skip_len"] = skip
                                remaining.discard(idx)
                            groups_used += 1
                            if pch_verbose:
                                print("gpu2exe-driver: PCH ready %s for %d/%d TUs (group %d, common=%d bytes, prefix=%d bytes)" % (
                                    pch_path, len(matches), len(good), groups_used, common, len(prefix)), file=sys.stderr)
                        if not groups_used:
                            log_pch_skip("no PCH snapshot could be built (prefix=0 bytes)")
    steal_thread = None
    if opts.get("work_steal") and cl_path is not None:
        steal_thread = threading.Thread(target=steal_worker_loop, daemon=True)
        steal_thread.start()
    gpu_loop = gpu_worker_loop_steal if opts.get("work_steal") else gpu_worker_loop
    gpu_thread = threading.Thread(target=gpu_loop, daemon=True)
    gpu_thread.start()
    try:
        for item in items:
            source = item["source"]
            if item.get("cached_hit"):
                continue
            if is_cpu_o2(source, opts["cpu_o2"]):
                submit_cpu(compile_o2_task, item)
                continue
            if item["kind"] == "c" and not show_includes and not object_cache.enabled:
                item["mode"] = "c"
                item["gpu_src"] = source
                item["extra_flags"] = tuple(translate_gpu_c_flags(base_flags))
                cached_reason = item.get("route_cache_reason") or ""
                if cached_reason:
                    item["route_cache_hit"] = True
                    submit_cpu(run_fallback_and_finalize, item, cached_reason, "", 0.0)
                elif gpu_path is None:
                    submit_cpu(run_fallback_and_finalize, item, "gpu2exe_missing",
                               "%s not found" % toolchain_paths.exe_name(), 0.0)
                else:
                    submit_gpu(item)
                continue
            submit_cpu(preprocess_front_task, item)
        with cond:
            while state["cpu"] > 0 or state["gpu"] > 0:
                cond.wait(0.05)
            state["stop"] = True
            cond.notify_all()
    finally:
        with cond:
            state["stop"] = True
            cond.notify_all()
        gpu_thread.join()
        if steal_thread is not None:
            steal_thread.join()
        pool.shutdown(wait=True)
        for d in batch_dirs:
            shutil.rmtree(d, ignore_errors=True)
        shutil.rmtree(batch_root, ignore_errors=True)
        if pch_tmp_root:
            shutil.rmtree(pch_tmp_root, ignore_errors=True)
        mem_profile(
            "mem_stats acquires=%d waits=%d timeouts=%d backoffs=%d backoff_timeouts=%d peak_reserved_mb=%d"
            % (
                mem_stats["acquires"],
                mem_stats["waits"],
                mem_stats["timeouts"],
                mem_stats["backoffs"],
                mem_stats["backoff_timeouts"],
                mem_stats["peak"],
            )
        )
    return overall_rc[0]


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
    cpu_steal = counts.get("cpu_steal", 0)
    cached = counts.get("cached_obj", 0)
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
    steal_text = (" | CPU-steal %d" % cpu_steal) if cpu_steal else ""
    header = (
        "gpu2exe hybrid driver summary: %d TUs | GPU %d (C %d, C++ %d, direct-IR %d) | "
        "CPU-O2 %d%s | cached %d | MSVC fallback %d | failed %d | total %.2fs (GPU %.2fs, CPU %.2fs)"
        % (
            len(recs),
            gpu_total,
            gpu_c,
            gpu_cpp,
            gpu_dir,
            cpu_o2,
            steal_text,
            cached,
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
    steal_tus = sorted(rec.get("tu", "?") for rec in recs if rec.get("route") == "cpu_steal")
    if steal_tus:
        print("  CPU-steal TUs: " + _join_names(steal_tus), file=stream)
    cached_tus = sorted(rec.get("tu", "?") for rec in recs if rec.get("route") == "cached_obj")
    if cached_tus:
        print("  cached TUs: " + _join_names(cached_tus), file=stream)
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


def _maybe_delegate_to_native(argv):
    """Run the shipped hybrid compiler driver by default.

    Setting the contract DRIVER variable to python (or py/oracle) keeps this
    Python implementation active for development, parity testing and bisect;
    unset/native runs the native driver when it is built next to this script or
    in build/.
    """
    mode = tool_env.get_string("DRIVER").strip().lower()
    if mode in ("python", "py", "oracle"):
        return None
    if mode not in ("", "native", "exe"):
        print("gpu2exe-driver: unknown %s value: %s (use native or python)" % (
            tool_env.env_name("DRIVER"), mode), file=sys.stderr)
        return 2
    layout, script_dir = _tool_layout()
    driver_name = layout["driver"]
    candidates = [
        script_dir / driver_name,
        ROOT / "build" / driver_name,
        ROOT / driver_name,
    ]
    for candidate in candidates:
        if candidate.is_file():
            sys.stdout.flush()
            sys.stderr.flush()
            return subprocess.call([str(candidate), *argv])
    return None


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    delegated = _maybe_delegate_to_native(argv)
    if delegated is not None:
        return delegated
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

    if len(cl_info["sources"]) > 1 and (opts.get("jobs", 1) > 1 or opts.get("pch")):
        return compile_many_parallel(cl_info["sources"], cl_info, opts, tools, env)
    if len(cl_info["sources"]) == 1 and opts.get("pch") and opts.get("verbose"):
        print("gpu2exe-driver: PCH skipped: single-source invocation has no shared batch prefix (prefix=0 bytes)",
              file=sys.stderr)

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
