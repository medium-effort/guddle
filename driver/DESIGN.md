# Hybrid compiler driver design (default shipped driver)

Status: the host-only hybrid compiler driver is the default shipped driver on main
3c27f60 + this branch. Its default artifact name is `<stem>_driver.exe`
(`gpu2exe_driver.exe` for the default stem). The Python implementation
(`scripts/compiler_driver.py`) remains as the reference/oracle behind the explicit
`GPU2EXE_DRIVER=python` escape; it is not the default path. This document is the CLI,
env, naming/layout, state and module contract for the driver and its parity tests.
Measured overhead results are in `driver/OVERHEAD.md`; cold-PCH profiling is in
`driver/PCH_COLD_ANALYSIS.md`.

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

## 2. Distribution, naming and binary shape

Default shipped driver: separate host-only `<stem>_driver.exe` built with `cl.exe` only
(`driver/build.ps1`, `/std:c++17`, no CUDA/nvcc). Normal build flow integration:

- `scripts/build_windows.ps1` calls `driver/build.ps1` early (cl-only, incremental
  up-to-date check) so `-Only`, `-NoCard` and sccache nvcc flows all produce the driver
  and the build manifest hashes it.
- `driver/build.ps1` accepts `-BuildDir`, `-Stem`, `-Force`; artifacts are named from the
  shared layout (below).
- `scripts/write_build_manifest.py` writes `roles` (role -> filename) and hashes every
  present role artifact in `build-manifest.json`.
- `scripts/package_release.ps1` builds host front, full build (including driver) and GPU
  front, then packages all role artifacts, `build-manifest.json`, and the scripts needed
  for the optional Python fallback.
- `src/host_install.hpp` copies/verifies artifacts by manifest role names (fallback to
  derived legacy names when a manifest has no roles), installs `compiler_driver.py` and
  `toolchain_paths.py`, and keeps the existing install manifest/uninstall behavior.

Calling it the "hybrid compiler driver" is preferred in help/docs; the role/filename uses
`driver` (`<stem>_driver.exe`) consistent with `compiler_driver.py`. The executable is
not named as a `gpu2exe driver` subcommand: host-only build takes seconds without
nvcc/GPU, keeps CUDA startup out of the driver, and fits existing cl-wrapper call sites.
The driver itself never touches CUDA; GPU work stays in child compiler calls.

### Single layout source (one stem -> all role names)

`scripts/toolchain_paths.py` is the single source of truth. One stem (from `-ExeName` or
the contract tool name: bootstrap `GPUCC_CPP_DESCENDANT_TOOL_NAME`, legacy
`GPU2EXE_TOOL_NAME`, default `gpu2exe`) derives every role:

| Role | Default stem `gpu2exe` | Renamed stem `mytool` |
|---|---|---|
| tool / compiler exe | `gpu2exe.exe` | `mytool.exe` |
| hybrid compiler driver | `gpu2exe_driver.exe` | `mytool_driver.exe` |
| front | `front.exe` | `mytool_front.exe` |
| front_cpu | `front.cpu.exe` | `mytool_front_cpu.exe` |
| runtime library | `gpu2exe_rt.lib` | `mytool_rt.lib` |

Default names stay upstream-compatible; a renamed build propagates all roles through
`build-manifest.json` (`tool_stem`, `roles`: `tool`, `compiler`, `driver`, `front`,
`front_cpu`, `rt_lib`). Legacy `GPU2EXE_EXE_NAME` / `GPU2EXE_RT_LIB_NAME` are accepted
as backward-compatible aliases, not required configuration. `install`/`verify-uninstall`
and runtime discovery read manifest roles rather than assuming fixed filenames.

