<p align="center"><img src="assets/banner.png" alt="gpu2exe: Compile on the GPU. Run on Windows. CUDA, C, C++ preview, Win64." width="100%"></p>

# gpu2exe

Built on [gpucc](https://github.com/kklemon/gpucc) by kklemon.

**gpu2exe compiles C and a subset of C++ on an NVIDIA GPU into native Windows x64 programs.**

The experimental C++ compiler can now turn [a program using Microsoft's `<vector>`](cxx/tests/o_vector.cpp)
into a Windows executable. It also has tests for lambdas, strings, smart pointers and sorting.
[Try the vector example](cxx/README.md#try-the-vector-example) or see the [roadmap](#roadmap).

| | State | Command |
|---|---|---|
| **[C](#c)** | Compiles real projects such as Lua and SQLite | `gpu2exe hello.c -o hello.exe` |
| **[C++ preview](#c-preview)** | Default prototype for small programs without the C++ standard library | `cxx\cpp2exe.ps1 hello.cpp -o hello.exe` |
| **[C++ experimental](cxx/README.md#try-the-vector-example)** | Tests with Microsoft's C++ headers, exceptions off | `python cxx\test.py --front front o_vector` |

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

There are two C++ front ends. Both translate C++ to C on the GPU, then gpu2exe compiles the C on the GPU.
The CPU coordinates the work and links the executable.

- **Default prototype** (`cpp2exe.ps1`) handles small programs with classes, virtual functions, templates,
  `auto`, range-based `for`, `new` and `delete`. It cannot use the C++ standard library.
- **Experimental front end** (`front.cu`) handles more of the language, including lambdas and selected
  standard library examples. Microsoft's `cl` preprocesses the headers on the CPU with exceptions disabled.
  [Build and test it separately](cxx/README.md#try-the-vector-example).

Neither front end supports exceptions or `<iostream>`. The examples cover individual features. Larger programs
can still fail to compile or give incorrect results.

### Roadmap

The goal is to compile complete C++ programs on the GPU. Here is where the
[experimental front end](cxx/front) stands.

| Step | State |
|---|---|
| Namespaces, templates and constants | Both CPU and GPU front ends matched Microsoft's answers to 10,220 `<type_traits>` checks |
| Overloads, constructors, `constexpr` functions and lambdas | Translated to C and tested in runnable programs |
| Microsoft's `<vector>` | The [example](cxx/tests/o_vector.cpp) grows and copies vectors, finds primes and builds a nested vector |
| More of the standard library | Sorting, strings and smart pointer examples passed. The [containers example](cxx/tests/t_containers.cpp) failed to compile on the GPU |
| Compatibility with Microsoft's compiler | Work continues on class layout, symbol names and handling larger programs reliably |
| Exceptions, `<iostream>` and direct machine code generation without going through C | Planned |

### Tests

The default test command checks the prototype against Microsoft's compiler. For valid programs the tests compare
output and exit status. Both compilers must reject the two invalid programs.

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

The experimental front end passed **22 of 23 cases on the GPU** and **23 of 23 on the CPU**.
Both runs used the GPU to compile the generated C. After [building the experimental front end](cxx/README.md#try-the-vector-example),
run `python cxx\test.py --front front` for the GPU suite. See [test coverage and limits](cxx/README.md#test-coverage)
for the results by example.

## What you need

- Windows 11, 64-bit (Windows 10 has not been tested)
- An NVIDIA GPU with a current driver
- [CUDA Toolkit](https://developer.nvidia.com/cuda-downloads), to build gpu2exe
- Visual Studio 2022 or its free [Build Tools](https://visualstudio.microsoft.com/downloads/) with
  "Desktop development with C++". gpu2exe uses its linker and C library.
- Python 3 to run the tests, including the experimental C++ examples.

So far it has only been tested on one computer: Windows 11, RTX 3060 Ti (8 GB), CUDA 12.8, Visual Studio 2022.

## Build it

```powershell
git clone https://github.com/sebvannistel/gpu2exe
cd gpu2exe
powershell -ExecutionPolicy Bypass -File scripts\build_windows.ps1
```

For the default C++ prototype, also run

```powershell
powershell -ExecutionPolicy Bypass -File cxx\build.ps1
```

The first script takes a few minutes and creates `build\gpu2exe.exe`. Keep it inside this folder so it can find
the headers in `include` and `mingw`. For the experimental C++ build, follow the
[vector example](cxx/README.md#try-the-vector-example).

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

No NVIDIA graphics card? You can [run the C++ type tests on the CPU](cxx/README.md#type-tests-without-a-gpu).

How to start, and what a pull request needs: [CONTRIBUTING.md](CONTRIBUTING.md).

## License

MIT, see [LICENSE](LICENSE). The original copyright notice and gpucc's commit history are kept.
The headers in `mingw` come from MinGW-w64 and have their own licenses, see
[mingw/README.md](mingw/README.md). gpucc's original documentation is in
[docs/upstream](docs/upstream/README.md).
