# Native compiler driver design (gpu2exe_driver)

Status: prototype on main 8d560a4 (warm per-TU object cache, staged parallel PCH emit and
`--obj-cache-dir` merged). Reference implementation remains `scripts/compiler_driver.py`.
This document is the CLI, env, state and module contract for the native replacement and
its parity tests. Measured overhead results are in `driver/OVERHEAD.md` (multi-TU
real-tool comparison after 8d560a4 pending the next timing token).

## 1. Motivation and measurement targets

In an SCons-style build, the driver is spawned once per translation unit. Each spawn pays:

- Python interpreter startup and imports (`hashlib`, `json`, `subprocess`, `pathlib`,
  `threading`, `tempfile`, `re`, `toolchain_paths`, ...)
- Python-level orchestration around child processes (argument normalization, tool
  resolution via `shutil.which`, temp directory setup/cleanup, COFF header checks)
- State JSONL lock + `json.dumps(sort_keys=True)` + append
- Warm-cache path only: source/header/binary SHA-256 hashing, manifest JSON parse,
  object copy via temp file + `os.replace`, LRU directory scan
- File copies and `os.replace` of finished objects

Native win comes from removing interpreter startup, imports and Python object churn while
keeping child process launches and I/O identical. The timing harness
(`scripts/measure_driver_overhead.py`, wrapped by `scripts/measure_driver_overhead.ps1`)
splits wall time into:

- `wall`: parent-observed duration of one driver invocation
- `record.seconds.total`: time inside `compile_tu` / compile task
- `child_seconds`: sum of recorded tool times (`preprocess`, `front`, `gpu2exe`, `cl`)
- `process_overhead = wall - record.seconds.total` (startup, imports, arg parse, tool discovery)
- `orchestration_overhead = record.seconds.total - child_seconds` (glue work)

Measured first when the timing token is granted: fake-tool cold/warm invocations (isolates
driver overhead from real compilation), interpreter/import microbenchmarks, then real-tool
single-TU cold/warm runs under `perf_guard.ps1`.

## 2. Distribution and binary shape

Recommended: separate host-only `build/gpu2exe_driver.exe` built with `cl.exe` only
(`driver/build.ps1`, `/std:c++17`, no CUDA/nvcc).

Why not a `gpu2exe driver` subcommand:

- host-only build takes seconds and does not need nvcc or a GPU context
- keeps the CUDA `gpu2exe.exe` binary/startup free of driver-only code
- callers can point an existing cl wrapper (SCons tool, build script variable) at the new
  exe without changing argument lists
- the driver itself never touches CUDA; all GPU work stays in child `gpu2exe.exe` calls

Repo root detection: `GPU2EXE_ROOT` env override, otherwise the parent directory of the
directory containing `gpu2exe_driver.exe` (matches install layout `build/gpu2exe_driver.exe`
next to `build/gpu2exe.exe`, `build/front.cpu.exe`, `scripts/gpu_guard.py`). The Python
driver keeps deriving root from `scripts/compiler_driver.py`'s parent directory until
retired.

## 3. CLI contract (parity with scripts/compiler_driver.py at a0b6c05)

Driver options are parsed before the first non-option token; `--` forwards everything after
it to cl. `@file` response files are expanded recursively before driver option parsing.

Value options:

- `--cpu-o2-list` (name list, repeatable; comma/semicolon/whitespace separated, or a
  `.txt`/`.list`/`.names`/`.rsp` file path, or `@file`)
- `--front`, `--front-gpu`, `--gpu2exe`, `--cl`, `--state-file`, `--work-dir`
- `--jobs`, `--gpu-batch-size`, `--max-gpu-c-bytes`, `--max-gpu-preprocessed-bytes`,
  `--steal-min-bytes` (integers, clamped as in Python)
- `--timeout`, `--preprocess-timeout`, `--front-timeout`, `--gpu-timeout`, `--cl-timeout`
  (floats; `--timeout` fills any unset stage timeout; defaults 60/60/120/120)
- Object cache (main 6e272e9..8d560a4): `--obj-cache-limit-mb`,
  `--obj-cache-limit-bytes`, `--obj-cache-dir` (base cache directory override)

Bool options:

- `--fallback-msvc`, `--strict`, `--no-fallback`, `--direct-ir`, `--gpu-front`, `--summary`,
  `--reset-summary`, `--verbose`, `-v`, `--keep-temp`, `--no-abi-normalize`,
  `--no-default-cpu-o2`, `--no-guard`, `--guard`, `--work-steal`, `--cpu-steal`, `--pch`,
  `--no-obj-cache`, `--help`, `-h`

