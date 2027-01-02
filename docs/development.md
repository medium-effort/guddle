# Working on gpu2exe

Notes for people who want to change the C compiler. The C++ front end has its own [README](../cxx/README.md).
Pull requests are very welcome, small ones too: [CONTRIBUTING.md](../CONTRIBUTING.md) lists where help is needed.
gpucc's documentation of the original design is in [upstream](upstream/README.md).

## Parts

| File in `src` | What it does | Build time |
|---|---|---:|
| `frontend.cu`, `gpu_preprocess.cuh`, `gpu_lexer.cuh` | preprocessor and lexer | 80 s |
| `read_decls.cu`, `gpu_decl_pass.cuh` | types, declarations, values of global variables | 60 s |
| `parse_to_ir_plain.cu`, `parse_to_ir_asm.cu`, `parse_to_ir.cuh`, `gpu_func_codegen.cuh` | functions to intermediate code; two versions, without and with inline assembly | 45 s |
| `arch_d.cu`, `gpu_parse_lean.cuh` | runs all steps, leaves out unused and duplicate functions, a fast parser for simple functions | 55 s |
| `volatile_names.cu` | finds the functions and statements that may use `volatile` memory | 20 s |
| `inline_calls.cu` | places small functions at their calls | 20 s |
| `optimize.cu` | optimizer, machine code | 50 s |
| `main.cu`, `host_vfs.hpp` | command line, reading files | 20 s |
| `host_server.cpp` | background process | seconds |
| `host_info.cpp` | `--info`: details of the computer, for reports | seconds |
| `host_coff.cpp`, `host_link.cpp`, `host_asm_emit.hpp` | object files, linking, inline assembly | seconds |

These are the times of one part on its own. All of them compile at the same time, and a full build takes about 2 minutes.
The script builds only the parts whose source file, headers, options or compilers changed since the last time; `-List` shows
which ones, without building, and `-Clean` builds everything. To choose the parts yourself:

```powershell
powershell -ExecutionPolicy Bypass -Command "& scripts/build_windows.ps1 -Only optimize,main"
```

`-Arch sm_61,sm_75,sm_86,sm_120` makes one program for GTX 10 to RTX 50 cards. `scripts/package_release.ps1` does that and packs a zip
that works without the CUDA Toolkit.

With `-Only`, the other parts stay as they are, even if they are out of date. Run a build without it before the tests.

GitHub also builds everything for each pull request that changes the code, in about 3 minutes (`.github/workflows/build.yml`).
Its computers have no NVIDIA card, so the tests still have to be run by hand.

## CUDA settings that matter

Found by measuring, with CUDA 12.8 on one RTX 3060 Ti:

- **`arch_d`, `read_decls` and `parse_to_ir_*` need `-rdc=true`.** Otherwise ptxas compiles a copy of the parser for every kernel that uses it. Together
  with `--split-compile` and `--device-function-maxrregcount=64`, a build takes 2 minutes instead of 10.
- **`frontend` must not use `-rdc=true`:** compiling it then never finishes.
- **Functions for the card in shared headers are `inline`, not `static`.** With `static`, every `.cu` file adds its own copy to
  the program, and gpu2exe starts about 12 ms later.
- **Splitting `frontend.cu` did not help.** Three files instead of one took 3 seconds off a full build of 2 minutes, because the
  6 processor cores are busy already.
- **Share the work between the 32 lanes of a warp, and check that it is really shared.** For a while, one lane of
  the optimizer did nearly all the work on large functions. Nothing looked wrong, but it was four times slower. Timing
  each step with `clock64()` showed it.
- **Look again only at what changed.** The analysis of which registers are still needed keeps a list of blocks and
  skips every block whose successors stayed the same.
- **Give long functions more threads.** Three functions of SQLite took as long as the other 2500 together, because one
  warp of 32 threads handled each function. Functions of 1000 operations or more now get 256 threads.
- **Shared memory decides how many functions run at the same time.** A table of 20 KB in shared memory left room for only
  three groups of threads per processor. In normal GPU memory it is slower to read, but the total is much faster.
- **The largest function often decides the total time,** so measure with SQLite's `sqlite3VdbeExec` or Lua's `luaV_execute`, not only with many small functions.
- **Starting CUDA takes longer than compiling a small file.** That is what the background process is for.

## The optimizer

Environment names in this section use the default `GPU2EXE_` prefix from
`scripts/env_contract.json`; the canonical prefix derives from the tool name
(see the README environment contract). Legacy upstream `GPUCC_*` aliases remain
accepted where the contract declares them.

The parser writes simple code: every value goes through RAX and the stack. `optimize.cu` improves it in these steps:

| `GPU2EXE_PASSES` | Step |
|---:|---|
| 64 | `make_tables`: a dense `switch` jumps through a table |
| 1 | `stack_to_registers`: pushed values and call arguments use free registers |
| 2 | `forward`: copies, constants and addresses move to where they are used |
| 4 | `coalesce`: a value is computed in the register where it ends up |
| 8 | `promote_locals`: local variables get registers. Variables that are never needed at the same time can share one |
| 16 | `simplify_calls`: the stack is aligned once per function |
| 32 | `simplify_jumps`: jumps to jumps, and jumps to the next instruction |
| 128 | `reuse_values`: what was already computed or read is used again |
| 256 | global variables are read and written in one instruction |
| 512 | division by a constant becomes a multiplication |

Before that, `inline_calls.cu` copies small functions to the places that call them. `GPU2EXE_INLINE=0` turns this off.
Its default is `1,200,40,3000`: one round, at most 200 operations for a function without calls and 40 for one with calls,
and at most 3000 operations added to one caller.

