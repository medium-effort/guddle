# guddle

**guddle** is an experimental Windows-first fork of [gpu2exe](https://github.com/sebvannistel/gpu2exe), built on upstream [kklemon/gpucc](https://github.com/kklemon/gpucc). Its goal is to compile Godot GDExtension projects and Godot engine source faster than a CPU-only compiler on Windows.

Status: **experimental**. This fork may be unmaintained at any time. Default binaries keep the upstream `gpu2exe` name; see [Naming and fork status](#naming-and-fork-status).

## 1. Status and scope

- C compiler: production-oriented Windows x64 COFF path used by Godot GDExtension builds.
- Hybrid compiler driver (`build\gpu2exe_driver.exe`, default): native host-only `cl.exe` drop-in wrapper that routes C/C++ TUs through the GPU compiler and falls back to MSVC. The Python implementation (`scripts/compiler_driver.py`) remains as the reference/oracle behind the explicit `GPU2EXE_DRIVER=python` escape.
- C++ front end: **preview subset**. Real GDExtension and Godot engine code compiles in practice, but C++ coverage is not complete.
- Direct IR (`front --ir-bundle` / `gpu2exe --from-ir`): available, but end-to-end startup parity is still under debug — treat as experimental.
- Shared-header PCH (`--pch`, opt-in): works. Mode d, 4 jobs: 98.5s with PCH vs 125.4s without (about 26.9s saved).
- Verified Godot GDExtension build: 72-TU `godot-directstorage-extension` builds with the hybrid driver (mode d); gdextest passes `702/0/127`.
- `hello.c` smoke and portable self-install work.

## 2. What it does

- Compiles C to native Windows x64 executables and COFF objects on an NVIDIA GPU.
- Wraps `cl.exe` for Godot/SCons builds through the hybrid compiler driver (`build\gpu2exe_driver.exe`; Python fallback `scripts/compiler_driver.py` via `GPU2EXE_DRIVER=python`).
- Provides a CPU/GPU C++17 preview front end (`cxx/front`) that lowers C++ to C, then runs the GPU compiler.
- Provides optional PCH snapshots for shared headers and optional CPU/GPU work-stealing.

## 3. Requirements

- Windows 10/11 x64.
- CPU with AVX2.
- NVIDIA GPU with a working driver.
- Visual Studio 2022 or Build Tools with the C++ workload.
- Python 3 for tests, build helper scripts, and the optional `GPU2EXE_DRIVER=python` reference driver fallback. Using the shipped hybrid compiler driver does not require Python.
- To build guddle itself: CUDA Toolkit 12.8 (CUDA 13 drops `sm_61` support). A minimal toolkit with `nvcc`, `nvlink`, headers and libraries is enough; `cuobjdump`/`nvdisasm` are only needed for the optional `tests/win64/check_kernels.py` (which fails on a minimal install with "Could not find executable file 'nvdisasm'"). Runtime use does not need the CUDA Toolkit (driver only).
- Tested hardware: GTX 1050 Ti, `sm_61`, 4 GB VRAM, MSVC 14.50, Windows SDK 10.0.26100.

## 4. Quick start: Godot GDExtension build

Use the hybrid compiler driver as a `cl.exe` replacement in your SCons/Godot build (default native path):

```powershell
build\gpu2exe_driver.exe --fallback-msvc --jobs 4 --gpu-batch-size 64 --work-steal --pch --verbose --work-dir .\build\work <cl args>
build\gpu2exe_driver.exe --summary --state-file <state.jsonl>
```

Typical Godot GDExtension flags are preserved and normalized by the driver (CRT choice, iterator debug level, `/utf-8`).

The Python reference driver stays available for bisect/parity behind an explicit escape (this requires Python 3):

```powershell
$env:GPU2EXE_DRIVER = "python"
build\gpu2exe_driver.exe <cl args>                     # delegates to scripts\compiler_driver.py
python scripts\compiler_driver.py <cl args>            # direct oracle entry, same escape honored
$env:GPU2EXE_DRIVER = "native"                         # or remove it; native is the default
```

`python scripts\compiler_driver.py <cl args>` with no escape delegates to the built native driver by default. `GPU2EXE_DRIVER=python` selects the Python oracle in either entry point.

## 5. Build from source

GPU build:

```powershell
powershell -ExecutionPolicy Bypass -File scripts\build_windows.ps1 -Arch sm_61
```

CPU-only front-end iteration:

```powershell
powershell -ExecutionPolicy Bypass -File cxx\build.ps1 -HostOnly
```

The normal GPU build also builds the host-only hybrid compiler driver with `cl.exe` (no nvcc needed for the driver; `driver\build.ps1` can be run directly for fast driver-only iteration).

Useful flags:

- `scripts/build_windows.ps1`: `-Arch`, `-Clean`, `-Jobs`, `-Only`, `-ExeName`, `-List`, `-NoCard`, `-NoGlobalGuard`
- `cxx/build.ps1`: `-Arch`, `-HostOnly`, `-Name`, `-NoGlobalGuard`, `-Stem`
- `driver/build.ps1`: `-BuildDir`, `-Stem`, `-Force`

Tool layout comes from one stem (`-ExeName` or `GPU2EXE_TOOL_NAME`; default `gpu2exe`). `scripts/toolchain_paths.py` derives all artifact roles from it and `scripts/write_build_manifest.py` records them in `build/build-manifest.json` under `roles`:

| Role | Default | Renamed stem `mytool` |
|---|---|---|
| tool/compiler exe | `gpu2exe.exe` | `mytool.exe` |
| hybrid compiler driver | `gpu2exe_driver.exe` | `mytool_driver.exe` |
| front | `front.exe` | `mytool_front.exe` |
| front_cpu | `front.cpu.exe` | `mytool_front_cpu.exe` |
| runtime library | `gpu2exe_rt.lib` | `mytool_rt.lib` |

The default names stay upstream-compatible. A renamed build propagates every role through the manifest; install/verify and runtime discovery read those roles instead of assuming fixed filenames. Legacy `GPU2EXE_EXE_NAME` and `GPU2EXE_RT_LIB_NAME` env vars remain accepted as backward-compatible aliases, not as the configuration mechanism.

## 6. Install / uninstall

Portable self-install:

```powershell
gpu2exe install [--prefix <dir>] [--no-path]
gpu2exe uninstall [--prefix <dir>] [--no-path]
```

Default folder: `%LOCALAPPDATA%\Programs\<stem>`. Each install writes `install-manifest.txt` and, when present, `build-manifest.json`.

Install copies the manifest role artifacts (`tool`, `<stem>_driver.exe`, front/front_cpu role binaries, runtime library) plus `include\`, `mingw\`, `compiler_driver.py`, `toolchain_paths.py`, `tool_env.py` and `env_contract.json`. `install --help` names the computed driver file for the executable being installed; renamed tools such as `mytool.exe` install `mytool_driver.exe` and their manifest role binaries. The installed default path runs `mytool_driver.exe` without Python; `GPU2EXE_DRIVER=python` (or the renamed canonical driver variable) is the optional Python fallback.

## 7. Using the hybrid compiler driver

`build\gpu2exe_driver.exe` (role name from `build-manifest.json`) is the default `cl.exe` drop-in. `scripts/compiler_driver.py` is the Python reference/oracle implementation, selected only with `GPU2EXE_DRIVER=python`. Options include:

- `--jobs N`, `--gpu-batch-size N`
- `--from-ir-batch-max N`, `--from-ir-batch-wait-ms N` (direct-IR manifest batching; max default 8, 0/1 disables)
- `--strict`, `--no-fallback`
- `--direct-ir`
- `--pch`
- `--work-steal`, `--cpu-steal`, `--steal-min-bytes N`
- `--state-file <file>`, `--summary`, `--verbose`
- `--no-guard`

Driver tool discovery order (each role independently):

1. Explicit CLI options: `--gpu2exe`, `--front`, `--front-gpu`, `--cl`.
2. Environment overrides from `scripts/env_contract.json`: with the default tool name `gpu2exe` the canonical names are `GPU2EXE_EXE` (plus legacy `GPU2EXE`), `GPU2EXE_FRONT_CPU` / `GPU2EXE_FRONT` / `GPU2EXE_FRONT_EXE`, `GPU2EXE_FRONT_GPU` / `GPU2EXE_GPU_FRONT_EXE` / `GPU2EXE_GPU_FRONT`, and `GPU2EXE_CL` / `GPU2EXE_CL_EXE`.
3. Manifest roles from `build-manifest.json` beside the running driver, resolved in the driver's own directory (with repository `build\` fallback).
4. Names derived from the driver executable's own stem (for example `mytool_driver.exe` -> `mytool.exe`, `mytool_front.exe`, `mytool_front_cpu.exe`; default `gpu2exe_driver.exe` -> `front.exe`, `front.cpu.exe`, `gpu2exe.exe`).
5. `PATH`.

### Environment contract

`scripts/env_contract.json` is the single source of truth for the default tool name and environment variable names. `scripts/tool_env.py` resolves them for Python, and `scripts/gen_tool_env.py` regenerates `driver/tool_env_generated.h` before C++ builds. Changing `default_tool_name` in the JSON is a one-line change; rebuilds regenerate the header.

- Tool name: fixed bootstrap `GPUCC_CPP_DESCENDANT_TOOL_NAME` (value = tool name), then legacy `GPU2EXE_TOOL_NAME`, then `default_tool_name` (`gpu2exe` today).
- Canonical prefix: uppercase the tool name, replace non-alphanumeric runs with `_`, trim, append `_`. Examples: `gpu2exe` -> `GPU2EXE_`, `guddle` -> `GUDDLE_`, `my-tool` -> `MY_TOOL_`.
- Every tool/upstream variable is `<PREFIX><SUFFIX>` (for example `ROOT`, `DRIVER`, `OBJ_CACHE_*`, `PP_CACHE`, `ROUTE_CACHE`, `SERVER`, `SERVER_MICROBATCH_MS`, `COMDAT_MEMO*`, `PASSES`, `TRACE`). Upstream `GPUCC_*` names and old `GPU2EXE_*` names are accepted as legacy aliases where declared in the contract.
- Fixed OS/toolchain variables stay literal (`PATH`, `TMP`, `TEMP`, `TMPDIR`, `INCLUDE`, `LIB`, `LIBPATH`, `CL`, etc.).
- Server-forwarded variables and cache-key variables come from contract metadata. Client and `server_start` scoped variables are forwarded per request; startup-scoped variables stay fixed in the server process. Cache keys include every `cache_key=true` variable (including server/memo/microbatch/passes toggles); `server_start` variables are part of the server config identity and an explicit mismatch starts a replacement server with the client's environment.

Set `GPU2EXE_DRIVER=python` to run the Python reference driver for parity/bisect; the default is the native hybrid compiler driver (`GPU2EXE_DRIVER=native` may also be set explicitly).

A persistent negative route cache is enabled by default under `<work_dir>\gpu2exe_route_cache`. Deterministic `gpu2exe_unsupported_simd` and `gpu2exe_limit` rejections are recorded only after a successful `cl.exe` fallback, keyed by source content, normalized flags, mode flags, `INCLUDE`, contract cache-key variables and `gpu2exe`/`front`/`front_gpu` tool path plus binary hashes. A later matching TU skips repeated GPU attempts, still runs the normal `cl /c` fallback and records `route_cache_hit=true`; strict/no-fallback ignores the cache and `GPU2EXE_ROUTE_CACHE=0` disables it.

For `--direct-ir`, compile-only `--from-ir` requests automatically use and, when absent, quietly start the resident gpu2exe background server. The auto-started server stops after 2 idle minutes (the manual `--server-start` option keeps its 15-minute idle timeout), accounts its high-water IR workspace against the GPU VRAM budget, releases that workspace after a short idle period, and releases cached VFS/PCH pools on low-VRAM cards before direct-IR work. No manual `--server-start` is required. Set `GPU2EXE_SERVER=0` to disable automatic server use and force local processes; if the server cannot start or a request fails, compilation falls back to a local process. The server coalesces concurrent single-TU compile-only `--from-ir` clients for a short window (default 10 ms; `--server-microbatch-ms <n>` or `GPU2EXE_SERVER_MICROBATCH_MS`, 0 disables) and runs their bundles in one GPU optimize/lower wave before returning each object to its client. It also keeps a bounded in-memory memo of compiled weak COMDAT functions across requests (enabled by default; `GPU2EXE_COMDAT_MEMO=0` disables it; budget via `GPU2EXE_COMDAT_MEMO_MB`). Server pipe identity includes the build (tool timestamp, size, build manifest) and contract `server_start` configuration (microbatch, memo, and pass settings), so rebuilding or starting with different startup settings replaces the server of this build instead of reusing it; `--server-stop` stops every configuration of the current build.

## 8. Using gpu2exe directly

Common CLI options:

- `-o <file>`, `-c`
- `--outdir <dir>`
- `-I <dir>`, `-D <name>`
- `-shared`, `-mwindows`
- `-l <lib>`, `-L <dir>`
- `-std=c99`, `-std=c++17` (front-end path)
- `--from-ir <bundle>`
- `--from-ir-list <manifest>`, `--from-ir-status <file>` (compile-only GXIRLIST1 TSV batch)
- `--server-start`, `--server-stop`, `--server-microbatch-ms <n>`
- `--info`, `--profile`, `--version`

Front-end (`front.exe` / `front.cpu.exe`) options include `--cpu`, `--all`, `--export-all`, `--tokens`, `--ir`, `--ir-bundle`, `--emit-pch`, `--use-pch`.

## 9. Tests and verification

- `tests/win64/test_cli.py`
- `tests/win64/test_install.py`
- `tests/win64/test_env_contract.py`
- `tests/win64/test_hybrid_driver.py`
- `tests/win64/test_optimizer.py`
- `cxx/test.py`, `cxx/test_meta.py`, `cxx/test_front_pch.py`

Run CPU-first for front-end changes:

```powershell
cxx\build.ps1 -HostOnly
python cxx\test_front_pch.py
python tests\win64\test_hybrid_driver.py
```

## 10. Performance

Keep upstream and fork-measured numbers separate.

- TODO: upstream gpu2exe baseline numbers (not yet re-measured here).
- Fork-measured: mode d, 4 jobs, 72 TUs: 98.5s with PCH vs 125.4s without PCH (~26.9s saved).

## 11. Packaging and release

```powershell
powershell -ExecutionPolicy Bypass -File scripts\package_release.ps1
```

The package includes the manifest role artifacts (`build\gpu2exe.exe`, `build\gpu2exe_driver.exe`, `build\front.exe`, `build\front.cpu.exe`, `build\gpu2exe_rt.lib`), `build\build-manifest.json`, and `scripts\compiler_driver.py`, `scripts\toolchain_paths.py`, `scripts\tool_env.py`, `scripts\env_contract.json`, `scripts\gpu_guard.py` for the optional Python fallback; verify the produced zip before release.

## 12. Repository layout

- `src/` - gpu2exe compiler and self-install
- `driver/` - host-only hybrid compiler driver (default shipped driver)
- `cxx/` - C++ front end and tests
- `scripts/` - build, Python reference driver, packaging, toolchain layout
- `tests/win64/` — Windows tests
- `include/`, `mingw/` — headers used by self-install and compilation

## 13. Naming and fork status

- This is an independent fork. Default artifact names remain `gpu2exe` / `gpu2exe_rt.lib`, for now.
- `scripts/env_contract.json` owns the default tool name; `scripts/toolchain_paths.py` derives renamed artifacts and `scripts/tool_env.py` resolves environment names.
- Upstream attribution: kklemon/gpucc and sebvannistel/gpu2exe.

## 14. Contributing and support

- Report issues on this fork's repository. There are no guaranteed response or maintenance commitments.
- Keep changes focused and Windows-first unless cross-platform behavior is explicitly in scope.

## 15. Upstream attribution

guddle builds on `kklemon/gpucc` and `sebvannistel/gpu2exe`. Upstream code remains MIT-licensed; preserve attribution and license text.

## 16. License

MIT. See `LICENSE`.