Errors (rc 2): `unknown driver option: <arg>`, `option <arg> needs a value`,
`option <arg> needs an integer, got '<value>'`, `option <arg> needs a number, got '<value>'`.
No compiler arguments: `gpu2exe-driver: no compiler arguments (use --help)`. No sources:
`gpu2exe-driver: no source files in compiler arguments`.

Default CPU-O2 list: `bler_conditioner.cpp`, `gdeflate_compress_avx2_msvc.c`,
`GDeflateCompress.cpp`; plus env `CPU_O2_TUS` and `GPU2EXE_CPU_O2_TUS`; deduplicated by
`_norm_match` while preserving first spelling.

cl argument parsing matches `parse_cl_args`: `/c`, `/nologo`, `/Fo` (attached or next
argument, optional `:`), `/Fe`/`/Fd`/`/Fm` (consumed, ignored), `/mp*` (ignored),
`/showIncludes`, `/Fi` (case-sensitive prefix), `/P`/`/E`/`/EP` (case-sensitive),
`/TP`/`/TC`, paired `/D` `/I` `/FI`, and default flag forwarding. ABI normalization,
`force_o2` and GPU C flag translation are field-for-field ports.

## 4. Environment contract

Existing Python driver env names (same precedence):

- Tools: `GPU2EXE`, `GPU2EXE_EXE`, `GPU2EXE_FRONT`, `GPU2EXE_FRONT_EXE`,
  `GPU2EXE_FRONT_GPU`, `GPU2EXE_GPU_FRONT_EXE`, `GPU2EXE_GPU_FRONT`,
  `GPU2EXE_CL`, `GPU2EXE_CL_EXE`
- Branding/toolchain: `GPU2EXE_TOOL_NAME`, `GPU2EXE_EXE_NAME`, `GPU2EXE_RT_LIB_NAME`
- State: `GPU2EXE_DRIVER_STATE`, `GPU2EXE_STATE_FILE` (default
  `<TEMP>/gpu2exe_driver/state.jsonl`)
- CPU-O2: `CPU_O2_TUS`, `GPU2EXE_CPU_O2_TUS`
- Guard: `GPU2EXE_GUARD_HELD` (`1` disables in-process guard acquisition)
- Temp: `TMPDIR`, `TEMP`, `TMP`
- Object cache: `GPU2EXE_OBJ_CACHE`, `GPU2EXE_OBJ_CACHE_LIMIT_MB`,
  `GPU2EXE_OBJ_CACHE_LIMIT_BYTES`, `GPU2EXE_OBJ_CACHE_DIR`

Native-only shims (documented; not used by callers in production):

- `GPU2EXE_ROOT`: override repo root detection
- `GPU2EXE_PYTHON`: interpreter used for `.py` tool paths (parity/fake-tool tests and
  `--gpu2exe foo.py` development use). Python driver uses `sys.executable`; native uses
  `GPU2EXE_PYTHON` if set, otherwise `python` resolved via PATH. Real tools are `.exe`.

## 5. Module map (driver/)

| File | Responsibility | Python counterpart |
|---|---|---|
| `util.h/.cpp` | strings, paths, UTF-8/Wide, SHA-256 (BCrypt), file helpers, temp dirs | os/pathlib/hashlib/tempfile helpers |
| `options.h/.cpp` | response files, driver args, env CPU-O2 list, cl args, normalization, TU list helpers | `parse_driver_args`, `_parse_name_list`, `parse_cl_args`, `normalize_cl_flags`, `force_o2`, `translate_gpu_c_flags`, `source_kind`, `output_path_for`, `display_tu`, `is_cpu_o2` |
| `pch.h/.cpp` | GXPCH001 validation, frontend fingerprint, markers, inert-prelude/prefix checks, prefix length, cluster planning, cache digest/path | `pch_cache_file_valid`, `pch_front_fingerprint`, `pch_marker_offsets`, `pch_common_anchor*`, `pch_leading_is_inert_bytes`, `pch_prelude_is_inert`, `pch_prefix_skip_reason`, `longest_common_prefix_len`, `pch_plan_groups`, `build_cached_pch` key part |
| `process.h/.cpp` | tool resolution, `.py` command shaping, CreateProcessW + pipes + job object + timeout, output forwarding, GPU guard mutex | `resolve_tool`, `tool_command`, `build_tools`, `run_tool`, `gpu_guard_context`, `run_gpu_tool` |
| `state.h/.cpp` | sorted/ASCII JSON writer, minimal JSON parser, locked JSONL append/reset/load, summary printer | `append_record`, `reset_state`, `load_records`, `print_summary` |
| `coff.h/.cpp` | COFF header sanity check | `coff_check` |
| `compile.h/.cpp` | single-TU pipeline (CPU-O2, GPU C, C++, direct-IR, gpu-front fallback, gpu2exe fallback/msvc fallback) plus object-cache hook | `compile_tu` |
| `main.cpp` | entry point, help, summary/reset modes, pass-through, source loop | `main` |
| `selftest.cpp` | internal parity dump CLI for tests (arg/TU/PCH/COFF) | n/a |
| `build.ps1` | host-only cl build of `build/gpu2exe_driver.exe` and `build/gpu2exe_driver_selftest.exe` | `cxx/build.ps1 -HostOnly` pattern |