Runtime discovery order for each tool role (driver `process.cpp`):
1. explicit CLI option (`--gpu2exe`, `--front`, `--front-gpu`, `--cl`);
2. environment override (`GPU2EXE`/`GPU2EXE_EXE`, `GPU2EXE_FRONT_CPU` then
   `GPU2EXE_FRONT`/`GPU2EXE_FRONT_EXE`, `GPU2EXE_FRONT_GPU`/`GPU2EXE_GPU_FRONT_EXE`/
   `GPU2EXE_GPU_FRONT`, `GPU2EXE_CL`/`GPU2EXE_CL_EXE`);
3. roles read from `build-manifest.json` beside the running driver, resolved in the
   driver's own directory (plus repository `build\` fallback);
4. names derived from the driver executable's own stem (`mytool_driver.exe` ->
   `mytool.exe`, `mytool_front.exe`, `mytool_front_cpu.exe`);
5. `PATH`.
`GPU2EXE_ROOT` overrides the repository root used for `scripts/gpu_guard.py` and the
Python oracle script; sibling discovery still uses the driver executable's directory.

## 3. CLI contract (parity with scripts/compiler_driver.py at a0b6c05)

Driver options are parsed before the first non-option token; `--` forwards everything after
it to cl. `@file` response files are expanded recursively before driver option parsing.

Value options:

- `--cpu-o2-list` (name list, repeatable; comma/semicolon/whitespace separated, or a
  `.txt`/`.list`/`.names`/`.rsp` file path, or `@file`)
- `--front`, `--front-gpu`, `--gpu2exe`, `--cl`, `--state-file`, `--work-dir`
- `--jobs`, `--gpu-batch-size`, `--from-ir-batch-max`, `--from-ir-batch-wait-ms`,
  `--max-gpu-c-bytes`, `--max-gpu-preprocessed-bytes`,
  `--steal-min-bytes` (integers, clamped as in Python; direct-IR batch max defaults to 8,
  0/1 disables manifest batching, wait ms defaults to 0)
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

`scripts/env_contract.json` is the single source of truth for the default tool
name and environment variables. `scripts/tool_env.py` resolves names for Python;
`scripts/gen_tool_env.py` emits `driver/tool_env_generated.h`, consumed by the
header helper `driver/tool_env.h` (with a compile-check translation unit in
`driver/tool_env.cpp`). The fixed bootstrap variable is
`GPUCC_CPP_DESCENDANT_TOOL_NAME`; when unset, legacy `GPU2EXE_TOOL_NAME` and then
`default_tool_name` apply. The canonical prefix uppercases the tool name,
replaces non-alphanumeric runs with `_`, trims, and appends `_`
(`gpu2exe` -> `GPU2EXE_`, `my-tool` -> `MY_TOOL_`). Every tool/upstream variable
is `<PREFIX><SUFFIX>`; names below use the default `GPU2EXE_` prefix. Old
`GPU2EXE_*` and upstream `GPUCC_*` names are accepted only through the contract's
legacy alias table. Fixed OS/toolchain names (`PATH`, `TMP`, `TEMP`, `TMPDIR`,
`INCLUDE`, `LIB`, `LIBPATH`, `CL`, etc.) stay literal.

Contract metadata drives server forwarding (`forward=true` for `client` and
`server_start` scopes; startup-scoped variables are never applied per request),
cache-key inputs (`cache_key=true`, appended as canonical `suffix=value` pairs to
object, preprocess-manifest and route-cache keys), and server startup config
identity (`scope=server_start`). Changing `default_tool_name` in the JSON and
rebuilding regenerates the header.

Phase 0 front timing is off by default. `FRONT_PROFILE` (bool) enables one
`[front-profile]` phase line per front process, written to stderr or appended to
`FRONT_PROFILE_FILE` when set; the CPU front also accepts `--front-profile`.
The native driver forwards `[front-profile]` lines from front child stderr and
emits a matching `gpu2exe-front-profile:` line with process launch, first-output,
wait, drain and total times for CPU front invocations.

Python driver env names (same precedence; default prefix shown):

