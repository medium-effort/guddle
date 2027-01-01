"""Checks the gpu2exe command: C files in, working programs out, and clear errors for mistakes.

    python tests/win64/test_cli.py
"""
import concurrent.futures
import os
import pathlib
import re
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
TESTS = ROOT / "tests" / "win64"
sys.path.insert(0, str(ROOT / "scripts"))
import gpu_guard
import toolchain_paths

GPU2EXE = toolchain_paths.exe_path(ROOT / "build")

# A plain environment: no developer prompt and no other settings may be needed.
ENV = {k: v for k, v in os.environ.items() if k.upper() not in
       ("INCLUDE", "LIB", "LIBPATH", "VCTOOLSINSTALLDIR", "GPUCC_INCLUDE_DIR")}

LINE_ENDINGS = r"""#include <stdio.h>
#include <string.h>
#define TWO(a, b) \
    do { \
        a = b; \
    } while (0)
#define STR "a\
b"
#if defined(TWO) && \
    defined(STR)
int ok = 1;
#else
int ok = 0;
#endif
const char *multi = "one \
two";
#define S(x) #x
int main(void) {
    int v = 6;
    if (!v)
        TWO(v, 5);
    // a comment that continues \
    v = 7;
    printf("%d %d %s|%s|%d|%d|%s\n", ok, v, STR, multi, (int)strlen(multi), __LINE__, S(a \
 b));
    return 0;
}
"""

# name, source, text that the error message must contain
MISTAKES = [
    ("missing_header", '#include "typo.h"\nint main(void) { return 0; }', 'missing_header.c:1: file not found: #include "typo.h"'),
    ("missing_system_header", "int a;\n#include <stdoi.h>\nint main(void) { return 0; }", "missing_system_header.c:2: file not found"),
    ("missing_macro_header", '#define CONFIG "nope.h"\n#include CONFIG\nint main(void) { return 0; }', "missing_macro_header.c: file not found"),
    ("atomic_size", "#include <stdatomic.h>\n_Atomic struct { int a, b, c; } t;\nint main(void) { __typeof__(t) x = {1}; x = atomic_exchange(&t, x); return x.a; }",
     "atomic_operations_need_an_object_of_1_2_4_or_8_bytes"),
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
    ("int128_division", "int main(void) { __int128 a = 7, b = 2; return (int)(a / b); }", "128-bit integer is not supported"),
    ("label", "int main(void) { goto nope; return 0; }", "goto to a label that does not exist"),
    ("unresolved", "int foo(void);\nint main(void) { return foo(); }", "unresolved external symbol foo"),
]

# All ways to say that a function may not be copied to its callers. Functions with and without `static` are read by
# different parts of the compiler.
NOINLINE = [
    "__declspec(noinline) int F(int a) { BODY }",
    "static __declspec(noinline) int F(int a) { BODY }",
    "__declspec(noinline) static int F(int a) { BODY }",
    "__attribute__((noinline)) int F(int a) { BODY }",
    "static int __attribute__((__noinline__)) F(int a) { BODY }",
    "static __attribute__((unused, noinline)) int F(int a) { BODY }",
    "static int F(int a) __attribute__((noinline)); static int F(int a) { BODY }",
    "__declspec(noinline) int F(int a); int F(int a) { BODY }",
    "struct sF { int v; }; static __declspec(noinline) struct sF *F_(struct sF *p) { p->v++; return p; } "
    "static __declspec(noinline) int F(int a) { struct sF s; s.v = a * 3; return F_(&s)->v; }",
    "static __declspec(noinline) int F(a) int a; { BODY }",
]


def noinline_source(marked):
    """A program with one function for each way, and how often it calls them."""
    text = "\n".join(f.replace("F", f"f{i}").replace("BODY", "return a * 3 + 1;") for i, f in enumerate(NOINLINE))
    if not marked:
        for word in ("__declspec(noinline)", "__attribute__((noinline))", "__attribute__((__noinline__))", ", noinline"):
            text = text.replace(word, "")
    calls = " + ".join(f"f{i}(c)" for i in range(len(NOINLINE)))
    return f"{text}\nint main(int c, char **v) {{ return {calls}; }}\n"


