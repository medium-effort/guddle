"""Checks the gpu2exe command: C files in, working programs out, and clear errors for mistakes.

    python tests/win64/test_cli.py
"""
import concurrent.futures
import os
import pathlib
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
TESTS = ROOT / "tests" / "win64"
GPU2EXE = ROOT / "build" / "gpu2exe.exe"

# A plain environment: no developer prompt and no other settings may be needed.
ENV = {k: v for k, v in os.environ.items() if k.upper() not in
       ("INCLUDE", "LIB", "LIBPATH", "VCTOOLSINSTALLDIR", "GPUCC_INCLUDE_DIR")}

# name, source, text that the error message must contain
MISTAKES = [
    ("missing_header", '#include "typo.h"\nint main(void) { return 0; }', 'missing_header.c:1: file not found: #include "typo.h"'),
    ("missing_system_header", "int a;\n#include <stdoi.h>\nint main(void) { return 0; }", "missing_system_header.c:2: file not found"),
    ("intrinsics", "#include <emmintrin.h>\nint main(void) { return 0; }", "does not support SSE/AVX"),
    ("error_line", "#if 1\n#error stop here\n#endif\nint main(void) { return 0; }", "error_line.c:2: #error stop here"),
    ("undeclared", "int main(void) { return cuont; }", "in function 'main': this name is not declared: cuont"),
    ("undeclared_in_loop", "int main(void) { int i; for (i = 0; i < limit; i++) {} return 0; }", "not declared: limit"),
    ("undeclared_in_table", "int a;\nint *t[] = { &a, &b };\nint main(void) { return t[1] == 0; }", "not declared: b"),
    ("undeclared_in_static", "int main(void) { static void *t[] = { (void *)main, (void *)nothing }; return t[1] == 0; }", "not declared: nothing"),
    ("unknown_type", "int main(void) { foo_t x; return 0; }", "not declared: foo_t"),
    ("semicolon", "int main(void) { int x = 1\n return x; }", "missing `;`"),
    ("semicolon_return", "int main(void) { return 0 }", "missing `;`"),
    ("semicolon_call", "int puts(const char *);\nint main(void) { puts(\"a\") puts(\"b\"); return 0; }", "missing `;`"),
    ("empty_init", "int main(void) { int x = ; return x; }", "expected an expression"),
    ("half_expression", "int main(void) { int x = 3 + ; return x; }", "expected an expression"),
    ("brace", "int main(void) { if (1) { return 0; }", "brace has no partner"),
    ("paren", "int main(void) { return (1 + 2; }", "missing `;`"),
    ("call_paren", "int puts(const char *);\nint main(void) { puts(\"a\"; return 0; }", "missing `;`"),
    ("index", "int main(void) { int a[3] = {0}; return a[1; }", "missing `;`"),
    ("if_paren", "int main(void) { if 1) return 2; return 0; }", "missing `;`"),
    ("stray", "int main(void) { return 0 @ 1; }", "does not belong in C code"),
    ("label", "int main(void) { goto nope; return 0; }", "goto to a label that does not exist"),
    ("unresolved", "int foo(void);\nint main(void) { return foo(); }", "unresolved external symbol foo"),
]

HELLO = '#include <stdio.h>\nint main(void) { printf("hello\\n"); return 0; }\n'
NOT_ERRORS = r'''
#include <stdio.h>
#if 0
#include "does_not_exist.h"
#error never seen
it's fine @ here `too`
#endif
/*
#error in a comment
#include "nor_this.h"
*/
#if defined(__has_include)
#if __has_include("nope.h")
#include "nope.h"
#endif
#endif
#define EMPTY
#define SWAP(a, b) do { int t = a; a = b; b = t; } while (0)
struct p { int x, y; };
int main(void) {
    int a = 1, b = 2, i;
    struct p q = { .y = 4, .x = 3 }, *r = &q;
    ;;
    SWAP(a, b);
    for (;;) break;
    for (i = 0; ; i++) if (i > 3) break;
    { EMPTY; }
    printf("%d %d %d %d %d %s\n", a, b, r->x, r->y, ({ int k = i; k * 2; }), "@`#error");
    return 0;
}
'''


def gpu2exe(d, *args):
    r = subprocess.run([str(GPU2EXE), *args], cwd=d, env=ENV, capture_output=True, text=True, timeout=60)
    return r.returncode, r.stdout + r.stderr


def program(d, exe, *args):
    r = subprocess.run([str(d / exe), *args], cwd=d, capture_output=True, text=True, timeout=30)
    return r.returncode, r.stdout


def mistake(d, name, source, expected):
    (d / f"{name}.c").write_text(source)
    rc, out = gpu2exe(d, f"{name}.c", "-o", f"{name}.exe")
    ok = rc == 1 and expected in out and not (d / f"{name}.exe").exists()
    return f"mistake: {name}", ok, f"exit {rc}: {out.strip()[:300]}"


def builds(d, name, args, exe, run_args, expected, want_rc=0):
    rc, out = gpu2exe(d, *args)
    if rc != 0:
        return name, False, f"exit {rc}: {out.strip()[:300]}"
    got = program(d, exe, *run_args)
    return name, got == (want_rc, expected), repr(got)