Implemented after main 6e272e9 landed (new files, covered by parity tests):

- `obj_cache.h/.cpp`: `ObjectCacheHook` ports `ObjectCache` (lookup key, manifest schema,
  dependency resolution/content hashes, object copy + atomic replace, LRU eviction,
  cache-hit record) and adds a stat-keyed `.tool_hash_cache.json` sidecar so warm hits
  avoid re-hashing the 24 MB tool binaries and included headers. Key directory names,
  manifest fields (except `created_ns`), and object bytes are cross-compatible with the
  Python driver in both directions.
- `parallel.h/.cpp`: `compile_many_parallel` port with the CPU thread pool, shared GPU
  queue and batch waves, batch failure matching/retry, memory slots, work-steal /
  CPU-steal worker, from-IR path, warm-cache prefetch, and PCH prepass + per-TU
  `--use-pch` fallback. `build.ps1` builds it into both driver executables.
- `pch.h/.cpp`: `CachedPchEmitter` ports `build_cached_pch` from main 8d560a4 (private
  attempt directory, full `GXPCH001` validation before publish, concurrent publish
  recheck when the destination already holds a valid snapshot, shared front fingerprint,
  buffered verbose messages). `parallel.cpp` stages up to `PCH_MAX_GROUPS` eligible plan
  requests optimistically, emits them with a local worker pool bounded by
  `min(jobs, 4, requests, mem_budget / 512 MB)` through `PchEmitter`, then replays the
  original deterministic greedy plan loop, printing buffered messages and falling back
  to serial emit for missing/failed attempts.
- `obj_cache.h/.cpp` honors `--obj-cache-dir` then `GPU2EXE_OBJ_CACHE_DIR` then
  `--work-dir`/temp root, using the directory directly when its basename starts with
  `gpu2exe_obj_cache`.

Still open: measure real-tool multi-TU cold/warm with the native driver after 8d560a4
and compare with the Python driver.

## 6. Windows process, job and timeout handling

- Child commands are launched with `CreateProcessW` using a Python
  `subprocess.list2cmdline`-compatible quoting function. `stdout` and `stderr` use
  anonymous pipes read concurrently by two threads (prevents pipe-buffer deadlock).
- Every child is assigned to a job object with
  `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` when assignment succeeds; on timeout the job is
  terminated with `TerminateJobObject` so grandchildren (for example nvcc helper
  processes) cannot survive. If job assignment fails the direct process is terminated.
- Timeout result mirrors Python: `rc = -1`, `timed_out = true`, partial captured output is
  returned, `seconds` is measured with `steady_clock`.
- Spawn failures return `rc = 127` with the Win32 error text.
- Output is decoded as UTF-8 with replacement for string fields and forwarded to the
  parent's stdout/stderr. Python `text=True` decodes with the Windows locale code page;
  logs from cl/front/gpu2exe are expected ASCII. This is a deliberate, documented
  divergence for non-ASCII child output.
- GPU guard: when enabled, the tool is not `.py`, `<root>/scripts/gpu_guard.py` exists and
  `GPU2EXE_GUARD_HELD != 1`, the driver acquires the same named kernel mutexes as
  `gpu_guard.py`: workspace mutex `<tool>_ws_<sha256(normalized_cwd)[:16]>` then global
  mutex `<tool>_gpu_global`, waiting indefinitely. The receipt JSON in `%TEMP%` is not
  written by the scaffold (mutex semantics and serialization are identical; only
  diagnostic holder reporting is omitted).

## 7. State JSONL schema and summary

