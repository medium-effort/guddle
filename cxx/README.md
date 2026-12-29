# C++ on the GPU

**Goal: compile full C++ on the GPU, up to programs that use Microsoft's real `<vector>` and `<iostream>`.**

Status: experimental, and far from that goal. This folder is not part of `gpu2exe.exe` yet.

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
| Namespaces, nested types, partial specialization, SFINAE, parameter packs, `constexpr` | next |
| Microsoft's `<type_traits>` | |
| Microsoft's `<vector>`, first with exceptions turned off | |
| Exceptions, Microsoft's class layout and function names | |
| Microsoft's `<iostream>` | |

## Build and test

```powershell
powershell -ExecutionPolicy Bypass -File cxx\build.ps1
python cxx\test.py
```

The tests need `build\gpu2exe.exe`. Every program in `tests` is also built with Microsoft's compiler, and the output
must be identical. Programs named `x_*` are not valid C++ and must be rejected.

## Speed

RTX 3060 Ti against one core of a Ryzen 5 5500, both running the prototype's own code, on a generated program with
745,098 tokens (`gen_many_types.py 3000`):

| | GPU | One CPU core |
|---|---:|---:|
| Reading declarations | 3 ms | 3.5 ms |
| Building 42,161 functions from templates | about 30 ms | 200 to 270 ms |

With about 1,400 functions the CPU core is slightly faster. Splitting the text into tokens is slow in the prototype
(620 ms) because it uses a single GPU thread there; gpu2exe itself does this step in parallel.
