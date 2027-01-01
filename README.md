# guddle

**guddle** is an experimental Windows-first fork of [gpu2exe](https://github.com/sebvannistel/gpu2exe), built on upstream [kklemon/gpucc](https://github.com/kklemon/gpucc). Its goal is to compile Godot GDExtension projects and Godot engine source faster than a CPU-only compiler on Windows.

Status: **experimental**. This fork may be unmaintained at any time. Default binaries keep the upstream `gpu2exe` name; see [Naming and fork status](#naming-and-fork-status).

## 1. Status and scope

- C compiler: production-oriented Windows x64 COFF path used by Godot GDExtension builds.
- Hybrid driver (`scripts/compiler_driver.py`): `cl.exe` drop-in wrapper that routes C/C++ TUs through the GPU compiler and falls back to MSVC.
- C++ front end: **preview subset**. Real GDExtension and Godot engine code compiles in practice, but C++ coverage is not complete.
- Direct IR (`front --ir-bundle` / `gpu2exe --from-ir`): available, but end-to-end startup parity is still under debug — treat as experimental.
- Shared-header PCH (`--pch`, opt-in): works. Mode d, 4 jobs: 98.5s with PCH vs 125.4s without (about 26.9s saved).
- Verified Godot GDExtension build: 72-TU `godot-directstorage-extension` builds with the hybrid driver (mode d); gdextest passes `702/0/127`.
- `hello.c` smoke and portable self-install work.

## 2. What it does

- Compiles C to native Windows x64 executables and COFF objects on an NVIDIA GPU.
- Wraps `cl.exe` for Godot/SCons builds through `scripts/compiler_driver.py`.
- Provides a CPU/GPU C++17 preview front end (`cxx/front`) that lowers C++ to C, then runs the GPU compiler.
- Provides optional PCH snapshots for shared headers and optional CPU/GPU work-stealing.

## 3. Requirements

- Windows 10/11 x64.
- CPU with AVX2.
- NVIDIA GPU with a working driver.
- Visual Studio 2022 or Build Tools with the C++ workload.
- Python 3 for the hybrid driver and tests.
- To build guddle itself: CUDA Toolkit 12.8 (CUDA 13 drops `sm_61` support). A minimal toolkit with `nvcc`, `nvlink`, headers and libraries is enough; `cuobjdump`/`nvdisasm` are only needed for the optional `tests/win64/check_kernels.py` (which fails on a minimal install with "Could not find executable file 'nvdisasm'"). Runtime use does not need the CUDA Toolkit (driver only).
- Tested hardware: GTX 1050 Ti, `sm_61`, 4 GB VRAM, MSVC 14.50, Windows SDK 10.0.26100.

## 4. Quick start: Godot GDExtension build

Use the hybrid driver as a `cl.exe` replacement in your SCons/Godot build:

```powershell
python scripts\compiler_driver.py --fallback-msvc --jobs 4 --gpu-batch-size 64 --work-steal --pch --verbose --work-dir .\build\work <cl args>
python scripts\compiler_driver.py --summary --state-file <state.jsonl>
```

Typical Godot GDExtension flags are preserved and normalized by the driver (CRT choice, iterator debug level, `/utf-8`).

## 5. Build from source

GPU build:

```powershell
powershell -ExecutionPolicy Bypass -File scripts\build_windows.ps1 -Arch sm_61
```

CPU-only front-end iteration:

```powershell
powershell -ExecutionPolicy Bypass -File cxx\build.ps1 -HostOnly
```

Useful flags:

- `scripts/build_windows.ps1`: `-Arch`, `-Clean`, `-Jobs`, `-Only`, `-ExeName`, `-List`, `-NoCard`, `-NoGlobalGuard`
- `cxx/build.ps1`: `-Arch`, `-HostOnly`, `-Name`, `-NoGlobalGuard`

Tool names can be overridden without editing code:

```powershell
$env:GPU2EXE_TOOL_NAME = "mytool"
$env:GPU2EXE_EXE_NAME = "mytool.exe"
$env:GPU2EXE_RT_LIB_NAME = "mytool_rt.lib"
```

## 6. Install / uninstall

Portable self-install:

```powershell
gpu2exe install [--prefix <dir>] [--no-path]
gpu2exe uninstall [--prefix <dir>] [--no-path]
```

Default folder: `%LOCALAPPDATA%\Programs\<stem>`. Each install writes `install-manifest.txt` and, when present, `build-manifest.json`.

## 7. Using the hybrid driver

`scripts/compiler_driver.py` is a `cl.exe` drop-in. Options include:

- `--jobs N`, `--gpu-batch-size N`
- `--strict`, `--no-fallback`
- `--direct-ir`
- `--pch`
- `--work-steal`, `--cpu-steal`, `--steal-min-bytes N`
- `--state-file <file>`, `--summary`, `--verbose`
- `--no-guard`

Tool discovery uses `--gpu2exe`, `--front`, `--cl`, then `GPU2EXE`, `GPU2EXE_FRONT`, `GPU2EXE_GPU_FRONT`, `GPU2EXE_CL`.

## 8. Using gpu2exe directly

Common CLI options:

- `-o <file>`, `-c`
- `--outdir <dir>`
- `-I <dir>`, `-D <name>`
- `-shared`, `-mwindows`
- `-l <lib>`, `-L <dir>`
- `-std=c99`, `-std=c++17` (front-end path)
- `--server-start`, `--server-stop`
- `--info`, `--profile`, `--version`

Front-end (`front.exe` / `front.cpu.exe`) options include `--cpu`, `--all`, `--export-all`, `--tokens`, `--ir`, `--ir-bundle`, `--emit-pch`, `--use-pch`.

## 9. Tests and verification

- `tests/win64/test_cli.py`
- `tests/win64/test_install.py`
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

Note: the current package script does not yet include `front.cpu.exe` or `compiler_driver.py`; verify the produced zip before release.

## 12. Repository layout

- `src/` — gpu2exe compiler
- `cxx/` — C++ front end and tests
- `scripts/` — build, hybrid driver, packaging, toolchain paths
- `tests/win64/` — Windows tests
- `include/`, `mingw/` — headers used by self-install and compilation
- `.agents/` — agent/worktree metadata (not part of the shipped product)

## 13. Naming and fork status

- This is an independent fork. Default artifact names remain `gpu2exe` / `gpu2exe_rt.lib`, for now.
- `scripts/toolchain_paths.py` supports renaming via environment variables.
- Upstream attribution: kklemon/gpucc and sebvannistel/gpu2exe.

## 14. Contributing and support

- Report issues on this fork's repository. There are no guaranteed response or maintenance commitments.
- Keep changes focused and Windows-first unless cross-platform behavior is explicitly in scope.

## 15. Upstream attribution

guddle builds on `kklemon/gpucc` and `sebvannistel/gpu2exe`. Upstream code remains MIT-licensed; preserve attribution and license text.

## 16. License

MIT. See `LICENSE`.