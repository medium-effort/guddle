# C++ on the GPU

This folder turns C++ into C on the GPU. gpu2exe then turns the C into a Windows program. Small programs with Microsoft's
real `<vector>`, `<string>`, `<map>`, `<memory>`, `<algorithm>`, `<functional>` and `<variant>` work. It is a preview:
`<iostream>` and exceptions do not work yet, and larger programs can fail.

## Try it

First [build gpu2exe](../README.md#build-it). Then, from the main folder:

```powershell
powershell -ExecutionPolicy Bypass -File cxx\build.ps1
powershell -ExecutionPolicy Bypass -File cxx\cpp2exe.ps1 cxx\tests\o_vector.cpp -o o_vector.exe
.\o_vector.exe
```

It prints the prime numbers below 100, and checks of how vectors grow, copy, move and destroy what they hold.
What is not supported gives an error with file and line. `-KeepC` keeps the C code, if you want to read it.

## Tests

```powershell
python cxx\test.py              # all, on the GPU
python cxx\test.py o_vector     # only tests with this in the name
```

Every program is also built with Microsoft's compiler, and output and exit code must be identical.
Result on 2026-12-30: **36 of 36 on the GPU**, and 36 of 36 with the front end on the CPU.

| Programs in [tests](tests) | What they check |
|---|---|
| `a_overload` to `g_gen20` | Overloads, classes, destructors, virtual functions, templates, a small smart pointer |
| `app_*` | Eight small everyday programs: bank, graph, cache, matrix, shapes, word count and others |
| `h_namespace`, `i_members`, `j_inherit` | Names, members, conversions, several base classes |
| `k_move`, `l_constexpr`, `m_misc` | Moving, parameter packs, constants, structured bindings, bit-fields, function pointers |
| `n_lambda`, `v_local` | Lambdas, classes inside functions |
| `o_vector`, `p_lists`, `u_arrays`, `z_braces` | `<vector>`, lists in braces, `typeid`, arrays of objects |
| `q_algorithm`, `r_string`, `s_memory`, `t_containers` | Sorting, `std::function`, strings, smart pointers, maps, sets and other containers |
| `w_tables`, `y_deduce`, `za_memptr` | Constant tables, `std::variant`, class templates without written arguments, pointers to members |
| `x_ambig`, `x_nomatch` | Not valid C++: both compilers must refuse them |

[test_meta.py](test_meta.py) checks types and constants: the files in [tests/meta](tests/meta), and 10,220 questions about
Microsoft's `<type_traits>`. The right answers come from Microsoft's compiler. A second copy has every answer wrong, and
there all of them must fail.

## Without a GPU

The front end can also be built for the CPU. It needs only Visual Studio's C++ tools and Python, not CUDA, and builds in
seconds. This is the easiest way to work on it.

```powershell
powershell -ExecutionPolicy Bypass -File cxx\build.ps1 -HostOnly
python cxx\test_meta.py --cpu
python cxx\test.py --cpu --order 1
```

The last command does need gpu2exe, for the C code. On a GPU, threads finish in any order. `--order 1` does all work
backwards and `--order 2` mixes it, which finds results that depend on the order.

## How it works

1. Microsoft's `cl` puts the headers together on the CPU, as C++17 with exceptions turned off.
2. **Declarations are read in parallel.** Every token decides on its own whether a declaration starts there. Then one GPU
   thread reads each declaration. Names are only recorded. What they mean is worked out when they are used.
3. **Functions are written in waves.** One GPU thread writes one function. When it needs a function that does not exist yet,
   it adds it to a shared table, and the next wave writes it.
4. **Templates are kept as text** and read again for each set of arguments. What has been worked out once is remembered for
   all threads.
5. The [printer](front/print.cuh) writes the C code on the GPU, one thread per piece. The CPU puts the pieces in order.

GPU threads have a small stack, 32 KB here, and templates can need each other in long chains. A thread that has used 3/8 of
its stack puts the next constant, type or choice in the shared table and stops. Another thread works it out in the next
wave, and then the first one runs again.

`prototype.cu` is the first, much smaller front end. It showed that this can work. Build it with `-Name prototype`.

[Contributions](../CONTRIBUTING.md) are welcome, also small test programs that fail.

## Speed

**The GPU is much slower than one CPU core here, for now.** The same front end on an RTX 3060 Ti and on one core of a Ryzen 5
5500, middle value of five runs, without compiling the C and linking:

| Program | Step | GPU | One CPU core |
|---|---|---:|---:|
| `o_vector`, 218,314 tokens | Reading: tokens and declarations | 63 ms | 26 ms |
| | Choosing, filling in and writing 391 functions and variables | 543 ms | 12 ms |
| `t_containers` | Reading | 81 ms | 40 ms |
| | Writing | 1,374 ms | 24 ms |

- Splitting the text into tokens took 204 ms with one GPU thread. It now takes 26 ms with one thread for every 256 characters.
- Writing is slow because small programs give the GPU little to do at the same time: long chains of templates need one short
  round after another, and the CPU starts each round.
- With enough work the picture turns around. The prototype built 42,161 functions from templates in about 30 ms on the GPU, and
  in 200 to 270 ms on one CPU core.
