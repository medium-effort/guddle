# Working on gpu2exe

Notes for people who want to change the C compiler. The C++ front end has its own [README](../cxx/README.md).
gpucc's documentation of the original design is in [upstream](upstream/README.md).

## Parts

| File in `src` | What it does | Build time |
|---|---|---:|
| `frontend.cu`, `gpu_preprocess.cuh`, `gpu_lexer.cuh` | preprocessor and lexer | 1.7 min |
| `arch_d.cu`, `gpu_func_codegen.cuh`, `gpu_parse_lean.cuh` | declarations, parser, intermediate code | 2.3 min |
| `optimize.cu` | optimizer, machine code | 25 s |
| `main.cu`, `host_vfs.hpp` | command line, reading files | 20 s |
| `host_server.cpp` | background process | seconds |
| `host_coff.cpp`, `host_link.cpp`, `host_asm_emit.hpp` | object files, linking, inline assembly | seconds |

The parts compile at the same time, so a full build takes about 2 minutes. To rebuild only some of them:

```powershell
powershell -ExecutionPolicy Bypass -Command "& scripts/build_windows.ps1 -Only optimize,main"
```

`-Only` does not notice changed headers. `gpu_ir.cuh` and `gpu_x86_enc.cuh` are used by `arch_d` and `optimize`,
`common.cuh` by all.

## CUDA settings that matter

Found by measuring, with CUDA 12.8 on one RTX 3060 Ti:

- **`arch_d` needs `-rdc=true`.** Otherwise ptxas compiles a copy of the parser for every kernel that uses it. Together
  with `--split-compile` and `--device-function-maxrregcount=64`, a build takes 2 minutes instead of 10.
- **`frontend` must not use `-rdc=true`:** compiling it then never finishes.
- **Share the work between the 32 lanes of a warp, and check that it is really shared.** For a while, one lane of
  the optimizer did nearly all the work on large functions. Nothing looked wrong, but it was four times slower. Timing
  each step with `clock64()` showed it.
- **Look again only at what changed.** The analysis of which registers are still needed keeps a list of blocks and
  skips every block whose successors stayed the same.
- **Small functions run side by side, a large one runs alone.** The largest function often decides the total time, so
  measure with SQLite's `sqlite3VdbeExec` or Lua's `luaV_execute`, not only with many small functions.
- **Starting CUDA takes longer than compiling a small file.** That is what the background process is for.

## The optimizer

The parser writes simple code: every value goes through RAX and the stack. `optimize.cu` improves it in these steps:

| `GPU2EXE_PASSES` | Step |
|---:|---|
| 64 | `make_tables`: a dense `switch` jumps through a table |
| 1 | `stack_to_registers`: pushed values and call arguments use free registers |
| 2 | `forward`: copies, constants and addresses move to where they are used |
| 4 | `coalesce`: a value is computed in the register where it ends up |
| 8 | `promote_locals`: the most used local variables get registers that calls preserve |
| 16 | `simplify_calls`: the stack is aligned once per function |
| 32 | `simplify_jumps`: jumps to jumps, and jumps to the next instruction |

Rules that must hold, because every step relies on them:

- `find_live` says for every operation which registers are needed afterwards. A step that keeps a value longer must
  mark that with `extend`.
- Each lane works on its own piece of a function and changes nothing outside it. A piece can start in the middle of a
  statement, so it may not assume anything about earlier code.
- A register that holds a local variable has the variable's upper bits (zeros or sign) at the end of each
  statement, not in the middle of one.
- Functions with inline assembly are left alone. Functions that call `setjmp` keep their variables in memory.

## Finding a mistake

```powershell
python tests\win64\test_optimizer.py 1000 20      # 20 random programs, compared with Microsoft's compiler
```

If a program differs:

1. Set `GPU2EXE_PASSES` to a sum of the numbers above, to find the step. 0 turns the optimizer off, 127 is everything.
   Stop the background process first: it only reads the variable when it starts.
2. Put `__asm__ __volatile__("");` at the start of functions. That keeps one function out of the optimizer, so it shows
   which one goes wrong.
3. Remove lines for as long as the result stays wrong, then look at the machine code with `dumpbin /disasm`.

`GPUCC_TRACE=1` prints how long each stage takes.

## Tests

```powershell
powershell -ExecutionPolicy Bypass -File scripts\test_win64.ps1    # calling convention, language, runtime
python tests\win64\test_cli.py                                     # command line and error messages
python tests\win64\test_server.py                                  # background process
python tests\win64\test_conditions.py                              # random #if conditions
python tests\win64\test_limits.py                                  # very large input
python tests\win64\test_optimizer.py                               # random programs
```

After a change to the generated code, also build Lua, SQLite, mbedTLS and TinyCC and run their tests. They find
mistakes that small tests do not. Object files can differ between two runs, so compare what programs do, not their bytes.

Measure speed with `scripts/bench_windows.py`, on a computer that does nothing else.
