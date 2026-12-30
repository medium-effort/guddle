# Contributing to gpu2exe

**Please join in. I would like to get as many pull requests as possible, and small ones count too:** a test program, a
clearer error message, a corrected sentence. You do not need to know compilers or CUDA to help.

## Where help is needed

**Good first steps**

- **Try it on your computer and [send a report](https://github.com/sebvannistel/gpu2exe/issues/new?template=1-computer.yml)**,
  also when everything works. So far gpu2exe has only been tested on [one PC](docs/computers.md), with one graphics card
  (RTX 3060 Ti). Another card, Windows 10, or another version of CUDA or Visual Studio is new information.
  `build\gpu2exe --info` prints the details for the report.
- **Send [C or C++ code that goes wrong](https://github.com/sebvannistel/gpu2exe/issues/new?template=2-wrong-code.yml).** The
  shorter the example, the easier it is to fix.
- **Add a test program** to `cxx/tests` or `tests/win64`. A test that fails today is useful too: open an issue with it.
- **Make the documentation clearer** wherever something was hard to follow.

**C**

- Errors for invalid C that is accepted now, such as `p->(x)`
- `u""` and `U""` strings, `#pragma comment(lib, ...)`, variables with `__declspec(dllimport)`
- 128-bit division, computed `goto`, SSE and AVX intrinsics
- Teach the optimizer to move work out of loops or divide by a constant without a division

More: [known limits](README.md#known-limits) and [next steps for C](docs/c-progress.md#next).

**C++**

- Anything from the [roadmap](README.md#roadmap): the goal is complete C++ on the GPU
- Test programs that use one part of C++ each
- Splitting the text into tokens in parallel; the C++ part still uses a single GPU thread for it

The new C++ front end in `cxx/front` changes every day. Please open an issue before you start something large there, so
that two people do not build the same thing.

## No NVIDIA graphics card?

You can still work on the C++ front end. It also builds as a normal CPU program, with only Visual Studio and Python:

```powershell
powershell -ExecutionPolicy Bypass -File cxx\build.ps1 -HostOnly
python cxx\test_meta.py --cpu
```

## Sending a pull request

1. Fork the repository and make a branch. How to build: [README](README.md#build-it). How the compiler works, how to
   rebuild only one part, and how to find a mistake: [docs/development.md](docs/development.md) for C,
   [cxx/README.md](cxx/README.md) for C++.
2. Change one thing per pull request. Small ones are easier to check.
3. Add a test that fails without your change, if there is something to test.
4. Run the tests for the part you changed, and write in the pull request which ones you ran. If you could not run
   some of them, just say so.
   GitHub also builds the C++ front end for the CPU and runs `test_meta.py` on every pull request. It has no graphics card,
   so it cannot test anything else.
5. For a claim about speed, give the times before and after, and your graphics card and processor.

Not finished yet? Open a draft pull request and say where you are stuck.

**What counts as correct:** the program must do the same as when Microsoft's compiler builds it. Something that is not
supported yet must give an error, never a wrong program.

Please leave personal data such as home folder paths out of code, tests and logs. To check for common cases,
create a local `.git/private-terms.txt` with one private term per line and run `python scripts/check_public.py --all`.

## License

gpu2exe is under the [MIT license](LICENSE), and your contribution will be too. If you include code from another
project, name it and its license in the pull request.

gpu2exe is based on [gpucc](https://github.com/kklemon/gpucc) by kklemon. An improvement that is not about Windows may
be useful there as well.
