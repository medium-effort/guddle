# Speed measurements

Measured on 2026-12-29 using the C compiler in [68cf626](https://github.com/sebvannistel/gpu2exe/tree/68cf626)
after the changes to inlining and register allocation. The test PC had a Ryzen 5 5500 (6 cores, 12 threads),
an RTX 3060 Ti (8 GB), Windows 11, CUDA 12.8, Visual Studio 2022 (MSVC 14.44) and TinyCC 0.9.28rc.

## From source files to an .exe

Each command starts a fresh compiler process and includes linking. Times are medians. Lower is better.

| Project | Files | Lines | gpu2exe | Microsoft `cl /Od` | Microsoft `cl /O2` | TinyCC |
|---|---:|---:|---:|---:|---:|---:|
| Hello world | 1 | 2 | 0.51 s | 0.14 s | 0.14 s | **0.02 s** |
| Lua 5.4.7 | 33 | 23,940 | 0.86 s | 0.67 s | 1.75 s | **0.21 s** |
| mbedTLS 2.28.9 | 97 | 100,220 | **1.19 s** | 3.27 s | 4.40 s | build failed |
| SQLite 3.47.2 | 2 | 293,855 | **0.82 s** | 1.04 s | 13.97 s | build failed |

Microsoft's `cl /Od` disables optimization and `cl /O2` enables it. The gpu2exe optimizer always runs.
Build times can vary considerably between sessions. For example, `cl /Od` took 3.08 to 3.76 s for
mbedTLS in this run. Its median in the [previous measurements](https://github.com/sebvannistel/gpu2exe/blob/68cf626/docs/benchmarks.md)
was 1.24 s. The cause of the difference is unknown.

TinyCC built the two smaller projects fastest. Its Windows headers lacked `wincrypt.h` for mbedTLS
and the SQLite shell failed to compile at `DIR`. TinyCC could compile SQLite's main file on its own.

| `sqlite3.c` to an object file, no linking | Median | Range |
|---|---:|---:|
| TinyCC | **0.12 s** | 0.11–0.14 s |
| gpu2exe | 0.71 s | 0.69–0.73 s |

### Where gpu2exe's time goes

| Project | Compiling on the GPU | Microsoft's linker | Everything else (approx.) |
|---|---:|---:|---:|
| Hello world | 0.03 s | 0.09 s | 0.39 s |
| Lua | 0.20 s | 0.10 s | 0.56 s |
| mbedTLS | 0.40 s | 0.11 s | 0.68 s |
| SQLite | 0.29 s | 0.11 s | 0.42 s |

The GPU and linker times are medians from nine separate `--profile` runs. Subtracting them from
the total gives an estimate for CUDA startup, file handling, shutdown and other work on the CPU.

### With the background process

`gpu2exe --server-start` keeps CUDA initialized and headers in memory. An earlier run used about
4.7 GB of graphics memory for SQLite and up to 7 GB after several projects.

| Project | Normal | Background, nothing changed | Background, one file changed |
|---|---:|---:|---:|
| Hello world | 0.51 s | 0.10 s | 0.12 s |
| Lua | 0.86 s | 0.31 s | 0.34 s |
| mbedTLS | 1.19 s | 0.41 s | 0.51 s |
| SQLite | 0.82 s | 0.36 s | 0.49 s |

For the one-file test, the script adds a different variable declaration to the last source file each time.
For SQLite that file is `shell.c`. These measurements cover gpu2exe alone. We did not time an incremental
build system for Microsoft's compiler.

For the full rebuild, the script changes **every C source file** before each command. Both compilers have
to recompile every file. gpu2exe still has the benefit of the running background process.

| Project | gpu2exe, background | Microsoft `cl /Od` | gpu2exe range | `cl /Od` range |
|---|---:|---:|---:|---:|
| Hello world | **0.13 s** | 0.14 s | 0.12–0.15 s | 0.14–0.15 s |
| Lua | **0.41 s** | 1.01 s | 0.38–0.47 s | 0.91–1.34 s |
| mbedTLS | **0.88 s** | 3.44 s | 0.70–0.99 s | 3.36–3.89 s |
| SQLite | **0.45 s** | 1.10 s | 0.41–0.50 s | 0.94–1.19 s |

## How fast the resulting programs run

| Program | gpu2exe | `cl /Od` | `cl /O2` | TinyCC |
|---|---:|---:|---:|---:|
| Lua | 0.28 s | 0.37 s | **0.21 s** | 0.53 s |
| mbedTLS | 0.20 s | 0.38 s | **0.12 s** | - |
| SQLite | 0.37 s | 0.54 s | **0.27 s** | - |

- Lua computes Fibonacci numbers recursively and sorts a table of 300,000 entries.
- mbedTLS runs its ECP, RSA and SHA-256 self-tests five times each.
- SQLite creates 150,000 rows and an index in memory, then runs two queries.

All builds of each workload produced the same output and exit status. The gpu2exe builds ran faster
than the `cl /Od` builds in these tests. The `cl /O2` builds were fastest in all three.

## How it was measured

- [The benchmark script](../scripts/bench_windows.py) alternates compilers, running one at a time.
  Each build time is the median of nine runs after one warm-up, except for `cl /O2`, which uses
  three runs without a separate warm-up. Program execution times are medians of five runs.
- `cl` used `/MP` to compile multiple source files in parallel.
- The compilers received the same source files and project settings, including `LUA_USE_JUMPTABLE=0`
  for Lua and disabling inline assembly and 128-bit division for mbedTLS. Header code differs because
  gpu2exe uses the headers in `mingw` and `cl` uses Microsoft's headers.

To reproduce the tables, build gpu2exe and run these commands with the paths to the unpacked sources
and TinyCC executable. Start with the background process stopped.

```powershell
python scripts/bench_windows.py --lua lua-5.4.7 --mbedtls mbedtls-2.28.9 --sqlite sqlite-amalgamation-3470200 --tcc tcc.exe
python scripts/bench_windows.py --background --lua lua-5.4.7 --mbedtls mbedtls-2.28.9 --sqlite sqlite-amalgamation-3470200
```

The object-file comparison was timed separately. For each command, discard one warm-up and take
the median of nine more runs.

```powershell
.\tcc.exe -DSQLITE_THREADSAFE=0 -DSQLITE_OMIT_LOAD_EXTENSION -c sqlite-amalgamation-3470200\sqlite3.c -o sq.obj
.\build\gpu2exe.exe -DSQLITE_THREADSAFE=0 -DSQLITE_OMIT_LOAD_EXTENSION -c sqlite-amalgamation-3470200\sqlite3.c -o sq.obj
```
