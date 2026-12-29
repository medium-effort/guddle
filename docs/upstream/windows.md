> This is a document of the original project, [gpucc](https://github.com/kklemon/gpucc) by kklemon. It describes
> gpucc, not gpu2exe: the commands and measurements here do not apply to gpu2exe.

# Windows

`gpucc` builds and runs natively on Windows with nvcc + MSVC. Only the host driver is ported: the GPU pipeline is unchanged, and `gpucc.exe` still produces **x86-64 Linux ELF64 objects (SysV ABI)**, exactly as on Linux. Windows PE/COFF output and the Microsoft x64 ABI are not supported.

Tested on Windows 11, an RTX 3060 Ti (`sm_86`, 8 GB), CUDA 12.8 and Visual Studio 2022 Build Tools (MSVC 14.43).

## Requirements

- NVIDIA GPU, `sm_75` or newer, with a current driver
- CUDA Toolkit 12.x (`nvcc`)
- Visual Studio 2022 or its Build Tools, with the *Desktop development with C++* workload
- To link what gpucc produces: a Linux-targeting toolchain such as [Zig](https://ziglang.org) (`pip install ziglang`), which bundles Linux headers, libc and an ELF linker

## Build

From a normal PowerShell prompt (the script locates MSVC and the CUDA Toolkit itself):

```powershell
powershell -ExecutionPolicy Bypass -File scripts\build_windows.ps1    # -> build\gpucc.exe
```

The GPU architecture is detected with `nvidia-smi`; override it with `-Arch sm_89`. Expect the first build to take a while: on a 6-core Ryzen 5 5500 the two backend units (`arch_abc`, `arch_d`) need about 10–12 minutes, nearly all of it in `ptxas`.

## Compiling your own code

There are no Linux system headers on Windows, so point gpucc at a libc's headers. With Zig's bundled musl (`zig env` shows `lib_dir`):

```powershell
$L = "<zig lib_dir>\libc\include"
$sys = "-idirafter", "$L\x86_64-linux-musl", "-idirafter", "$L\generic-musl", "-idirafter", "$L\any-linux-any"

# Objects only
build\gpucc.exe @sys -c foo.c bar.c --outdir objs

# Compile and link a static Linux executable
$env:GPUCC_CC = "zig cc -target x86_64-linux-musl -static"
build\gpucc.exe @sys hello.c -o hello
```

- `-idirafter <dir>` (new, as in GCC) appends a search directory after gpucc's builtin headers, the same place `/usr/include` has on Linux.
- `GPUCC_CC` sets the linker driver (default `cc`) plus leading arguments; it works on Linux too. Double quotes group a path with spaces.
- `GPUCC_AS` sets the assembler for the rare inline-asm fallback that Linux sends to `/usr/bin/as` (it receives `-o out.o in.s`), e.g. `zig cc -target x86_64-linux-musl -c -x assembler`.

## Results on an RTX 3060 Ti (cold process, no daemon)

| Codebase | gpucc `GPU_Total` | gpucc process wall | clang `-O0` (Zig 0.17, Ryzen 5 5500, 12 jobs) | Check |
|---|---:|---:|---:|---|
| SQLite 3.47.2 amalgamation + shell (294K LOC) | ~108 ms | ~0.55 s | ~7.9 s | SQL workload output byte-identical to the clang build |
| Lua 5.4.7 (33 files, 24K LOC) | ~76 ms | ~0.6 s | ~3.4 s | Test script output byte-identical to the clang build |

Process wall includes CUDA start-up (no daemon on Windows yet); clang's time includes Zig's per-process start-up. The resulting Linux executables were run in a Unicorn-based x86-64 emulator, since Windows cannot execute them directly. The three `make test` suites pass the same way.

## Limitations on Windows

- **No daemon mode** (`--daemon`, `--client`, `GPUCC_DAEMON`): it relies on Unix sockets, `fork` and `memfd`.
- Paths are normalised to forward slashes internally (`C:/src/foo.c`), and drive-letter paths are treated as absolute.
- `stat` modification times have 1-second resolution, which only matters for daemon-mode cache checks.
