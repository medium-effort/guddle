# C: what is done and what comes next

As of 2026-12-29. C++ has its own [roadmap](../README.md#roadmap).

## New in this version

**gpu2exe can stay ready in the background.** `gpu2exe --server-start` keeps CUDA ready between builds.
On the test PC, SQLite took 0.82 s from a fresh start. With the background process running, it took
0.36 s with no changes and 0.49 s after a change to `shell.c`.

**The preprocessor is faster and more correct.** The first pass over SQLite takes 58 ms instead of 160 ms. Corrected:

- a macro that mentions itself (`#define x (p->x)`) could be expanded twice
- another name for a macro with parameters (`#define min MIN`) was not expanded inside its own arguments
- lines continued with a backslash did not work in files with Windows line endings
- some `#if` conditions gave the wrong answer, such as `#if X * 2` with `X` defined as `1 + 1`
- strings and `//` comments that continue on the next line

Afterwards, 288,000 random `#if` conditions gave the same answers as Microsoft's preprocessor.

**There is an optimizer, and it runs on the GPU.** It keeps local variables in registers, calculates constants while
compiling, removes unneeded work, makes calls shorter and turns dense `switch` statements into jump tables.

**Recent optimizer changes**

- Small functions are placed directly where they are called.
- Registers are given to variables for the part of a function where they are used, not for all of it, and there are more
  registers to give.
- Rotations, addresses and multiplications by constants take fewer instructions.
- Very long functions are handled by 256 GPU threads instead of 32. They used to keep the whole GPU waiting.

The programs built with these changes ran the Lua workload in 0.28 s, the mbedTLS self-tests in 0.20 s
and the SQLite workload in 0.37 s. All three produced the same output as the Microsoft builds.
See the [benchmarks](benchmarks.md) and [how the optimizer works](development.md).

## Next

Help with any of these is very welcome. See [CONTRIBUTING.md](../CONTRIBUTING.md).

1. **Faster programs.** `cl /O2` still makes clearly faster ones. Not done yet:
   - moving work out of loops, and reusing values that were already calculated
   - dividing by a constant without a division
   - respecting `noinline`, which is ignored now: results stay correct, but the function can be copied to its callers
   - using the processor's vector instructions
2. **Errors for more invalid C**, such as `p->(x)`, which is accepted now.
3. **Less time around the GPU.** For SQLite, the GPU works for about 0.29 s of the 0.82 s. The rest is starting CUDA, reading
   files, writing object files and linking.
4. **Other computers.** Everything here was only tested on one PC, with one graphics card.

The order can change. A step only counts as done when its tests pass.
