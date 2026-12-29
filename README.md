<p align="center"><img src="assets/banner.png" alt="gpu2exe: C code, compiled on the GPU, into native Windows programs" width="100%"></p>

# gpu2exe

**Compiles C to native Windows x64 code on an NVIDIA GPU.**

> **Based on [gpucc](https://github.com/kklemon/gpucc) by Kristian Klemon (kklemon).** The compiler
> itself, from preprocessing to machine code on the GPU, is kklemon's work. gpu2exe adds the Windows part.
> It is an independent project, not an official version of gpucc.

| From gpucc | Added by gpu2exe |
|---|---|
| GPU preprocessor, lexer and parser | Native Windows build (nvcc + MSVC, no WSL) |
| GPU optimizer, register allocation and x86-64 code generation | Microsoft x64 calling convention |
| Parallel compilation of many files | Windows object files (COFF) with unwind data |
| | Windows type sizes (`long` is 32 bits) and stack probes |

**Status: experimental.** Do not use it for production builds.

## License

MIT, see [LICENSE](LICENSE). The original copyright notice is kept, and so is gpucc's commit
history. Its original documentation is in [docs/upstream](docs/upstream/README.md).
