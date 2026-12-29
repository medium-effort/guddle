<p align="center"><img src="assets/banner.png" alt="gpu2exe: C code, compiled on the GPU, into native Windows programs" width="100%"></p>

# gpu2exe

> **C++ preview:** As far as I know, the first compiler to translate C++ into machine code on a GPU. Early prototype:
> it supports a small part of C++, goes through C on the GPU, and links on the CPU. Built on
> [gpucc](https://github.com/kklemon/gpucc) by kklemon.
>
> This preview is the start, not the end: the goal is complete C++ on the GPU, and work on it continues now.
> See the [roadmap](#roadmap).

**Compiles C, and a small part of C++, on an NVIDIA GPU into native Windows x64 programs.**

| | State | Command |
|---|---|---|
| **[C](#c)** | Compiles real projects such as Lua and SQLite | `gpu2exe hello.c -o hello.exe` |
| **[C++](#c-preview)** | Preview: small programs only, no standard library yet | `cxx\cpp2exe.ps1 hello.cpp -o hello.exe` |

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

## C

### Tests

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

### Speed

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

### Known limits

- C99, C11 and common GNU extensions only.
- No optimizer. `-O2` is accepted but does nothing.
- It does not reject all invalid C. Test your code with another compiler too.
- Not supported: SSE/AVX intrinsics, computed `goto`, 128-bit division, weak symbols, `u""` and `U""`
  strings, importing variables with `__declspec(dllimport)`, `#pragma comment(lib, ...)`.
  Complex inline assembly needs an external assembler.
- `long` and `int` count as the same type in `_Generic`, and bit-fields are laid out like GCC does,
  which can differ from Microsoft's compiler.
- Unwind data does not restore all registers, so do not rely on exceptions passing through its functions.
- There is no resident mode: every run starts CUDA again.

### Progress and next steps

This work is on a development branch and **not in this version yet**:

| Step | State |
|---|---|
| Stay ready in the background: SQLite in about 0.3 s instead of 0.8 s | done, will be merged |
| Faster preprocessor, with several mistakes corrected that this version still has | done, will be merged |
| An optimizer on the GPU, so that programs run about as fast as with `cl /Od` | **being worked on now**: first results are good, but one of the last 20 random test programs gave a wrong result |
| New measurements for all of this | after the optimizer |

Details, first measurements and the plan for the coming days: [docs/c-progress.md](docs/c-progress.md).

## C++ (preview)

A `.cpp` file becomes C on the GPU, and gpu2exe turns that C into machine code, also on the GPU. The CPU reads the
file, starts each step, puts the pieces of C in order and links the program.

**Works in small programs:** classes, constructors and destructors, overloads, operators, virtual functions,
templates, `auto`, range-based `for`, `new` and `delete`.

**Does not work yet:** `<vector>`, `<iostream>` and the rest of the C++ standard library, namespaces, lambdas,
exceptions, and most larger programs.

### Roadmap

**The goal is complete C++, compiled on the GPU:** ordinary programs that use Microsoft's real `<vector>` and
`<iostream>`, not only small examples.

The preview was built to find out if this is possible. A new front end, made for the whole language, is being built
now in `cxx/front`:

| Step | State |
|---|---|
| Read every declaration of Microsoft's `<vector>` in parallel on the GPU | done, 11,568 declarations |
| Namespaces, templates and constants | done for types and constants: 10,220 questions about `<type_traits>` get the same answers as from Microsoft's compiler |
| Choosing functions, constructors, `constexpr` functions, and writing programs with the new front end | **being worked on now** |
| Microsoft's `<vector>` | next milestone |
| Straight to machine code on the GPU, without C in between | after `<vector>` |
| Exceptions, lambdas, and Microsoft's class layout and function names | planned |
| Microsoft's `<iostream>` | planned |
| Larger, existing C++ projects | planned |

This is hard, and the order can change. A step only counts as done when its results match Microsoft's compiler.

### Tests

Each program is also built with Microsoft's compiler, and the output must be identical.

| Program in `cxx/tests` | What it checks | Result |
|---|---|---|
| `a_overload` | Choosing between functions with the same name | identical |
| `b_class` | Classes, constructors, operators | identical |
| `c_raii` | Destructors run at the right moment | identical |
| `d_virtual` | Virtual functions | identical |
| `e_template` | Templates: a growing array, sorting, pairs, recursion | identical |
| `f_smart` | A small smart pointer | identical |
| `g_gen20` | A generated program with 20 types | identical |
| `x_ambig`, `x_nomatch` | Invalid C++ | refused, with a message |

```powershell
python cxx\test.py
```

These are small programs written for this project. No existing C++ project has been compiled yet.
How it works, the next steps and speed measurements: [cxx/README.md](cxx/README.md).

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

For the C++ preview, also run:

```powershell
powershell -ExecutionPolicy Bypass -File cxx\build.ps1
```

The first script takes a few minutes and creates `build\gpu2exe.exe`. Keep it inside this folder: it uses the
headers in `include` and `mingw`.

## Use it

```powershell
build\gpu2exe hello.c -o hello.exe                       # one file
build\gpu2exe src\*.c -Iinclude -DNDEBUG -o app.exe      # many files
build\gpu2exe window.c -mwindows -luser32 -lgdi32        # Windows program without a console
build\gpu2exe -shared plugin.c -o plugin.dll             # DLL
build\gpu2exe -c a.c b.c                                 # only object files, for Microsoft's linker

powershell -ExecutionPolicy Bypass -File cxx\cpp2exe.ps1 hello.cpp -o hello.exe    # C++ preview, one file
```

`gpu2exe --help` lists all options. The standard C headers and the common Windows headers are included.

## License

MIT, see [LICENSE](LICENSE). The original copyright notice and gpucc's commit history are kept.
The headers in `mingw` come from MinGW-w64 and have their own licenses, see
[mingw/README.md](mingw/README.md). gpucc's original documentation is in
[docs/upstream](docs/upstream/README.md).