def dll(d):
    rc, out = gpu2exe(d, "-shared", "lib.c", "-o", "lib.dll")
    if rc != 0:
        return "DLL", False, out.strip()[:300]
    return builds(d, "DLL", ["use.c", "lib.lib", "-o", "use"], "use.exe", ["a b"], "5 7 a b\n", 4)


def objects(d):
    for f in ("one", "two"):
        rc, out = gpu2exe(d, "-c", f"{f}.c", "-o", f"{f}.obj")
        if rc != 0:
            return "object files", False, out.strip()[:300]
    return builds(d, "object files", ["one.obj", "two.obj", "-o", "objs.exe"], "objs.exe", [], "42\n")


def main():
    temp = pathlib.Path(tempfile.gettempdir())
    before = set(temp.glob("gpu2exe_*"))
    with tempfile.TemporaryDirectory(prefix="gpu2exe test ") as t:
        d = pathlib.Path(t)  # the folder name contains spaces on purpose
        (d / "hello.c").write_text(HELLO)
        (d / "bom.c").write_bytes(b"\xef\xbb\xbf" + HELLO.replace("\n", "\r\n").encode())
        (d / "fine.c").write_text(NOT_ERRORS)
        (d / "one.c").write_text("#include <stdio.h>\nint two(void);\nint main(void) { printf(\"%d\\n\", two()); return 0; }\n")
        (d / "two.c").write_text("int two(void) { return 42; }\n")
        (d / "wild").mkdir()
        for f in ("one.c", "two.c"):
            (d / "wild" / f).write_text((d / f).read_text())
        (d / "lib.c").write_text("__declspec(dllexport) int add(int a, int b) { return a + b; }\n"
                                 "int __declspec(dllexport) seven(void) { return 7; }\n")
        (d / "use.c").write_text("#include <stdio.h>\nint add(int, int); int seven(void);\n"
                                 "int main(int c, char **v) { printf(\"%d %d %s\\n\", add(2, 3), seven(), v[1]); return c + 2; }\n")
        (d / "dir.c").write_text("#include <dirent.h>\n#include <stdio.h>\n#include <string.h>\nint main(void) {\n"
                                 "    DIR *p = opendir(\".\"); struct dirent *e; int n = 0;\n"
                                 "    while ((e = readdir(p))) n += !strcmp(e->d_name, \"dir.c\");\n"
                                 "    closedir(p); printf(\"%d\\n\", n); return 0; }\n")
        jobs = [
            (builds, d, "one command", ["hello.c", "-o", "hello.exe"], "hello.exe", [], "hello\n"),
            (builds, d, "byte order mark, CRLF, default name", ["bom.c"], "bom.exe", [], "hello\n"),
            (builds, d, "valid code gives no errors", ["fine.c", "-O2", "-Wall"], "fine.exe", [], "2 1 3 4 8 @`#error\n"),
            (builds, d, "two files", ["one.c", "two.c", "-o", "both.exe"], "both.exe", [], "42\n"),
            (builds, d, "wildcard", ["wild/*.c", "-o", "wild.exe"], "wild.exe", [], "42\n"),
            (builds, d, "dirent.h", ["dir.c"], "dir.exe", [], "1\n"),
            (builds, d, "Windows API", [str(TESTS / "winapi.c"), "-lws2_32", "-lshlwapi", "-o", "winapi.exe"], "winapi.exe", [],
             "threads 400000 1200000 400000 exit 42\ncas 400000 7\nwsa 0\nwindow 1 quit 55\nwide-5 1\n"),
            (builds, d, "all bundled headers", [str(TESTS / "headers.c"), "-o", "headers.exe"], "headers.exe", [],
             "9223372036854775807 1.41 260\n1 1 1\n1 31 128\n"),
            (builds, d, "runtime functions", [str(TESTS / "runtime.c"), "-o", "runtime.exe"], "runtime.exe", [],
             "1 1 0 4 0 -1 1\n1 1\nabc 0 0 1.5 -2.0\nv() f(in) | x y\nv() f(out) l(3) l(5) l() |\n"
             "f(a) v() | -v\n?() ?() ?() |\n"),
            (builds, d, "atomics", [str(TESTS / "atomics.c"), "-o", "atomics.exe"], "atomics.exe", [],
             "5 13\n13 12\n240 15\n1 9\n0 9\n15 15\n14 14\n0\n"),
            (dll, d),
            (objects, d),
        ] + [(mistake, d, *m) for m in MISTAKES]
        with concurrent.futures.ThreadPoolExecutor(3) as pool:  # each compile needs its own GPU memory
            results = list(pool.map(lambda j: j[0](*j[1:]), jobs))
    results.append(("temporary files are removed", not set(temp.glob("gpu2exe_*")) - before, ""))
    failed = 0
    for name, ok, detail in results:
        print(f"ok      {name}" if ok else f"FAILED  {name}\n        {detail}")
        failed += not ok
    print(f"{len(results) - failed} of {len(results)} checks passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
