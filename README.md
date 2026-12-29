<p align="center"><img src="assets/banner.png" alt="gpu2exe: Compile on the GPU. Run on Windows. CUDA, C, C++ preview, Win64." width="100%"></p>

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
| x86-64 code generation on the GPU | Windows object files (COFF) with unwind data |
| Parallel compilation of many files | Microsoft x64 calling convention, Windows type sizes, stack probes |
| | Linking to `.exe` and `.dll`, Windows headers, error messages with file and line |
| | An optimizer on the GPU, and a background process for Windows |

**Status: experimental.** It is a proof of concept. Do not use it for production builds.

**Help wanted: please send pull requests, as many as you like.** Small ones count too, and you do not need to know
compilers or CUDA. See [Contributing](#contributing).

## C

### Tests

| Program | Check |
|---|---|
| Lua 5.4.7 | Passes Lua's official test suite |
| SQLite 3.47.2 | 17,412 lines of query output and the database file are identical to a clang build |
| TinyCC | Compiles itself twice; both results are identical |
| mbedTLS 2.28.9 | Passes 12 of its self tests, with the same output as a Microsoft build |

`tests/win64` has the project's own tests: calling convention against Microsoft's compiler, language
features, 128-bit arithmetic, command line, and error messages. Random programs and `#if` conditions are compared with
Microsoft's compiler: the last 146 programs, with 30 functions each, all gave the same results.

```powershell
powershell -ExecutionPolicy Bypass -File scripts\test_win64.ps1
python tests\win64\test_cli.py
python tests\win64\test_optimizer.py
```

### Speed

Time from C source files to a finished `.exe`, linking included, on an RTX 3060 Ti and a 6-core
Ryzen 5 5500:

| Project | Files | Lines | gpu2exe | Microsoft `cl /Od` | Microsoft `cl /O2` | TinyCC |
|---|---:|---:|---:|---:|---:|---:|
| Hello world | 1 | 2 | 0.51 s | 0.13 s | 0.13 s | **0.01 s** |
| Lua 5.4.7 | 33 | 23,940 | 0.87 s | 0.59 s | 1.57 s | **0.19 s** |
| mbedTLS 2.28.9 | 97 | 100,220 | **1.11 s** | 1.24 s | 2.96 s | does not build |
| SQLite 3.47.2 | 2 | 293,855 | 0.85 s | 0.85 s | 11.89 s | does not build |

- **Compiling takes about as long as with `cl /Od`** on the larger projects, and longer on the small ones. Small
  programs are a bad fit: of the 0.51 s for "Hello world", the GPU compiles for 0.03 s. Most of the rest is starting up.
- **It is not the fastest C compiler.** TinyCC, on one CPU core, compiles SQLite's main file in 0.11 s;
  gpu2exe needs 0.72 s. (TinyCC could not build two of the projects because it lacks some Windows headers.)

**Staying ready in the background.** `gpu2exe --server-start` keeps CUDA started for the commands that follow:

| Project | Normal | Background, nothing changed | Background, one file changed |
|---|---:|---:|---:|
| Hello world | 0.51 s | 0.09 s | 0.11 s |
| Lua | 0.87 s | 0.33 s | 0.36 s |
| mbedTLS | 1.11 s | 0.40 s | 0.51 s |
| SQLite | 0.85 s | 0.39 s | 0.45 s |

When **every** file has changed, nothing can be skipped and both compilers have to build everything again:

| Project | gpu2exe, background | Microsoft `cl /Od` |
|---|---:|---:|
| Lua | **0.39 s** | 0.62 s |
| mbedTLS | **0.67 s** | 1.34 s |
| SQLite | **0.47 s** | 0.86 s |

The background process uses about 4.5 GB of graphics memory, and up to 7 GB after several large projects. It stops with `--server-stop`, or after 15 minutes without
a compile.

**How fast the resulting programs run:**

| Program | gpu2exe | `cl /Od` | `cl /O2` | TinyCC |
|---|---:|---:|---:|---:|
| Lua | 0.34 s | 0.36 s | **0.20 s** | 0.53 s |
| mbedTLS | 0.25 s | 0.38 s | **0.12 s** | - |
| SQLite | 0.40 s | 0.40 s | **0.23 s** | - |

gpu2exe has an optimizer that runs on the GPU. Its programs are as fast as with `cl /Od` or faster, but still take 1.7 to
2.1 times as long as with `cl /O2`.

These tables were measured before the latest work on the optimizer (small functions placed at their calls, better use of
registers). New measurements will follow.

How this was measured: [docs/benchmarks.md](docs/benchmarks.md).

### Known limits

- C99, C11 and common GNU extensions only.
- The optimizer always runs and is much simpler than that of `cl /O2`. Options such as `-O0` and `-O2` change nothing,
  and `noinline` is ignored.
- It does not reject all invalid C. Test your code with another compiler too.
- Not supported: SSE/AVX intrinsics, computed `goto`, 128-bit division, weak symbols, `u""` and `U""`
  strings, importing variables with `__declspec(dllimport)`, `#pragma comment(lib, ...)`.
  Complex inline assembly needs an external assembler.
- `long` and `int` count as the same type in `_Generic`, and bit-fields are laid out like GCC does,
  which can differ from Microsoft's compiler.
- Unwind data does not restore all registers, so do not rely on exceptions passing through its functions.

### Progress and next steps

| Step | State |
|---|---|
| Stay ready in the background | done |
| Faster and more correct preprocessor | done |
| An optimizer on the GPU | done |
| Small functions placed directly at their calls | done |
| Even faster programs, and errors for more invalid C | next |

Details: [docs/c-progress.md](docs/c-progress.md). To work on the compiler yourself: [docs/development.md](docs/development.md).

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
build\gpu2exe --server-start                              # stay ready: later commands are faster

powershell -ExecutionPolicy Bypass -File cxx\cpp2exe.ps1 hello.cpp -o hello.exe    # C++ preview, one file
```

`gpu2exe --help` lists all options. The standard C headers and the common Windows headers are included.

## Contributing

**Please join in: I would like to get as many pull requests as possible.** Some places to start:

- **Try gpu2exe on your computer** and [open an issue](https://github.com/sebvannistel/gpu2exe/issues) with the result, also
  when everything works. It has only been tested on one PC so far.
- **Send C or C++ code that goes wrong.** Short examples are the easiest to fix.
- **Add a test program**, or make an error message or this documentation clearer.
- **Take a step from the [C list](docs/c-progress.md#next) or the [C++ roadmap](#roadmap).**

No NVIDIA graphics card? The new C++ front end can also be built and tested on the CPU alone.

How to start, and what a pull request needs: [CONTRIBUTING.md](CONTRIBUTING.md).

## License

MIT, see [LICENSE](LICENSE). The original copyright notice and gpucc's commit history are kept.
The headers in `mingw` come from MinGW-w64 and have their own licenses, see
[mingw/README.md](mingw/README.md). gpucc's original documentation is in
[docs/upstream](docs/upstream/README.md).