- Tools (legacy overrides; manifest roles are the default source):
  `GPU2EXE` / `GPU2EXE_EXE`, `GPU2EXE_FRONT_CPU` (alias), `GPU2EXE_FRONT`,
  `GPU2EXE_FRONT_EXE`, `GPU2EXE_FRONT_GPU`, `GPU2EXE_GPU_FRONT_EXE`,
  `GPU2EXE_GPU_FRONT`, `GPU2EXE_CL`, `GPU2EXE_CL_EXE`
- Branding/toolchain: `GPU2EXE_TOOL_NAME`, `GPU2EXE_EXE_NAME`, `GPU2EXE_RT_LIB_NAME`
  (legacy aliases used by `toolchain_paths.py` layout derivation)
- Driver backend escape: `GPU2EXE_DRIVER` (`native`/unset = default hybrid compiler
  driver, `python`/`py`/`oracle` = delegate to `compiler_driver.py`). Unknown values fail
  with rc 2 in both the native driver and the Python entry point. Delegation uses
  `GPU2EXE_PYTHON` if set, otherwise `python` from PATH, and requires Python + the
  reference script; the normal native path has no Python dependency.
- State: `GPU2EXE_DRIVER_STATE`, `GPU2EXE_STATE_FILE` (default
  `<TEMP>/gpu2exe_driver/state.jsonl`)
- CPU-O2: `CPU_O2_TUS`, `GPU2EXE_CPU_O2_TUS`
- Guard: `GPU2EXE_GUARD_HELD` (`1` disables in-process guard acquisition)
- Temp: `TMPDIR`, `TEMP`, `TMP`
- Object cache: `GPU2EXE_OBJ_CACHE`, `GPU2EXE_OBJ_CACHE_LIMIT_MB`,
  `GPU2EXE_OBJ_CACHE_LIMIT_BYTES`, `GPU2EXE_OBJ_CACHE_DIR`
- Preprocess dependency manifest shortcut: `GPU2EXE_PP_CACHE`
  (`0`/`false`/`off`/`no` disables only the stat/mtime manifest shortcut; the
  content-hash object cache lookup/store path stays active while
  `GPU2EXE_OBJ_CACHE` is enabled; `GPU2EXE_PREPROCESS_CACHE` is an equivalent
  disable alias). `GPU2EXE_PREPROCESS_CACHE_DIR` / `GPU2EXE_PP_CACHE_DIR`
  override the manifest root; otherwise manifests live under
  `<cache-base>/gpu2exe_preprocess_cache`.
- Negative route cache: `GPU2EXE_ROUTE_CACHE` (`0`/`false`/`off`/`no` disables
  lookup and recording; enabled by default)
- Direct-IR resident server: `GPU2EXE_SERVER` (`0`/`false`/`off`/`no`/`disable`
  forces local compile-only `--from-ir` processes; default auto-starts and reuses
  the quiet 2-minute-idle server), `GPU2EXE_SERVER_MICROBATCH_MS`,
  `GPU2EXE_COMDAT_MEMO`, `GPU2EXE_COMDAT_MEMO_MB`, `GPU2EXE_COMDAT_MEMO_STATS`,
  `GPU2EXE_PASSES`. The server request carries the tool name and forwarded env
  snapshot; explicit `server_start` values that differ from the running server's
  captured startup config force a server stop/restart with the client's env.
- Upstream compiler knobs (canonical names under the prefix, legacy `GPUCC_*`
  accepted): `TRACE`, `NO_PCH`, `MAX_PCHS`, `NO_COMP_PCH`, `KEEP_ASM`,
  `NO_INPROC_ASM`, `NO_TAIL_SCHED`, `NO_ICF`, `NO_PAR_SPLIT`, `AS`,
  `INCLUDE_DIR`, `PARSE_*`, `DUAL_LEAN*`, `ENABLE_LEAN`, `LEAN_LPW`,
  `SOLO_SMS`, `SOLO_DRAIN`, `INLINE`, `LONG`.

