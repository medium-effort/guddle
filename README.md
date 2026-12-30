<p align="center"><img src="assets/banner.png" alt="gpu2exe: Compile on the GPU. Run on Windows. CUDA, C, C++ preview, Win64." width="100%"></p>

# gpu2exe

> **C++ preview:** As far as I know, the first compiler to translate C++ into machine code on a GPU. Early prototype:
> it supports a small part of C++, goes through C on the GPU, and links on the CPU. Built on
> [gpucc](https://github.com/kklemon/gpucc) by kklemon.
>
> This preview is the start, not the end: the goal is complete C++ on the GPU, and work on it continues now.
> See the [roadmap](#roadmap).

**gpu2exe compiles C and a subset of C++ on an NVIDIA GPU into native Windows x64 programs.**

The C++ part is a preview. It compiles small programs that use Microsoft's real `<vector>`, `<string>`, `<map>`,
`<memory>`, `<algorithm>`, `<functional>` and `<variant>`. `<iostream>` and exceptions do not work yet.
[Try it](#use-it) or see the [roadmap](#roadmap).

| | State | Command |
|---|---|---|
| **[C](#c)** | Compiles real projects such as Lua and SQLite | `gpu2exe hello.c -o hello.exe` |
| **[C++](#c-preview)** | Preview: small programs, with much of the standard library | `cxx\cpp2exe.ps1 hello.cpp -o hello.exe` |

> kklemon wrote the original GPU C compiler, from preprocessing to machine code. gpu2exe is an
> independent project that adds Windows support, optimization and the C++ front ends.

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

These are median times on one RTX 3060 Ti and Ryzen 5 5500. The first table measures a fresh compiler
process from C source to a finished Windows executable, including linking.

| Project | Files | Lines | gpu2exe | Microsoft `cl /Od` | Microsoft `cl /O2` | TinyCC |
|---|---:|---:|---:|---:|---:|---:|
| Hello world | 1 | 2 | 0.51 s | 0.14 s | 0.14 s | **0.02 s** |
| Lua 5.4.7 | 33 | 23,940 | 0.86 s | 0.67 s | 1.75 s | **0.21 s** |
| mbedTLS 2.28.9 | 97 | 100,220 | **1.19 s** | 3.27 s | 4.40 s | build failed |
| SQLite 3.47.2 | 2 | 293,855 | **0.82 s** | 1.04 s | 13.97 s | build failed |

TinyCC built Hello world and Lua fastest. It ran into missing Windows declarations in the other two
projects. Compiling just `sqlite3.c` to an object file took TinyCC **0.12 s** and gpu2exe **0.71 s**.
Startup matters most for small programs. The GPU spent just 0.03 s compiling Hello world.

**Repeated builds.** Run `gpu2exe --server-start` to keep CUDA ready between commands.

| Project | Normal | Background, nothing changed | Background, one file changed |
|---|---:|---:|---:|
| Hello world | 0.51 s | 0.10 s | 0.12 s |
| Lua | 0.86 s | 0.31 s | 0.34 s |
| mbedTLS | 1.19 s | 0.41 s | 0.51 s |
| SQLite | 0.82 s | 0.36 s | 0.49 s |

When **every C source file changed**, both compilers rebuilt the whole project. gpu2exe kept CUDA and
cached headers in memory. Microsoft's compiler started a fresh process for each build.

| Project | gpu2exe, background | Microsoft `cl /Od` |
|---|---:|---:|
| Hello world | **0.13 s** | 0.14 s |
| Lua | **0.41 s** | 1.01 s |
| mbedTLS | **0.88 s** | 3.44 s |
| SQLite | **0.45 s** | 1.10 s |

The background process stops after 15 minutes without a compile or when you run `gpu2exe --server-stop`.

**Running the compiled programs**

| Program | gpu2exe | `cl /Od` | `cl /O2` | TinyCC |
|---|---:|---:|---:|---:|
| Lua | 0.28 s | 0.37 s | **0.21 s** | 0.53 s |
| mbedTLS | 0.20 s | 0.38 s | **0.12 s** | - |
| SQLite | 0.37 s | 0.54 s | **0.27 s** | - |

All builds of each workload produced the same output and exit status. The programs built by gpu2exe
ran faster than the `cl /Od` builds and took about 1.3 to 1.7 times as long as the `cl /O2` builds.
See [benchmark details](docs/benchmarks.md) for the workloads, timing ranges and commands.

### Known limits

- C99, C11 and common GNU extensions only.
- The optimizer always runs and is much simpler than that of `cl /O2`. Options such as `-O0` and `-O2` change nothing.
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

Microsoft's preprocessor puts the headers together on the CPU. The GPU turns the C++ into C, and gpu2exe turns that C into
machine code, also on the GPU. The CPU coordinates the work and links the program.

**Works in the tests:** classes with several base classes, virtual functions, templates with partial specialization and
parameter packs, overloads, lambdas, `constexpr`, structured bindings, pointers to members, `new` and `delete`, and
Microsoft's own headers for vectors, strings, maps, sets, lists, smart pointers, algorithms, `std::function`,
`std::optional`, `std::variant` and `std::tuple`.

**Does not work yet:** `<iostream>`, exceptions, virtual base classes, `goto`, `alignas`, `dynamic_cast`, and C++20.
Headers are read with exceptions turned off. Larger programs can still be refused or, in the worst case, give wrong results.

**Speed:** this step is slow on the GPU so far. One CPU core runs the same C++ front end 15 to 25 times faster in the
[measurements](cxx/README.md#speed). Making it fast is part of the roadmap.

### Roadmap

The goal is to compile complete C++ programs on the GPU. Here is where the [front end](cxx/front) stands.

| Step | State |
|---|---|
| Namespaces, templates and constants | done: 10,220 questions about `<type_traits>` get Microsoft's answers |
| Choosing functions, constructors, `constexpr` functions, lambdas | works in the tests |
| Microsoft's `<vector>` | works in the tests |
| Strings, containers, smart pointers, algorithms, `std::function`, `std::variant` | works in the tests |
| Fewer rounds between GPU and CPU while functions are written, the largest known gain in speed | next |
| Microsoft's `<iostream>`, which needs virtual base classes | next |
| Exceptions | planned |
| Straight to machine code on the GPU, without C in between | planned |
| Larger, existing C++ projects | planned |

### Tests

Every test program is also built with Microsoft's compiler, and output and exit code must be identical. Files named
`x_*` are not valid C++, and both compilers must refuse them.

```powershell
python cxx\test.py
```

Result: **36 of 36 on the GPU**. The same code also runs on the CPU, for finding mistakes: 36 of 36. Eight of the programs
(`app_*`) are small everyday programs, such as a bank, a cache and a word count. They were written before the front end
could compile them all, to see what real code needs. No existing C++ project has been compiled yet.

All tests: [cxx/README.md](cxx/README.md#tests).

## What you need

- Windows 11, 64-bit (Windows 10 has not been tested)
- An NVIDIA GPU with a current driver
- [CUDA Toolkit](https://developer.nvidia.com/cuda-downloads), to build gpu2exe
- Visual Studio 2022 or its free [Build Tools](https://visualstudio.microsoft.com/downloads/) with
  "Desktop development with C++". gpu2exe uses its linker and C library.
- Python 3, only to run the tests.

So far it has only been tested on one computer: Windows 11, RTX 3060 Ti (8 GB), CUDA 12.8, Visual Studio 2022.
Reports from others are added to the [list of tested computers](docs/computers.md).

## Build it

```powershell
git clone https://github.com/sebvannistel/gpu2exe
cd gpu2exe
powershell -ExecutionPolicy Bypass -File scripts\build_windows.ps1
```

For C++, also run (about 3 minutes):

```powershell
powershell -ExecutionPolicy Bypass -File cxx\build.ps1
```

The first script takes a few minutes and creates `build\gpu2exe.exe`. Keep it inside this folder so it can find
the headers in `include` and `mingw`.

## Use it

```powershell
build\gpu2exe hello.c -o hello.exe                       # one file
build\gpu2exe src\*.c -Iinclude -DNDEBUG -o app.exe      # many files
build\gpu2exe window.c -mwindows -luser32 -lgdi32        # Windows program without a console
build\gpu2exe -shared plugin.c -o plugin.dll             # DLL
build\gpu2exe -c a.c b.c                                 # only object files, for Microsoft's linker
build\gpu2exe --server-start                              # stay ready: later commands are faster
build\gpu2exe --info                                      # your graphics card, driver and tools, for a report

powershell -ExecutionPolicy Bypass -File cxx\cpp2exe.ps1 hello.cpp -o hello.exe    # C++ preview, one file
```

`gpu2exe --help` lists all options. The standard C headers and the common Windows headers are included.

## Contributing

**Please join in: I would like to get as many pull requests as possible.** Some places to start:

- **Try gpu2exe on your computer** and [send a report](https://github.com/sebvannistel/gpu2exe/issues/new?template=1-computer.yml),
  also when everything works. It has only been tested on one PC so far.
- **Send [C or C++ code that goes wrong](https://github.com/sebvannistel/gpu2exe/issues/new?template=2-wrong-code.yml).** Short
  examples are the easiest to fix.
- **Add a test program**, or make an error message or this documentation clearer.
- **Take a step from the [C list](docs/c-progress.md#next) or the [C++ roadmap](#roadmap).**

No NVIDIA graphics card? You can [run the C++ type tests on the CPU](cxx/README.md#without-a-gpu).

How to start, and what a pull request needs: [CONTRIBUTING.md](CONTRIBUTING.md).

## License

MIT, see [LICENSE](LICENSE). The original copyright notice and gpucc's commit history are kept.
The headers in `mingw` come from MinGW-w64 and have their own licenses, see
[mingw/README.md](mingw/README.md). gpucc's original documentation is in
[docs/upstream](docs/upstream/README.md).
