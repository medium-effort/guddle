# Speed measurements

Measured on 2026-12-29 on one computer: Ryzen 5 5500 (6 cores, 12 threads), RTX 3060 Ti (8 GB),
Windows 11, CUDA 12.8, Visual Studio 2022 (MSVC 14.44), TinyCC 0.9.28rc.

## From source files to an .exe

Total time of one command, including starting the compiler and linking. Lower is better.

| Project | Files | Lines | gpu2exe | cl /Od | cl /O2 | TinyCC |
|---|---:|---:|---:|---:|---:|---:|
| Hello world | 1 | 2 | 0.50 s | 0.13 s | 0.13 s | **0.01 s** |
| Lua 5.4.7 | 33 | 23,940 | 0.91 s | 0.61 s | 1.69 s | **0.19 s** |
| mbedTLS 2.28.9 | 97 | 100,220 | **1.09 s** | 1.31 s | 3.12 s | does not build |
| SQLite 3.47.2 | 2 | 293,855 | **0.85 s** | 0.96 s | 12.61 s | does not build |

`cl` is Microsoft's compiler: `/Od` is without optimization, `/O2` with. gpu2exe has no real optimizer,
so `/Od` is the fair comparison.

TinyCC stopped at missing Windows headers (`wincrypt.h` in mbedTLS, `dirent.h` functions in SQLite's
shell), not because of its speed or the C code itself. It does compile SQLite's main file:

| `sqlite3.c` to an object file, no linking | Time |
|---|---:|
| TinyCC, on one CPU core | **0.11 s** |
| gpu2exe | 0.73 s |

So gpu2exe is **not** the fastest C compiler on this computer.

### Where gpu2exe's time goes

| Project | Compiling on the GPU | Microsoft's linker | Everything else |
|---|---:|---:|---:|
| Hello world | 0.03 s | 0.09 s | 0.38 s |
| Lua | 0.27 s | 0.09 s | 0.55 s |
| mbedTLS | 0.34 s | 0.10 s | 0.65 s |
| SQLite | 0.32 s | 0.10 s | 0.43 s |

"Everything else" is the total minus the other two: starting CUDA, reading files, writing object files
and closing down. gpu2exe pays for starting CUDA on every run.

## How fast the resulting programs run

| Program | gpu2exe | cl /Od | cl /O2 | TinyCC |
|---|---:|---:|---:|---:|
| Lua: recursion, tables and sorting | 0.88 s | 0.36 s | **0.20 s** | 0.52 s |
| mbedTLS: ECP, RSA and SHA-256 self tests, 5 times | 0.53 s | 0.36 s | **0.12 s** | - |
| SQLite: 150,000 rows, an index and two queries | 0.72 s | 0.39 s | **0.23 s** | - |

All versions of a program gave the same output. Programs made by gpu2exe are the slowest here: they take
1.5 to 2.4 times as long as with `cl /Od`, and 3 to 4.5 times as long as with `cl /O2`.

## How it was measured

- [`scripts/bench_windows.py`](../scripts/bench_windows.py) ran all of it except the `sqlite3.c` table,
  which was timed the same way.
- Compilers took turns, one at a time. The tables show the median of 9 runs (3 for `cl /O2`, 5 for the
  resulting programs). An extra first run was not counted, so files were already in the disk cache.
- The slowest and fastest compile of gpu2exe were at most 7% apart.
- `cl` used all processor cores (`/MP`) for projects with more than one file.
- Every compiler got the same files and settings. Some settings avoid things that gpu2exe does not
  support: `LUA_USE_JUMPTABLE=0`, and for mbedTLS no inline assembly and no 128-bit division.
- gpu2exe uses the headers in `mingw`, and `cl` uses Microsoft's, so the amount of header code differs.

To repeat it, download the projects and run:

```
python scripts/bench_windows.py --lua lua-5.4.7 --mbedtls mbedtls-2.28.9 --sqlite sqlite-amalgamation-3470200 --tcc tcc.exe
```