Native-only shims (documented; not used by callers in production):

- `GPU2EXE_ROOT`: override repo root detection
- `GPU2EXE_PYTHON`: interpreter used for `.py` tool paths (parity/fake-tool tests and
  `--gpu2exe foo.py` development use). Python driver uses `sys.executable`; native uses
  `GPU2EXE_PYTHON` if set, otherwise `python` resolved via PATH. Real tools are `.exe`.

## 5. Module map (driver/)

| File | Responsibility | Python counterpart |
|---|---|---|
| `util.h/.cpp` | strings, paths, UTF-8/Wide, SHA-256 (BCrypt), file helpers, temp dirs | os/pathlib/hashlib/tempfile helpers |
| `tool_env.h/.cpp`, `tool_env_generated.h` | env contract runtime: tool name/prefix, canonical and legacy names, typed getters, forwarding and cache-key pairs | `tool_env.py`, `gen_tool_env.py` |
| `options.h/.cpp` | response files, driver args, env CPU-O2 list, cl args, normalization, TU list helpers | `parse_driver_args`, `_parse_name_list`, `parse_cl_args`, `normalize_cl_flags`, `force_o2`, `translate_gpu_c_flags`, `source_kind`, `output_path_for`, `display_tu`, `is_cpu_o2` |
| `pch.h/.cpp` | GXPCH001 validation, frontend fingerprint, markers, inert-prelude/prefix checks, prefix length, cluster planning, cache digest/path | `pch_cache_file_valid`, `pch_front_fingerprint`, `pch_marker_offsets`, `pch_common_anchor*`, `pch_leading_is_inert_bytes`, `pch_prelude_is_inert`, `pch_prefix_skip_reason`, `longest_common_prefix_len`, `pch_plan_groups`, `build_cached_pch` key part |
| `process.h/.cpp` | manifest-role/sibling tool discovery, `.py` command shaping, CreateProcessW + pipes + job object + timeout, output forwarding, GPU guard mutex | `resolve_tool`, `tool_command`, `build_tools`, `run_tool`, `gpu_guard_context`, `run_gpu_tool` |
| `state.h/.cpp` | sorted/ASCII JSON writer, minimal JSON parser, locked JSONL append/reset/load, summary printer | `append_record`, `reset_state`, `load_records`, `print_summary` |
| `coff.h/.cpp` | COFF header sanity check | `coff_check` |
| `route_cache.h/.cpp` | persistent negative route cache for deterministic `gpu2exe_unsupported_simd` failures under `<work_dir>/gpu2exe_route_cache` with Python-compatible key/entry JSON and atomic replace | `NegativeRouteCache` |
| `compile.h/.cpp` | single-TU pipeline (CPU-O2, GPU C, C++, direct-IR, gpu-front fallback, gpu2exe fallback/msvc fallback) plus object-cache hook and route-cache lookup/record | `compile_tu` |
| `main.cpp` | entry point, `GPU2EXE_DRIVER=python` delegation, help, summary/reset modes, pass-through, source loop | `main` |
| `selftest.cpp` | internal parity dump CLI for tests (arg/TU/PCH/COFF) | n/a |
| `build.ps1` | host-only cl build of `<stem>_driver.exe` and `<stem>_driver_selftest.exe` (`-BuildDir`, `-Stem`, `-Force`; incremental up-to-date check) | `cxx/build.ps1 -HostOnly` pattern |

Implemented after main 6e272e9 landed (new files, covered by parity tests):

