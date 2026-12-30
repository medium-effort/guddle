# Speed measurements

Measured on 2026-12-30 using the programs in the [0.1.0 release](https://github.com/sebvannistel/gpu2exe/releases/tag/v0.1.0).
The test PC had a Ryzen 5 5500 (6 cores, 12 threads), an RTX 3060 Ti (8 GB), Windows 11, CUDA 12.8,
Visual Studio 2022 (MSVC 14.44) and TinyCC 0.9.28rc.

## From source files to an .exe

Each command starts a fresh compiler process and includes linking. Times are medians. Lower is better.

| Project | Files | Lines | gpu2exe | Microsoft `cl /Od` | Microsoft `cl /O2` | TinyCC |
|---|---:|---:|---:|---:|---:|---:|
| Hello world | 1 | 2 | 0.50 s | 0.13 s | 0.14 s | **0.01 s** |
| Lua 5.4.7 | 33 | 23,940 | 0.82 s | 0.59 s | 1.56 s | **0.19 s** |
| mbedTLS 2.28.9 | 97 | 100,220 | **1.09 s** | 1.25 s | 2.92 s | build failed |
| SQLite 3.47.2 | 2 | 293,855 | **0.81 s** | 0.87 s | 12.14 s | build failed |
| Quake | 69 | 41,199 | 0.87 s | **0.85 s** | 1.39 s | not tried |
| Doom | 81 | 55,720 | 0.89 s | **0.86 s** | 1.37 s | not tried |

Microsoft's `cl /Od` disables optimization and `cl /O2` enables it. The gpu2exe optimizer always runs.

**Correction:** until 2026-12-30 this page and the README said that `cl /Od` needs 3.27 s for mbedTLS. That was wrong for
this PC: five later series gave 1.24 to 1.38 s. Something must have slowed down that one series.

TinyCC built the two smaller projects fastest. Its Windows headers lacked `wincrypt.h` for mbedTLS
and the SQLite shell failed to compile at `DIR`. TinyCC could compile SQLite's main file on its own.

| `sqlite3.c` to an object file, no linking | Median | Range |
|---|---:|---:|
| TinyCC | **0.11 s** | 0.11–0.12 s |
| gpu2exe | 0.68 s | 0.68–0.69 s |

### Where gpu2exe's time goes

| Project | Compiling on the GPU | Microsoft's linker | Everything else (approx.) |
|---|---:|---:|---:|
| Hello world | 0.03 s | 0.08 s | 0.39 s |
| Lua | 0.20 s | 0.09 s | 0.53 s |
| mbedTLS | 0.37 s | 0.10 s | 0.62 s |
| SQLite | 0.28 s | 0.10 s | 0.43 s |

The GPU and linker times are medians from nine separate `--profile` runs. Subtracting them from
the total gives an estimate for CUDA startup, file handling, shutdown and other work on the CPU.

### With the background process

`gpu2exe --server-start` keeps CUDA initialized and headers in memory. An earlier run used about
4.7 GB of graphics memory for SQLite and up to 7 GB after several projects.

| Project | Normal | Background, nothing changed | Background, one file changed |
|---|---:|---:|---:|
| Hello world | 0.50 s | 0.09 s | 0.11 s |
| Lua | 0.82 s | 0.29 s | 0.33 s |
| mbedTLS | 1.09 s | 0.36 s | 0.48 s |
| SQLite | 0.81 s | 0.35 s | 0.39 s |

For the one-file test, the script adds a different variable declaration to the last source file each time.
For SQLite that file is `shell.c`. These measurements cover gpu2exe alone. We did not time an incremental
build system for Microsoft's compiler.

For the full rebuild, the script changes **every C source file** before each command. Both compilers have
to recompile every file. gpu2exe still has the benefit of the running background process.

| Project | gpu2exe, background | Microsoft `cl /Od` | gpu2exe range | `cl /Od` range |
|---|---:|---:|---:|---:|
| Hello world | **0.12 s** | 0.13 s | 0.11–0.14 s | 0.12–0.13 s |
| Lua | **0.36 s** | 0.61 s | 0.35–0.38 s | 0.60–0.65 s |
| mbedTLS | **0.63 s** | 1.30 s | 0.59–0.77 s | 1.29–1.39 s |
| SQLite | **0.41 s** | 0.86 s | 0.40–0.43 s | 0.86–0.87 s |

## How fast the resulting programs run

| Program | gpu2exe | `cl /Od` | `cl /O2` | TinyCC |
|---|---:|---:|---:|---:|
| Lua | 0.270 s | 0.362 s | **0.203 s** | 0.509 s |
| mbedTLS | 0.195 s | 0.365 s | **0.116 s** | - |
| SQLite | 0.356 s | 0.399 s | **0.236 s** | - |
| Quake | 0.906 s | 1.357 s | **0.749 s** | - |
| Doom | 1.833 s | 2.547 s | **1.402 s** | - |

- Lua computes Fibonacci numbers recursively and sorts a table of 300,000 entries.
- mbedTLS runs its ECP, RSA and SHA-256 self-tests five times each.
- SQLite creates 150,000 rows and an index in memory, then runs two queries.
- Quake draws the first 1,000 frames of a recorded match, and Doom 2,000, as fast as it can and without showing them.

All builds of Lua, mbedTLS and SQLite produced the same output and exit status. For the games, every frame was compared:
there is none where the two Microsoft builds agree and gpu2exe differs. In 25 frames of Quake and 31 of Doom, Microsoft's
own builds or runs differ from each other, for example because Quake shows the time it was built.

The gpu2exe builds ran faster than the `cl /Od` builds in these tests. The `cl /O2` builds were fastest in all five.

## How it was measured

- [The benchmark script](../scripts/bench_windows.py) alternates compilers, running one at a time.
  Each build time is the median of nine runs after one warm-up, except for `cl /O2`, which uses
  three runs without a separate warm-up. Program execution times are medians of nine runs after one warm-up, for the
  games of five.
- `cl` used `/MP` to compile multiple source files in parallel.
- The compilers received the same source files and project settings, including `LUA_USE_JUMPTABLE=0`
  for Lua and disabling inline assembly and 128-bit division for mbedTLS. Header code differs because
  gpu2exe uses the headers in `mingw` and `cl` uses Microsoft's headers.

- The games are [quakegeneric](https://github.com/erysdren/quakegeneric) and [doomgeneric](https://github.com/ozkl/doomgeneric)
  with the free data of [LibreQuake](https://github.com/lavenderdotpet/LibreQuake) and [Freedoom](https://freedoom.github.io/).
  They were timed with a separate script and an own file for the window, which are not in this repository.
- The chart in the README is drawn from these tables by [make_chart.py](../scripts/make_chart.py).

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
