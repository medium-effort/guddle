# C: what is done and what comes next

As of 2026-12-29. This page is about C only; C++ has its own [roadmap](../README.md#roadmap).

**The work below is not in this version yet.** It is on a development branch and will be merged when all tests pass.

## Finished

### gpu2exe can stay ready in the background

Starting CUDA is most of the time of a small compile. `gpu2exe --server-start` keeps it started for the commands that
follow, and `--server-stop` ends it. It also stops by itself after 15 minutes without a compile. While it runs, it uses
about 3 to 4 GB of graphics memory.

Total time of one command, linking included:

| Project | Normal | Background, after a change to a file | Background, nothing changed |
|---|---:|---:|---:|
| Hello world | 0.52 s | 0.13 s | 0.12 s |
| Lua | 0.87 s | 0.32 s | 0.27 s |
| SQLite | 0.81 s | 0.34 s | 0.31 s |
| mbedTLS | 1.14 s | 0.49 s | 0.40 s |

Measured before the optimizer below was added.

### A faster and more correct preprocessor

The first pass over SQLite takes 58 ms instead of 160 ms. These mistakes are **still in the current version** and are
corrected on the branch:

- a macro that mentions itself (`#define x (p->x)`) could be expanded twice
- another name for a macro with parameters (`#define min MIN`) was not expanded inside its own arguments
- lines continued with a backslash did not work in files with Windows line endings
- some `#if` conditions gave the wrong answer, such as `#if X * 2` with `X` defined as `1 + 1`
- strings and `//` comments that continue on the next line

Afterwards, 288,000 random `#if` conditions gave the same answers as Microsoft's preprocessor.

## In progress: an optimizer

The programs that gpu2exe makes were 1.5 to 2.4 times as slow as with `cl /Od`. The new optimizer runs on the GPU. It
keeps local variables in registers, calculates constants while compiling, removes unneeded work, makes calls
shorter and turns large `switch` statements into jump tables.

First results, how long the programs run (best of 4 runs):

| Program | Before | Now | `cl /Od` | `cl /O2` |
|---|---:|---:|---:|---:|
| Lua | 0.88 s | 0.34 s | 0.36 s | 0.20 s |
| mbedTLS | 0.53 s | 0.25 s | 0.38 s | 0.11 s |
| SQLite | 0.72 s | 0.41 s | 0.41 s | 0.23 s |

"Before" is the median from [benchmarks.md](benchmarks.md). The output of all three programs was correct.

**It is not ready:**

- **It still makes a mistake.** In the last test of 20 random programs, one gave a wrong result. The cause has not
  been found yet.
- It makes compiling slower: about 0.17 to 0.29 s extra for SQLite's main file.

## Next

In the coming hours:

1. Find and correct that mistake, then test many more random programs against Microsoft's compiler.
2. Run all other tests again: Lua, SQLite, TinyCC, mbedTLS, the calling convention and the command line.
3. Make the optimizer itself faster.
4. Merge the background mode, the preprocessor and the optimizer into the main version.

In the coming days:

1. Measure everything again and update [benchmarks.md](benchmarks.md).
2. Give an error for some invalid C that is accepted now, such as `p->(x)`.
3. Faster programs: divide by constants without a division, and make better use of registers and memory operands.
4. Describe how the optimizer works, which CUDA settings help, and how to test and measure changes.

The order can change. A step only counts as done when its tests pass.