- Path: `--state-file`, else `GPU2EXE_DRIVER_STATE` / `GPU2EXE_STATE_FILE`, else
  `<temp>/gpu2exe_driver/state.jsonl`.
- Append: lock `<state>.lock` (1-byte exclusive lock), append one
  `json.dumps(record, ensure_ascii=True, sort_keys=True)` line plus `\n`, UTF-8 no BOM.
  Lock/IO errors are swallowed for `append_record` exactly like Python.
- Reset: `--reset-summary` truncates under the same lock.
- Base record keys: `key` (normcased absolute object path), `tu`, `kind`, `obj`, `ts`.
  `seconds` keys: `total`, `gpu`, `preprocess`, `front`, `gpu2exe`, `cl` (sorted on
  output). Route/status/reason values are unchanged.
- Warm cache (after rebase) adds `cache_hit` to the base record and emits
  `route="cached_obj"`, `status="CACHE_HIT"`, `reason="object_cache"`, `cache_hit=true`;
  the hook owns this record update in native.
- PCH record fields: `pch_used`, `pch_prefix_len`, `pch_cache_hit`, `pch_anchor`,
  `pch_fallback` / `pch_cache_hit` semantics identical.
- `--summary` ports `load_records` (last record per key; key = `key` or `tu` or index),
  counters, fallback reason sorting, TU name lists with the 12-item limit, failed-TU
  formatting and `--verbose` lines.

## 8. PCH state and key contract

- Cache dir: `<work_dir or temp>/gpu2exe_pch_cache`, file
  `pch_<digest[:32]>.pch`, where
  `digest = sha256("GXPCH001" + raw_sha256(prefix) + hex_sha256(front file bytes))`.
- Validity check: file size >= 168, magic `GXPCH001`, version 1, endian `0x01020304`,
  `payload_at = 168 + 12 * nseg`, `payload_at + payload_size == file size`.
- Cluster planning constants: `PCH_MAX_GROUPS=12`, `PCH_MARKER_SCAN=256`,
  `PCH_CANDIDATE_LIMIT=24`; plan ordering and dedup by prefix digest match Python.
- Marker, inert prelude and prefix-meaningful rules are byte-for-byte ports so snapshots
  authored by either driver remain interchangeable after rebase.

## 9. Warm cache hooks (rebase onto perf/warm-tu-cache)

`ObjCacheHook` in `compile.h` owns the whole object cache interaction:

```
struct ObjCacheHook {
  virtual bool lookup_restore(const LookupInput&, JsonValue& record) = 0;
  virtual void store(const StoreInput&) = 0;
};
```

`ObjectCacheHook` in `obj_cache.cpp` implements this hook (version 1 key inputs:
normcased abs source, source sha256, kind, normalized flags, mode bits, sorted cpu_o2
list, INCLUDE env, tool fingerprint of front/gpu2exe/cl; manifest `deps` as
`[path, mtime_ns, size, sha256]`; LRU eviction and `object.obj`/`manifest.json` layout).
The sidecar `.tool_hash_cache.json` is an extra non-directory file inside the cache root;
both drivers' eviction skips non-directory entries.

## 10. Parity and fake-tool tests

`tests/win64/test_native_driver.py` (new) exercises:

1. `gpu2exe_driver_selftest.exe args ...`: compares options, cl info, normalized flags,
   force-O2 flags, translated GPU C flags and TU items against values computed by
   importing `scripts/compiler_driver.py`.
2. `selftest pch-*`: validates valid/corrupt GXPCH001 files, frontend fingerprints,
   marker offsets, common anchor, inert/meaningful prefixes, plan groups and cache digest
   against the Python functions on synthetic preprocessed inputs.
3. Fake-tool end-to-end single-TU runs: Python driver vs native driver over the same fake
   gpu2exe/front/front_gpu/cl tools; compares tool argv sequences (temp dir names
   normalized), state JSONL records (excluding timestamps/seconds) and summary output on a
   deterministic state file. Cases: C GPU, C showIncludes, C++ front, direct-IR
   frontend/backend failure, CPU-O2, fallback enabled/disabled, gpu-front fallback.
4. Process timeout/capture: fake tool that sleeps past `--timeout` is killed via the job
   object, returns `timed_out` and `gpu2exe_timeout`, and completes promptly; stdout/stderr
   forwarding is checked.
5. Warm cache option parsing (`--no-obj-cache`, limits) in selftest.

Run (after timing token): `driver\build.ps1`, then
`python tests\win64\test_native_driver.py`.