Rules that must hold, because every step relies on them:

- `find_live` says for every operation which registers are needed afterwards. A step that keeps a value longer must
  mark that with `extend`.
- Each lane works on its own piece of a function and changes nothing outside it. A piece can start in the middle of a
  statement, so it may not assume anything about earlier code.
- An operation may not move past a jump if the other side of the jump can need its result.
- The result may not depend on how many lanes work on a function: that is 32 or 256.
- A register that holds a local variable has the variable's upper bits (zeros or sign) at the end of each
  statement, not in the middle of one.
- A step first decides and then changes, with a `sync()` in between, when lanes read each other's operations. The same
  program must give the same code every time.
- Memory that may be `volatile` has the flag `SEG_VOLATILE`: every access stays, and in the same order. `reuse_values`
  leaves out functions where `volatile_names.cu` cannot tell which statements use such memory.
- `_Atomic` is part of the type (`ADDR_ATOMIC`). Reads count as `volatile`, `=` is followed by a fence, and `++`, `--` and
  `op=` become one locked instruction (`gen_atomic_update`). The optimizer leaves out functions that write to such an
  object, as with inline assembly. A struct with `_Atomic` is only `volatile`.
- Functions with inline assembly are left alone. Functions that call `setjmp` keep their variables in memory.

## Finding a mistake

```powershell
python tests\win64\test_optimizer.py 1000 20      # 20 random programs, compared with Microsoft's compiler
```

If a program differs:

1. Set `GPU2EXE_PASSES` to a sum of the numbers above, to find the step. 0 turns the optimizer off, 1023 is everything.
   Stop the background process first: it only reads the variable when it starts.
   `GPU2EXE_LONG` is the number of operations from which a function gets 256 threads: 0 means all, 99999999 none.
2. Put `__asm__ __volatile__("");` at the start of functions. That keeps one function out of the optimizer, so it shows
   which one goes wrong.
3. Remove lines for as long as the result stays wrong, then look at the machine code with `dumpbin /disasm`.

`GPU2EXE_TRACE=1` (legacy `GPUCC_TRACE=1`) prints how long each stage takes.

If the same program does not give the same code every time, the result depends on which GPU thread comes first. That is
rare and hard to repeat, so build the optimizer with random pauses, here of at most 20,000 ns. They make it happen often:

```powershell
$env:NVCC_APPEND_FLAGS = "-DGPU2EXE_JITTER=20000"
powershell -ExecutionPolicy Bypass -Command "& scripts/build_windows.ps1 -Only optimize"
Remove-Item Env:NVCC_APPEND_FLAGS
python tests\win64\test_optimizer.py 1000 20
```

Then use `GPU2EXE_PASSES` to find the step. The next normal build leaves the pauses out again. They are in `sync()` and
before the atomic operations of `optimize.cu`; call `jitter()` in other places that you suspect. The idea comes from the
schedule tester of NVIDIA's [cuda-rust](https://github.com/NVIDIA/cuda-rust/tree/main/cuda-oxide/crates/ptx-schedule).
This way we found two mistakes: more than 440 variables in a function competed for the places in a table, and
`remove_dead` read operations that another lane was changing.

If gpu2exe hangs, or stops with "illegal instruction", and every small change of the code makes that disappear:

1. Run `python tests\win64\check_kernels.py`. When a function is so large that ptxas (CUDA 12.8) runs out of the registers
   B0-B15, with which the threads of a warp wait for each other, it borrows one that other threads are using. Then threads
   pass a barrier without the rest of their warp. The remedy is to split the function with `__noinline__`. This is why
   `forward()` consists of several functions. Adding `__syncwarp()` does not help: ptxas leaves it out.
2. Set `CUDA_ENABLE_COREDUMP_ON_EXCEPTION=1`, `CUDA_ENABLE_LIGHTWEIGHT_COREDUMP=1` and `CUDA_COREDUMP_FILE` to get a file that
   shows where every warp was. `cuobjdump -sass` shows the code at these addresses.

If a function crashes only when it is called from another `.cu` file: functions in the `.cuh` files must be `static`. nvcc fits
a function to the calls it sees in one `.cu` file, for example to a pointer that always points to local memory there. Without
`static`, the linker keeps one copy for all files, and that copy goes wrong when another file passes shared memory.

## Tests

`python scripts\test_all.py` runs everything below in about 2 minutes, several tests at the same time, and shows the output of
those that fail. `python scripts\test_all.py random cli` runs only these two. `python scripts\test_random.py --hours 8` tests new
random programs all night and keeps only the failures.

```powershell
powershell -ExecutionPolicy Bypass -File scripts\test_win64.ps1    # calling convention, language, runtime
python tests\win64\test_cli.py                                     # command line and error messages
python tests\win64\test_server.py                                  # background process
python tests\win64\test_conditions.py                              # random #if conditions
python tests\win64\test_limits.py                                  # very large input
python tests\win64\test_optimizer.py                               # random programs, and the same output every time
python tests\win64\test_initializers.py                            # random initial values, with and without inner braces
python tests\win64\test_division.py                                # division by constants
python tests\win64\check_kernels.py                                # a mistake of ptxas, see above
```

After a change to the generated code, also build Lua, SQLite, mbedTLS and TinyCC and run their tests. They find
mistakes that small tests do not. Two object files of the same program can differ in the
time in their header and in the order of the strings in `.rdata`, but not in their code.

Measure speed with `scripts/bench_windows.py`, on a computer that does nothing else.