def info():
    """--info is pasted into public issues, so it may not contain the user, the computer or a folder."""
    r = subprocess.run([str(GPU2EXE), "--info"], env=ENV, capture_output=True, text=True, timeout=60)
    names = [line[:15].strip() for line in r.stdout.splitlines()]
    want = ["Build", "gpu2exe", "Graphics card", "Driver", "Visual Studio", "Windows", "Processor"]
    private = [os.environ.get(k, "") for k in ("USERNAME", "COMPUTERNAME")] + [":\\", ":/"]
    leaked = any(len(p) > 1 and p.lower() in r.stdout.lower() for p in private)
    ok = r.returncode == 0 and list(dict.fromkeys(names)) == want and "unknown" not in r.stdout and not leaked
    return "--info", ok, r.stdout + r.stderr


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


INT128_VALUES = [0, 1, -1, 5, -7, 2**63, 2**64 - 1, 2**64, -2**64, 2**127 - 1, -2**127, 0x123456789ABCDEF0FEDCBA9876543210, -0x1234567890ABCDEF1122334455667788]
INT128_SHIFTS = [0, 1, 31, 63, 64, 65, 100, 127]
INT128_BINARY = ["+", "-", "*", "&", "|", "^", "==", "!=", "<", ">", "<=", ">="]


def int128_test():
    """C source that prints 128-bit calculations, and the output it must give."""
    m64, m128 = 2**64 - 1, 2**128 - 1
    signed = lambda v: (v & m128) - 2**128 if v & 2**127 else v & m128
    show = lambda v: f"{(v >> 64) & m64:x} {v & m64:x}\n"
    c = ["#include <stdio.h>",
         "typedef unsigned int u128 __attribute__((mode(TI)));", "typedef __int128 s128;",
         "typedef int s64 __attribute__((mode(DI)));", "typedef unsigned u8 __attribute__((__mode__(__QI__)));",
         "static void show(u128 v) { printf(\"%llx %llx\\n\", (unsigned long long)(v >> 64), (unsigned long long)v); }",
         "static const unsigned long long v[][2] = {"]
    c += [f"  {{ {(v >> 64) & m64:#x}ull, {v & m64:#x}ull }}," for v in INT128_VALUES]
    c += ["};", "static const int n[] = {" + ", ".join(map(str, INT128_SHIFTS)) + "};",
          "int main(void) {", "  int i, j;", f"  for (i = 0; i < {len(INT128_VALUES)}; i++) {{",
          "    u128 a = ((u128)v[i][0] << 64) | v[i][1], c; s128 x = (s128)a;",
          "    show(-a); show(~a); show(!a); show(a ? 1 : 2); show((u128)(int)x); show((s128)(unsigned)x); show((s64)x); show((u8)x);",
          f"    for (j = 0; j < {len(INT128_SHIFTS)}; j++) {{ show(a << n[j]); show(a >> n[j]); show(x >> n[j]); }}",
          f"    for (j = 0; j < {len(INT128_VALUES)}; j++) {{",
          "      u128 b = ((u128)v[j][0] << 64) | v[j][1]; s128 y = (s128)b;"]
    c += [f"      show(a {op} b); show(x {op} y);" for op in INT128_BINARY]
    c += ["      c = a; c += b; c ^= 3; c -= 1; c *= 7; show(c); show(a + 5); show(x - 9ll); show(3u - b);", "    }", "  }",
          "  show(((u128)1 << 100) - 1); show((s128)-5 >> 1);", "  return (int)sizeof(u128) + (int)sizeof(s64) + (int)sizeof(u8);", "}"]
    out = []
    for v in INT128_VALUES:
        a, x = v & m128, signed(v)
        s32, s64 = (a & 0xFFFFFFFF) - (2**32 if a & 2**31 else 0), (a & m64) - (2**64 if a & 2**63 else 0)
        out += [-a, ~a, int(not a), 1 if a else 2, s32, a & 0xFFFFFFFF, s64, a & 255]
        for n in INT128_SHIFTS:
            out += [a << n, a >> n, x >> n]
        for w in INT128_VALUES:
            b, y = w & m128, signed(w)
            for op in INT128_BINARY:
                out += [int(eval(f"a {op} b")), int(eval(f"x {op} y"))]
            out += [((((a + b) & m128) ^ 3) - 1) * 7, a + 5, x - 9, 3 - b]
    out += [2**100 - 1, -3]
    return "\n".join(c) + "\n", "".join(map(show, out))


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
    return name, got == (want_rc, expected), repr(got)[:600]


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


