# Speed measurements

Measured on 2026-12-29 on one computer: Ryzen 5 5500 (6 cores, 12 threads), RTX 3060 Ti (8 GB),
Windows 11, CUDA 12.8, Visual Studio 2022 (MSVC 14.44), TinyCC 0.9.28rc.

These numbers are from before the latest work on the optimizer, see [c-progress.md](c-progress.md). New ones will follow.

## From source files to an .exe

Total time of one command, including starting the compiler and linking. Lower is better.

| Project | Files | Lines | gpu2exe | cl /Od | cl /O2 | TinyCC |
|---|---:|---:|---:|---:|---:|---:|
| Hello world | 1 | 2 | 0.51 s | 0.13 s | 0.13 s | **0.01 s** |
| Lua 5.4.7 | 33 | 23,940 | 0.87 s | 0.59 s | 1.57 s | **0.19 s** |
| mbedTLS 2.28.9 | 97 | 100,220 | **1.11 s** | 1.24 s | 2.96 s | does not build |
| SQLite 3.47.2 | 2 | 293,855 | 0.85 s | 0.85 s | 11.89 s | does not build |

`cl` is Microsoft's compiler: `/Od` is without optimization, `/O2` with. gpu2exe's optimizer always runs. The programs it
makes are about as fast as with `/Od`, so that is the fair comparison.

TinyCC stopped at missing Windows headers (`wincrypt.h` in mbedTLS, `dirent.h` functions in SQLite's
shell), not because of its speed or the C code itself. It does compile SQLite's main file:

| `sqlite3.c` to an object file, no linking | Time |
|---|---:|
| TinyCC, on one CPU core | **0.11 s** |
| gpu2exe | 0.72 s |

So gpu2exe is **not** the fastest C compiler on this computer.

### Where gpu2exe's time goes

| Project | Compiling on the GPU | Microsoft's linker | Everything else |
|---|---:|---:|---:|
| Hello world | 0.03 s | 0.09 s | 0.39 s |
| Lua | 0.23 s | 0.09 s | 0.55 s |
| mbedTLS | 0.38 s | 0.10 s | 0.63 s |
| SQLite | 0.32 s | 0.10 s | 0.43 s |

"Everything else" is the total minus the other two: starting CUDA, reading files, writing object files
and closing down. The background process avoids most of it.

### With the background process

After `gpu2exe --server-start`:

| Project | Normal | Background, nothing changed | Background, one file changed |
|---|---:|---:|---:|
| Hello world | 0.51 s | 0.09 s | 0.11 s |
| Lua | 0.87 s | 0.33 s | 0.36 s |
| mbedTLS | 1.11 s | 0.40 s | 0.51 s |
| SQLite | 0.85 s | 0.39 s | 0.45 s |

"One file changed" means that a line was added to the last source file before every run. This is not a comparison with
other compilers: `cl` was not measured with a build tool that skips unchanged files.

This is one. A line was added to **every** source file before every run, so neither compiler could skip anything:

| Project | gpu2exe, background | cl /Od | Fastest to slowest run |
|---|---:|---:|---|
| Lua 5.4.7 | **0.39 s** | 0.62 s | 0.38-0.40 s, 0.60-0.63 s |
| mbedTLS 2.28.9 | **0.67 s** | 1.34 s | 0.62-0.86 s, 1.31-1.79 s |
| SQLite 3.47.2 | **0.47 s** | 0.86 s | 0.45-0.48 s, 0.83-0.92 s |

- gpu2exe has an advantage here: CUDA is already started and unchanged headers are still in memory. `cl` starts from
  nothing, as it always does. Without the background process, gpu2exe needs about as long as `cl /Od` for SQLite.
- These are medians of 9 runs on an otherwise idle computer. Repeated with a browser open, SQLite took 0.49 to 0.53 s and
  `cl` 0.99 to 1.00 s. One other repeat was much slower for an unknown reason: 0.95 s, and 1.01 s for `cl`.
- The background process used about 4.7 GB of graphics memory for SQLite, and up to 7 GB after all projects.

## How fast the resulting programs run

| Program | gpu2exe | cl /Od | cl /O2 | TinyCC |
|---|---:|---:|---:|---:|
| Lua: recursion, tables and sorting | 0.34 s | 0.36 s | **0.20 s** | 0.53 s |
| mbedTLS: ECP, RSA and SHA-256 self tests, 5 times | 0.25 s | 0.38 s | **0.12 s** | - |
| SQLite: 150,000 rows, an index and two queries | 0.40 s | 0.40 s | **0.23 s** | - |

All versions of a program gave the same output. Programs made by gpu2exe are as fast as with `cl /Od` or faster, and take
1.7 to 2.1 times as long as with `cl /O2`. Before gpu2exe had an optimizer, they took 0.88, 0.53 and 0.72 s.

## How it was measured

- [`scripts/bench_windows.py`](../scripts/bench_windows.py) ran all of it except the `sqlite3.c` table,
  which was timed the same way.
- Compilers took turns, one at a time. The tables show the median of 9 runs (3 for `cl /O2`, 5 for the
  resulting programs). An extra first run was not counted, so files were already in the disk cache.
- The slowest and fastest compile of gpu2exe were at most 8% apart, and up to 40% with the background process.
- `cl` used all processor cores (`/MP`) for projects with more than one file.
- Every compiler got the same files and settings. Some settings avoid things that gpu2exe does not
  support: `LUA_USE_JUMPTABLE=0`, and for mbedTLS no inline assembly and no 128-bit division.
- gpu2exe uses the headers in `mingw`, and `cl` uses Microsoft's, so the amount of header code differs.

To repeat it, download the projects and run:

```
python scripts/bench_windows.py --lua lua-5.4.7 --mbedtls mbedtls-2.28.9 --sqlite sqlite-amalgamation-3470200 --tcc tcc.exe
python scripts/bench_windows.py --background --lua lua-5.4.7 --mbedtls mbedtls-2.28.9 --sqlite sqlite-amalgamation-3470200
```
