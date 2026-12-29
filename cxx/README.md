# C++ on the GPU

**Goal: compile full C++ on the GPU, up to programs that use Microsoft's real `<vector>` and `<iostream>`.**

Status: experimental, far from that goal, and being worked on now. This folder is not part of `gpu2exe.exe` yet; `cpp2exe.ps1` runs both.

**Pull requests are very welcome**, from a test program to a whole step of the list below. The new front end can be built
and tested without an NVIDIA graphics card. Start with [CONTRIBUTING.md](../CONTRIBUTING.md).

## Try it

Build gpu2exe first (see the [main README](../README.md)), then:

```powershell
powershell -ExecutionPolicy Bypass -File cxx\build.ps1
powershell -ExecutionPolicy Bypass -File cxx\cpp2exe.ps1 cxx\tests\e_template.cpp -o e_template.exe
```

**Works in small programs:** classes, constructors and destructors, overloads, operators, virtual functions,
templates, `auto`, range-based `for`, `new` and `delete`.

**Does not work yet:** `<vector>`, `<iostream>` and the rest of the C++ standard library, namespaces, lambdas,
exceptions, and most larger programs. Only simple C headers such as `<stdio.h>` can be used.

## How it works

1. The front end turns C++ into C on the GPU.
2. gpu2exe turns that C into an `.exe`, also on the GPU.

Two ideas make C++ fit on a GPU:

- **Declarations are read in parallel.** Every token decides on its own whether a declaration starts there. Then one
  GPU thread reads each declaration. Names are only recorded; what they mean is worked out when they are used.
- **Templates are built in waves.** One GPU thread writes one function. When it needs a function that does not exist
  yet, it adds it to a shared table, and the next wave writes it. A function that needs an `auto` return type which is
  not known yet is simply done again in the next wave.

## Steps

| Step | State |
|---|---|
| Overloads, classes, destructors, virtual calls, simple templates | done in `prototype.cu` |
| Reading all declarations of Microsoft's `<vector>` | done in `front.cu` |
| Namespaces, nested types, partial specialization, SFINAE, parameter packs, constants | done in `front.cu`, for types and constants |
| Microsoft's `<type_traits>` | about 50 of its checks and conversions, on up to 53 types, answer the same as Microsoft's compiler |
| Choosing between functions: argument deduction, overloads, constructors, `constexpr` functions | being worked on now |
| Writing C from the new front end | next |
| Microsoft's `<vector>`, first with exceptions turned off | next milestone |
| Straight to machine code on the GPU, without C in between | after `<vector>` |
| Exceptions, lambdas, Microsoft's class layout and function names | |
| Microsoft's `<iostream>` | |

## Build and test

```powershell
powershell -ExecutionPolicy Bypass -File cxx\build.ps1
python cxx\test.py

powershell -ExecutionPolicy Bypass -File cxx\build.ps1 -Name front
powershell -ExecutionPolicy Bypass -File cxx\build.ps1 -Name front -HostOnly
python cxx\test_meta.py
```

The tests need `build\gpu2exe.exe`. Every program in `tests` is also built with Microsoft's compiler, and the output
must be identical. Programs named `x_*` are not valid C++ and must be rejected.

`test_meta.py` tests the new front end, on the CPU and on the GPU. It checks every `static_assert` in `tests/meta` and
asks 10,220 questions about Microsoft's `<type_traits>`; the right answers come from Microsoft's compiler. A second
copy has every answer wrong, and there all of them must fail.

The front end reports what it cannot do yet as an error, never as a guess. Still missing around types: constructors and
conversions written by the user, `noexcept(...)` of an expression, calls that need a choice between functions, classes
with bit-fields or `alignas`.

## Deep templates

GPU threads have a small stack (32 KB here), and templates can need each other in long chains. A thread that has used
half of its stack puts the next constant or alias in a shared table and stops. Another thread works it out in the next
wave, and then the first one runs again. Endless recursion ends after 100 waves with an error.

## Speed

RTX 3060 Ti against one core of a Ryzen 5 5500, both running the prototype's own code, on a generated program with
745,098 tokens (`gen_many_types.py 3000`):

| | GPU | One CPU core |
|---|---:|---:|
| Reading declarations | 3 ms | 3.5 ms |
| Building 42,161 functions from templates | about 30 ms | 200 to 270 ms |

With about 1,400 functions the CPU core is slightly faster. Splitting the text into tokens is slow in the prototype
(620 ms) because it uses a single GPU thread there; gpu2exe itself does this step in parallel.

The new front end does not beat one CPU core yet. Same code on both, five runs each:

| | GPU | One CPU core |
|---|---:|---:|
| 10,220 questions about `<type_traits>` | 22 to 28 ms | 19 ms |
| Reading the 11,568 declarations of `<vector>` | 35 ms (one run) | 6 ms (one run) |
| Splitting `<vector>` into 217,306 tokens (one GPU thread) | 204 ms (one run) | 4 ms (one run) |

Long chains of templates are the worst case, because only one thread has work.