def noinline(d):
    counts = []
    for marked in (False, True):
        (d / f"noinline{marked}.c").write_text(noinline_source(marked))
        r = subprocess.run([str(GPU2EXE), f"noinline{marked}.c"], cwd=d, env={**ENV, "GPUCC_TRACE": "1"}, capture_output=True, text=True)
        m = re.search(r"Inlined (\d+) calls", r.stdout + r.stderr)
        rc = program(d, f"noinline{marked}.exe")[0] if r.returncode == 0 else None
        counts.append((int(m[1]) if m else None, rc))
    want = len(NOINLINE) * 4
    return "noinline", counts == [(len(NOINLINE) + 1, want), (0, want)], counts


def run_checks():
    temp = pathlib.Path(tempfile.gettempdir())
    before = set(temp.glob("gpu2exe_*"))
    if "--server" in sys.argv:  # run the same checks through the background process
        subprocess.run([str(GPU2EXE), "--server-start"], check=True)
    with tempfile.TemporaryDirectory(prefix="gpu2exe test ") as t:
        d = pathlib.Path(t)  # the folder name contains spaces on purpose
        (d / "hello.c").write_text(HELLO)
        (d / "bom.c").write_bytes(b"\xef\xbb\xbf" + HELLO.replace("\n", "\r\n").encode())
        (d / "fine.c").write_text(NOT_ERRORS)
        (d / "one.c").write_text("#include <stdio.h>\nint two(void);\nint main(void) { printf(\"%d\\n\", two()); return 0; }\n")
        (d / "two.c").write_text("int two(void) { return 42; }\n")
        weak_defs = ("int helper(int);\n"
                     "__attribute__((weak)) int shared_fn(int x) { return helper(x) * 3 + 1; }\n"
                     "__attribute__((weak)) int shared_data = 40;\n")
        (d / "weak1.c").write_text(weak_defs + "int from_one(void) { return shared_fn(2) + shared_data; }\n")
        (d / "weak2.c").write_text(weak_defs + "int from_two(void) { return shared_fn(2) + shared_data; }\n")
        (d / "weak_main.c").write_text("#include <stdio.h>\nint from_one(void); int from_two(void);\n"
                                       "int helper(int x) { return x + 1; }\n"
                                       "int main(void) { printf(\"%d %d\\n\", from_one(), from_two()); return 0; }\n")
        (d / "wild").mkdir()
        for f in ("one.c", "two.c"):
            (d / "wild" / f).write_text((d / f).read_text())
        (d / "wild" / "config.h").write_text("#define SEVEN 7\n#define MORE <more.h>\n#include MORE\n")
        (d / "wild" / "more.h").write_text("#define EIGHT 8\n")
        (d / "macro.c").write_text("#include <stdio.h>\n#include CONFIG\nint main(void) { printf(\"%d %d\\n\", SEVEN, EIGHT); return 0; }\n")
        source, int128 = int128_test()
        (d / "int128.c").write_text(source)
        (d / "lib.c").write_text("__declspec(dllexport) int add(int a, int b) { return a + b; }\n"
                                 "int __declspec(dllexport) seven(void) { return 7; }\n")
        (d / "shared1.c").write_text("#include <stdio.h>\n#include <strings.h>\nint both, list[100]; static int own; double real; int *p = &both, *q = &list[5];\n"
                                     "void other(void);\nint main(void) { both = 5; list[7] = 6; own = 3; real = 2.5; other();\n"
                                     "    printf(\"%d %d %d %g\\n\", *p, q[2], own, real); return strcasecmp(\"A\", \"a\"); }\n")
        (d / "shared2.c").write_text("int both, list[100]; static int own; double real;\n"
                                     "void other(void) { both++; list[7]++; own++; real *= 2; }\n")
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
            (builds, d, "a variable declared in two files", ["shared1.c", "shared2.c", "-o", "shared.exe"], "shared.exe", [], "6 7 3 5\n"),
            (builds, d, "weak duplicate definitions (COMDAT)", ["weak1.c", "weak2.c", "weak_main.c", "-o", "weak.exe"], "weak.exe", [], "50 50\n"),
            (builds, d, "wildcard", ["wild/*.c", "-o", "wild.exe"], "wild.exe", [], "42\n"),
            (builds, d, "dirent.h", ["dir.c"], "dir.exe", [], "1\n"),
            (builds, d, "Windows API", [str(TESTS / "winapi.c"), "-lws2_32", "-lshlwapi", "-o", "winapi.exe"], "winapi.exe", [],
             "threads 400000 1200000 400000 exit 42\ncas 400000 7\nwsa 0\nwindow 1 quit 55\nwide-5 1\n"),
            (builds, d, "all bundled headers", [str(TESTS / "headers.c"), "-o", "headers.exe"], "headers.exe", [],
             "9223372036854775807 1.41 260\n1 1 1\n1 31 128\n"),
            (builds, d, "macros", [str(TESTS / "macros.c"), "-o", "macros.exe"], "macros.exe", [], "all macro checks passed\n"),
            (builds, d, "runtime functions", [str(TESTS / "runtime.c"), "-o", "runtime.exe"], "runtime.exe", [],
             "1 1 0 4 0 -1 1\n1 1\nabc 0 0 1.5 -2.0\nv() f(in) | x y\nv() f(out) l(3) l(5) l() |\n"
             "f(a) v() | -v\n?() ?() ?() |\n"),
            (builds, d, "inline asm and runtime intrinsics", [str(TESTS / "inline_asm.c"), "-o", "inline_asm.exe"], "inline_asm.exe", [],
             "inline_asm: ok\n"),
            (builds, d, "volatile", [str(TESTS / "volatile.c"), "-o", "volatile.exe"], "volatile.exe", [], "volatile memory is used as often as written\n"),
            (builds, d, "atomics", [str(TESTS / "atomics.c"), "-o", "atomics.exe"], "atomics.exe", [],
             "5 13\n13 12\n240 15\n1 9\n0 9\n15 15\n14 14\n0\n7 3\n"),
            (builds, d, "_Atomic and stdatomic.h with threads", [str(TESTS / "atomic_threads.c"), "-o", "atomic_threads.exe"], "atomic_threads.exe", [],
             "5 7 7\n7 5 5\n250 252 252\n255 0\n255 255\n-128 -128\n-3 -28 -28\n0 0 65535\n105673\n15\n1 0\n"
             "2.125 2.5 3\n25\n6\n1\n10 30 40\n20 1\n9 9 4 9\n6 11 9\n9 73 65 66\n255 200\n200 44\n-28 -29\n0 4 4\n"
             "1 4 6\n2.125 1 -1\n32 16 2\n1 2\n200000 200000 -200000 400000 -200000\n200000 64 -3392 100000 200000\n"
             "200000 200000001400000 15 0 200000 0\n400\n0\n0 1 1 0 3\n"),
            (builds, d, "#include with a macro", ["-DCONFIG=\"wild/config.h\"", "-Iwild", "macro.c"], "macro.exe", [], "7 8\n"),
            (builds, d, "128-bit integers", ["int128.c"], "int128.exe", [], int128, 25),
            (dll, d),
            (info,),
            *([] if "--server" in sys.argv else [(noinline, d)]),  # the background process keeps its trace to itself
            (objects, d),
        ] + [(mistake, d, *m) for m in MISTAKES]
        with concurrent.futures.ThreadPoolExecutor(3) as pool:  # each compile needs its own GPU memory
            results = list(pool.map(lambda j: j[0](*j[1:]), jobs))
    with tempfile.TemporaryDirectory(prefix="g2e_eol_") as eol:  # the same file with Linux and Windows line endings
        outputs = []
        for name, end in (("lf", b"\n"), ("crlf", b"\r\n")):
            (pathlib.Path(eol) / f"{name}.c").write_bytes(LINE_ENDINGS.encode().replace(b"\n", end))
            r = subprocess.run([str(GPU2EXE), f"{name}.c", "-o", f"{name}.exe"], cwd=eol, env=ENV, capture_output=True, text=True)
            outputs.append(subprocess.run([f"{eol}\\{name}.exe"], capture_output=True, text=True).stdout if r.returncode == 0 else r.stderr)
    results.append(("both kinds of line endings", outputs == ["1 6 ab|one two|7|24|a b\n"] * 2, outputs))
    left = [p for p in set(temp.glob("gpu2exe_*")) - before if p.is_dir()]  # files belong to a background process
    results.append(("temporary files are removed", not left, left))
    failed = 0
    for name, ok, detail in results:
        print(f"ok      {name}" if ok else f"FAILED  {name}\n        {detail}")
        failed += not ok
    print(f"{len(results) - failed} of {len(results)} checks passed")
    return 1 if failed else 0


def main():
    no_global = "--no-global-guard" in sys.argv
    with gpu_guard.acquire("gpu", workspace=ROOT, no_global_guard=no_global, label="test_cli.py"):
        return run_checks()


if __name__ == "__main__":
    sys.exit(main())