- `obj_cache.h/.cpp`: `ObjectCacheHook` ports `ObjectCache` (lookup key, manifest schema,
  dependency resolution/content hashes, object copy + atomic replace, LRU eviction,
  cache-hit record) and adds a stat-keyed `.tool_hash_cache.json` sidecar so warm hits
  avoid re-hashing the 24 MB tool binaries and included headers. Key directory names,
  manifest fields (except `created_ns`), and object bytes are cross-compatible with the
  Python driver in both directions. A stat/mtime/size-keyed dependency-manifest shortcut
  under `<cache-base>/gpu2exe_preprocess_cache` restores a cached object straight from
  a manifest lookup (source + tracked header stats, flags, INCLUDE env, mode and tool
  stamp) before the content-keyed object cache path; any mismatch, missing dependency,
  untracked dependency, corrupt manifest or object error removes the manifest and falls
  back to the content-keyed cache/normal `cl /P` pipeline. `GPU2EXE_PP_CACHE=0` skips
  only this stat-keyed shortcut so the content-hash object cache path remains usable.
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
- `route_cache.h/.cpp`: ports `NegativeRouteCache` from main + `562a4a9`
  (`perf/simd-batch-failure`). Only deterministic `gpu2exe_unsupported_simd`
  reasons are recorded after a successful cl fallback (never after a failed
  fallback, strict/no-fallback runs, or when `GPU2EXE_ROUTE_CACHE=0`). The key
  hashes source content, normalized flags, kind, mode bits (`pch`, `gpu_front`,
  `direct_ir`, `normalize_abi`, `show_includes`, `cpu_o2` and sorted `cpu_o2` list),
  `INCLUDE` env and the `gpu2exe`/`front`/`front_gpu` tool path + content hashes.
  Lookup touches entry mtime and validates version/key/reason/source hash; entries
  are written via temp file + `MoveFileExW` replace. Single-source and parallel
  paths share the cache; parallel precomputes lookups before dispatch, skips GPU
  attempts for hits, still runs normal cl /c fallback, and records
  `route_cache_hit=true`. Batch failure matching accepts `gpu2exe: error:` variants,
  quotes, absolute/relative paths and `:`, `(`, `"` delimiters like Python.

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
  the contract `GUARD_HELD` variable (default `GPU2EXE_GUARD_HELD`) is not truthy, the
  driver acquires the same named kernel mutexes as
  `gpu_guard.py`: workspace mutex `<tool>_ws_<sha256(normalized_cwd)[:16]>` then global
  mutex `<tool>_gpu_global`, waiting indefinitely. The receipt JSON in `%TEMP%` is not
  written by the scaffold (mutex semantics and serialization are identical; only
  diagnostic holder reporting is omitted).

## 7. State JSONL schema and summary

- Path: `--state-file`, else the contract `DRIVER_STATE` / `STATE_FILE` variables
  (default `GPU2EXE_DRIVER_STATE` / `GPU2EXE_STATE_FILE`), else
  `<temp>/<tool>_driver/state.jsonl`.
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
- Negative route cache hits emit `route="msvc_fallback"`, `status="MSVC_FALLBACK"`,
  the cached `reason` (`gpu2exe_unsupported_simd`) and `route_cache_hit=true`; cold
  fallback records omit `route_cache_hit`.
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
both drivers' eviction skips non-directory entries. The native dependency-manifest
shortcut stores one JSON manifest per stat key in `gpu2exe_preprocess_cache` with the
tracked source/header `(path, mtime_ns, size)` list, `complete` flag, object entry key,
size and include notes; it validates those stats plus key-encoded flags/env/tool
fingerprint and never replaces the cross-driver object cache entry schema.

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
6. Negative route cache parity with the Python oracle (`GPU2EXE_DRIVER=python`):
   single-source cold/warm and cross-driver cache reads, key invalidation (flags,
   source content, `INCLUDE`, mode flags, tool binary hash), batch cold/warm and
   header-only failure learning, C++ cache hit skipping preprocess/frontend/gpu2exe,
   failed-fallback non-recording, strict bypass and `GPU2EXE_ROUTE_CACHE=0`.

Run (after timing token): `driver\build.ps1`, then
`python tests\win64\test_native_driver.py`.
