gpu2exe: compiles C, and a part of C++, on an NVIDIA graphics card into Windows programs.
https://github.com/sebvannistel/gpu2exe

Based on gpucc by Kristian Klemon (kklemon): https://github.com/kklemon/gpucc

EXPERIMENTAL. Do not use it for anything important.


What you need

  - Windows 11, 64-bit, and a processor with AVX2 (most since 2013)
  - An NVIDIA card: GTX 10 or 16, or RTX 20, 30, 40 or 50, with a current driver.
    This download is only tested on an RTX 3060 Ti with 8 GB. Please report how it goes on yours.
  - Visual Studio 2022 or its free Build Tools, with "Desktop development with C++":
    https://visualstudio.microsoft.com/downloads/
    gpu2exe uses the linker and the C library from it.

You do not need the CUDA Toolkit.


Try it

Unpack the whole zip, then double-click try.cmd. It compiles and runs the two examples.
Or open a terminal in this folder:

  build\gpu2exe examples\hello.c -o hello.exe
  hello.exe

  powershell -ExecutionPolicy Bypass -File cxx\cpp2exe.ps1 examples\hello.cpp -o hello2.exe
  hello2.exe

  build\gpu2exe --help

For SCons / cl.exe-style builds, the default hybrid compiler driver is:

  build\gpu2exe_driver.exe <cl args>

The Python reference driver in scripts\compiler_driver.py is only the optional fallback
(set the contract DRIVER variable, default GPU2EXE_DRIVER=python); the default
driver does not need Python.

Windows may warn about an unknown publisher: these programs are not signed. You can also build
gpu2exe yourself, see the project page.


Problems and questions: https://github.com/sebvannistel/gpu2exe/issues
Please add the full message, and what "build\gpu2exe --info" prints. Reports that everything works help too.


License: MIT, see LICENSE. The headers in mingw have their own licenses, see mingw\README.md.
gpu2exe.exe and front.exe contain parts of NVIDIA's CUDA runtime, which fall under NVIDIA's license:
https://docs.nvidia.com/cuda/eula/
