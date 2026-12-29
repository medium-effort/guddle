<p align="center"><img src="assets/banner.png" alt="gpu2exe: C code, compiled on the GPU, into native Windows programs" width="100%"></p>

# gpu2exe

**Compiles C on an NVIDIA GPU into native Windows x64 programs.**

```
gpu2exe hello.c -o hello.exe
```

> **Based on [gpucc](https://github.com/kklemon/gpucc) by Kristian Klemon (kklemon).** The compiler
> itself, from preprocessing to machine code on the GPU, is kklemon's work. gpu2exe adds the Windows part.
> It is an independent project, not an official version of gpucc.

| From gpucc | Added by gpu2exe |
|---|---|
| GPU preprocessor, lexer and parser | Native Windows build (nvcc + MSVC, no WSL) |
| GPU register allocation and x86-64 code generation | Windows object files (COFF) with unwind data |
| Parallel compilation of many files | Microsoft x64 calling convention, Windows type sizes, stack probes |
| | Linking to `.exe` and `.dll`, Windows headers, error messages with file and line |

**Status: experimental.** It is a proof of concept. Do not use it for production builds.

## Speed

Time from C source files to a finished `.exe`, linking included, on an RTX 3060 Ti and a 6-core
Ryzen 5 5500:

| Project | Files | Lines | gpu2exe | Microsoft `cl /Od` | Microsoft `cl /O2` | TinyCC |
|---|---:|---:|---:|---:|---:|---:|
| Hello world | 1 | 2 | 0.50 s | 0.13 s | 0.13 s | **0.01 s** |
| Lua 5.4.7 | 33 | 23,940 | 0.91 s | 0.61 s | 1.69 s | **0.19 s** |
| mbedTLS 2.28.9 | 97 | 100,220 | **1.09 s** | 1.31 s | 3.12 s | does not build |
| SQLite 3.47.2 | 2 | 293,855 | **0.85 s** | 0.96 s | 12.61 s | does not build |

- **The fair comparison is `cl /Od`** (optimization off), because gpu2exe has no real optimizer. There it
  is slightly faster on the larger projects and slower on the small ones.
- **It is not the fastest C compiler.** TinyCC, on one CPU core, compiles SQLite's main file in 0.11 s;
  gpu2exe needs 0.73 s. (TinyCC could not build two of the projects because it lacks some Windows headers.)
- **Small programs are a bad fit.** Of the 0.50 s for "Hello world", the GPU compiles for 0.03 s. Most of
  the rest is starting up.
- **The programs it makes are slower:** they take 1.5 to 2.4 times as long as with `cl /Od`, and 3 to 4.5
  times as long as with `cl /O2`.

How this was measured, and the speed of the resulting programs: [docs/benchmarks.md](docs/benchmarks.md).

## What you need

- Windows 11, 64-bit (Windows 10 has not been tested)
- An NVIDIA GPU with a current driver
- [CUDA Toolkit](https://developer.nvidia.com/cuda-downloads), to build gpu2exe
- Visual Studio 2022 or its free [Build Tools](https://visualstudio.microsoft.com/downloads/) with
  "Desktop development with C++". gpu2exe uses its linker and C library.

So far it has only been tested on one computer: Windows 11, RTX 3060 Ti (8 GB), CUDA 12.8, Visual Studio 2022.

## Build it

```powershell
git clone https://github.com/sebvannistel/gpu2exe
cd gpu2exe
powershell -ExecutionPolicy Bypass -File scripts\build_windows.ps1
```

This takes a few minutes and creates `build\gpu2exe.exe`. Keep it inside this folder: it uses the
headers in `include` and `mingw`.

## Use it

```powershell
build\gpu2exe hello.c -o hello.exe                       # one file
build\gpu2exe src\*.c -Iinclude -DNDEBUG -o app.exe      # many files
build\gpu2exe window.c -mwindows -luser32 -lgdi32        # Windows program without a console
build\gpu2exe -shared plugin.c -o plugin.dll             # DLL
build\gpu2exe -c a.c b.c                                 # only object files, for Microsoft's linker
```

`gpu2exe --help` lists all options. The standard C headers and the common Windows headers are included.

## What has been tested

| Program | Check |
|---|---|
| Lua 5.4.7 | Passes Lua's official test suite |
| SQLite 3.47.2 | 17,412 lines of query output and the database file are identical to a clang build |
| TinyCC | Compiles itself twice; both results are identical |
| mbedTLS 2.28.9 | Passes 12 of its self tests, with the same output as a Microsoft build |

`tests/win64` has the project's own tests: calling convention against Microsoft's compiler, language
features, 128-bit arithmetic, command line, and error messages.

```powershell
powershell -ExecutionPolicy Bypass -File scripts\test_win64.ps1
python tests\win64\test_cli.py
```

## Known limits

- C99, C11 and common GNU extensions only. No C++.
- No optimizer. `-O2` is accepted but does nothing.
- It does not reject all invalid C. Test your code with another compiler too.
- Not supported: SSE/AVX intrinsics, computed `goto`, 128-bit division, weak symbols, `u""` and `U""`
  strings, importing variables with `__declspec(dllimport)`, `#pragma comment(lib, ...)`.
  Complex inline assembly needs an external assembler.
- `long` and `int` count as the same type in `_Generic`, and bit-fields are laid out like GCC does,
  which can differ from Microsoft's compiler.
- Unwind data does not restore all registers, so do not rely on exceptions passing through its functions.
- There is no resident mode: every run starts CUDA again.

## License

MIT, see [LICENSE](LICENSE). The original copyright notice and gpucc's commit history are kept.
The headers in `mingw` come from MinGW-w64 and have their own licenses, see
[mingw/README.md](mingw/README.md). gpucc's original documentation is in
[docs/upstream](docs/upstream/README.md).
