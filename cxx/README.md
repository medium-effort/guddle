# C++ on the GPU

gpu2exe has two C++ front ends. Both produce C for the GPU C compiler. The experimental one can compile
examples that use Microsoft's C++ standard library, including a [prime number sieve](tests/o_vector.cpp)
built with `std::vector`. Both front ends are incomplete.

| If you want to… | Use | Build output |
|---|---|---|
| Compile a small standalone file with `cpp2exe.ps1` | [Default prototype](prototype.cu) | `build\prototype.exe` |
| Try examples with lambdas, namespaces or C++ library headers | [Experimental front end](front.cu) | `build\front.exe` |
| Check types and constants without a GPU | [CPU build of the experimental front end](#type-tests-without-a-gpu) | `build\front.cpu.exe` |

Run the commands below from the repository root. For the executable examples, first
[build gpu2exe](../README.md#build-it). The test scripts were run with Python 3.14.

## Try the vector example

```powershell
powershell -ExecutionPolicy Bypass -File cxx\build.ps1 -Name front
python cxx\test.py --front front o_vector
.\build\cxx\o_vector.exe
```

The test builds [o_vector.cpp](tests/o_vector.cpp) with both compilers and compares the output and exit
status. Look for `1 of 1 passed`. Running the executable yourself prints the 25 primes below 100 along with
checks on vector growth, copying, moving, object lifetimes and nested vectors.

The option `--front front` tells the test driver to use `build\front.exe`.
The separate `cpp2exe.ps1` command always uses the prototype.

## Try the default prototype

```powershell
powershell -ExecutionPolicy Bypass -File cxx\build.ps1
powershell -ExecutionPolicy Bypass -File cxx\cpp2exe.ps1 cxx\tests\e_template.cpp -o e_template.exe
.\e_template.exe
python cxx\test.py
```

The prototype supports small programs with classes, constructors, destructors, virtual calls, templates,
`auto`, range-based `for`, `new` and `delete`. It can use simple C headers such as `<stdio.h>`.
It lacks namespaces, lambdas and the C++ standard library.

## Test coverage

The default suite checks nine cases. The experimental suite runs those same cases plus 14 more.
To run all 23 after building `front.exe`, use

```powershell
python cxx\test.py --front front
```

On 2026-12-29, the experimental front end passed **22 of 23 cases on the GPU** and **23 of 23 on
the CPU** with [this revision](https://github.com/sebvannistel/gpu2exe/tree/68cf626).
Only `t_containers` failed. The GPU front end reported an undeclared name in Microsoft's headers
on both the full run and a repeat of that example. The `o_vector` example passed both times.

For 21 programs the test compares output and exit status with a Microsoft build. The two files named
`x_*` contain invalid calls that both compilers must reject. To run just one case, append its name without
`.cpp` to the command above.

| Experimental examples | What they exercise |
|---|---|
| [h_namespace](tests/h_namespace.cpp), [i_members](tests/i_members.cpp), [j_inherit](tests/j_inherit.cpp) | Namespace lookup, class members, conversions, multiple inheritance and virtual calls |
| [k_move](tests/k_move.cpp), [l_constexpr](tests/l_constexpr.cpp), [m_misc](tests/m_misc.cpp) | Forwarding, parameter packs, structured bindings, compile-time evaluation, bit-fields and function pointers |
| [n_lambda](tests/n_lambda.cpp) | Captures by value and reference, generic lambdas and returned lambdas |
| [o_vector](tests/o_vector.cpp), [p_lists](tests/p_lists.cpp) | Microsoft's `<vector>`, initializer lists and `typeid` |
| [q_algorithm](tests/q_algorithm.cpp), [r_string](tests/r_string.cpp) | Sorting, searching, `std::function`, strings and string views |
| [s_memory](tests/s_memory.cpp) | Smart pointers, tuples, `std::optional` and `std::array` |
| [t_containers](tests/t_containers.cpp) | Maps, sets, lists, deques, queues and stacks. Failed on the GPU |
| [u_arrays](tests/u_arrays.cpp) | Array allocation, initialization and destruction |

These programs exercise specific operations. Coverage of the standard library, Microsoft's class layout
and its symbol names is partial. Deep templates can exhaust a GPU thread's stack. Exceptions and
`<iostream>` remain unsupported. A larger program may fail or produce incorrect output.

## Type tests without a GPU

With Visual Studio's C++ tools and Python, you can run the type tests without CUDA or `gpu2exe.exe`.

```powershell
powershell -ExecutionPolicy Bypass -File cxx\build.ps1 -Name front -HostOnly
python cxx\test_meta.py --cpu
```

[test_meta.py](test_meta.py) checks the files in [tests/meta](tests/meta) and 10,220 generated questions
about Microsoft's `<type_traits>`. Microsoft's compiler supplies the reference answers. A second copy
reverses those answers to check that the front end rejects incorrect assertions. Both the CPU and GPU
builds accepted all 10,220 correct answers and rejected all 10,220 incorrect ones.

With both `front.cpu.exe` and `front.exe` built, `python cxx\test_meta.py` runs the same checks on both.
For the executable tests, `python cxx\test.py --front front --cpu` moves only the C++ front end to the CPU.
Compiling the resulting C still requires the GPU.

## How the experimental front end works

1. The [test driver](test.py) runs Microsoft's `cl` on the CPU to preprocess C++17 source and headers
   with `_HAS_EXCEPTIONS=0`.
2. The GPU reads declarations in parallel. The front end resolves names, chooses overloads, evaluates
   constants and instantiates templates as needed. Work that depends on another result can resume in a
   later round. Each GPU thread has a 32 KB stack.
3. The [C printer](front/print.cuh) generates declarations and function bodies on the GPU.
   The [host code](front/main.cuh) orders the pieces and writes the C file.
4. gpu2exe compiles the C on the GPU. Microsoft's linker creates the Windows program on the CPU,
   using the Microsoft C++ library.

Direct machine code generation without the C step is a longer-term goal. See the [roadmap](../README.md#roadmap)
for the remaining work. [Contributions](../CONTRIBUTING.md) are welcome, including small test cases.

## Speed

These earlier measurements cover individual steps in the C++ front ends. They exclude the time
to compile the generated C and link the executable. See the [C benchmarks](../docs/benchmarks.md)
for complete C builds.

RTX 3060 Ti against one core of a Ryzen 5 5500, both running the prototype's own code, on a generated program with
745,098 tokens (`gen_many_types.py 3000`):

| | GPU | One CPU core |
|---|---:|---:|
| Reading declarations | 3 ms | 3.5 ms |
| Building 42,161 functions from templates | about 30 ms | 200 to 270 ms |

With about 1,400 functions the CPU core was slightly faster. Splitting the text into tokens took 620 ms
because the prototype used a single GPU thread for that step. The C compiler does it in parallel.

In an earlier version of the experimental front end, one CPU core was faster on the following tasks.
The type test ran five times and the two `<vector>` measurements ran once each.

| | GPU | One CPU core |
|---|---:|---:|
| 10,220 questions about `<type_traits>` | 22 to 28 ms | 19 ms |
| Reading the 11,568 declarations of `<vector>` | 35 ms (one run) | 6 ms (one run) |
| Splitting `<vector>` into 217,306 tokens (one GPU thread) | 204 ms (one run) | 4 ms (one run) |

Long chains of templates are the worst case, because only one thread has work.
