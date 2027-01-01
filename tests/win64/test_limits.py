"""Large inputs: every function, symbol and macro must survive, or the compile must fail loudly.

Usage: python tests/win64/test_limits.py [path to the compiler]
Generates its inputs in a temporary folder; needs no headers and no linker.
"""
import os, struct, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, os.path.join(ROOT, "scripts"))
import toolchain_paths

CC = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else os.path.join(ROOT, "build", toolchain_paths.exe_name())


def coff_symbols(path):
    """Returns {name: section number} and the number of relocations with an invalid symbol."""
    d = open(path, "rb").read()
    _, nsec, _, symoff, nsym, opt = struct.unpack_from("<HHIIIH", d)
    strtab, names, i, valid = symoff + 18 * nsym, {}, 0, set()
    while i < nsym:
        e = d[symoff + 18 * i : symoff + 18 * i + 18]
        if e[:4] == b"\0\0\0\0":
            a = strtab + struct.unpack_from("<I", e, 4)[0]
            name = d[a : d.index(b"\0", a)]
        else:
            name = e[:8].rstrip(b"\0")
        names[name.decode()] = struct.unpack_from("<h", e, 12)[0]
        valid.add(i)
        i += 1 + e[17]
    bad = 0
    for s in range(nsec):
        h = 20 + opt + 40 * s
        off, _, count = struct.unpack_from("<IIH", d, h + 24)
        flags = struct.unpack_from("<I", d, h + 36)[0]
        first = 0
        if flags & 0x01000000:  # more than 65535 relocations: the real count is in the first entry
            count, first = struct.unpack_from("<I", d, off)[0], 1
        for r in range(first, count):
            bad += struct.unpack_from("<I", d, off + 10 * r + 4)[0] not in valid
    return names, bad


def compile_files(folder, files):
    for name, text in files.items():
        with open(os.path.join(folder, name), "w") as f:
            f.write(text)
    out = os.path.join(folder, "out")
    os.makedirs(out, exist_ok=True)
    r = subprocess.run([CC, "-c", "--outdir", out] + [os.path.join(folder, n) for n in files if n.endswith(".c")],
                       capture_output=True, text=True, timeout=120)
    return r, out


def functions(n):
    return "\n".join(f"int f{i}(int x) {{ return x + {i}; }}" for i in range(n)) + "\n"


def prototypes(n):
    return "\n".join(f"int p{i}(int x);" for i in range(n)) + "\nint last(int x) { return p0(x) + p%d(x); }\n" % (n - 1)


def macros(n):
    return "\n".join(f"#define M_{i} {i}" for i in range(n)) + (
        f"\n#ifndef M_{n - 1}\nint guard_is_broken;\n#endif\nint last(void) {{ return M_0 + M_{n - 1}; }}\n")


def check(name, files, expected, unwanted=(), must_fail=None):
    with tempfile.TemporaryDirectory() as folder:
        r, out = compile_files(folder, files)
        left = [f for f in os.listdir(out)]
        if must_fail is not None:
            ok = r.returncode != 0 and must_fail in r.stderr and not left
            detail = "" if ok else f"rc={r.returncode} left={left[:3]} stderr={r.stderr.strip()[:200]!r}"
        elif r.returncode != 0:
            ok, detail = False, f"rc={r.returncode} {r.stderr.strip()[:200]!r}"
        else:
            missing, bad, extra = [], 0, []
            for src, names in expected.items():
                syms, b = coff_symbols(os.path.join(out, src[:-2] + ".o"))
                bad += b
                missing += [n for n in names if syms.get(n, 0) <= 0]
                extra += [n for n in unwanted if n in syms]
            ok = not missing and not bad and not extra
            detail = "" if ok else f"missing {len(missing)} {missing[:3]}, invalid references {bad}, unwanted {extra}"
    print(f"{'ok  ' if ok else 'FAIL'} {name} {detail}")
    return ok


def variables(n):
    return ("int many(int x) {\n" + "".join(f"int v{i} = x + {i};\n" for i in range(n)) + "for (int k = 0; k < x; k++) {\n" +
            "".join(f"v{i} += v{(i * 7 + 1) % n} ^ k;\n" for i in range(n)) + "}\nreturn " + " + ".join(f"v{i}" for i in range(n)) + ";\n}\n")


def check_same(name, text, times=8):
    """The optimizer's table has room for 440 variables. Which ones get a place may not depend on which GPU thread comes first."""
    seen, error = set(), ""
    with tempfile.TemporaryDirectory() as folder:
        for _ in range(times):
            r, out = compile_files(folder, {"a.c": text})
            if r.returncode != 0:
                error = f"rc={r.returncode} {r.stderr.strip()[:200]!r}"
                break
            data = bytearray(open(os.path.join(out, os.listdir(out)[0]), "rb").read())
            data[4:8] = bytes(4)  # time of the compilation
            seen.add(bytes(data))
    ok = not error and len(seen) == 1
    print(f"{'ok  ' if ok else 'FAIL'} {name} {error or ('' if ok else f'{len(seen)} different files in {times} compiles')}")
    return ok


def check_full(limits):
    """Just below a limit the code must compile. Above it there must be an error: leaving something out gives a wrong program."""
    failed = []
    with tempfile.TemporaryDirectory() as folder:
        for name, fits, too_many, text, message in limits:
            for n, expected in ((fits, None), (too_many, message)):
                r, _ = compile_files(folder, {"a.c": text(n)})
                if (r.returncode != 0 or r.stderr) if expected is None else (r.returncode == 0 or expected not in r.stderr):
                    failed.append(f"{n} x {name}: rc={r.returncode} {r.stderr.strip()[:120]!r}")
    print(f"{'FAIL' if failed else 'ok  '} full tables give an error {'; '.join(failed)}")
    return not failed


def body(text):
    return "int f(int x) { int r = x;\n" + text + "\nreturn r; }\n"


def nested_structs(n):
    return ("struct S0 { int a; };\n" + "".join(f"struct S{i} {{ struct S{i - 1} s; int b; }};\n" for i in range(1, n + 1)) +
            f"struct S{n} g = {'{' * (n + 1)}7{'}' * (n + 1)};\n")


DEEP, FULL, INIT = "nested too deeply", "too many variables", "an initializer, constant or struct is nested too deeply"
LIMITS = [
    ("if {", 62, 65, lambda n: body("if (x) { r++;" * n + "}" * n), DEEP),
    ("if {", 62, 200, lambda n: body("if (x) { r++;" * n + "}" * n), DEEP),
    ("do {", 62, 65, lambda n: body("do { r++;" * n + "} while (0);" * n), DEEP),
    ("if", 60, 200, lambda n: body("if (x)" * n + "r++;"), DEEP),
    ("switch", 32, 33, lambda n: body("switch (x) { case 1:" * n + "r++;" + "}" * n), DEEP),
    ("-", 100, 300, lambda n: body("r = " + "- " * n + "x;"), DEEP),
    ("break", 1000, 1100, lambda n: body("while (1) {" + "if (x == 5) break;" * n + "}"), FULL),
    ("continue", 500, 600, lambda n: body("while (r--) {" + "if (x == 5) continue;" * n + "}"), FULL),
    ("variable", 2000, 2100, lambda n: body("".join(f"int v{i} = x;" for i in range(n))), FULL),
    ("struct in a struct", 15, 20, nested_structs, INIT),
    ("array dimension", 12, 13, lambda n: "int a" + "[2]" * n + ";\nint f(void) { return sizeof a; }\n", INIT),
    ("(1 ? in a constant", 30, 40, lambda n: "enum { E = " + "(1 ? " * n + "1" + " + 1 : 0)" * n + " };\nint a[E];\n", INIT),
]


def main():
    small = "int helper(int);\nint small(int x) { return helper(x) + helper(x + 1); }\n"
    ok = [
        check("9000 functions", {"a.c": functions(9000)}, {"a.c": [f"f{i}" for i in range(9000)]}),
        check("30000 functions", {"a.c": functions(30000)}, {"a.c": [f"f{i}" for i in range(30000)]}),
        check("12000 prototypes", {"a.c": prototypes(12000)}, {"a.c": ["last"]}),
        check("16000 macros", {"a.c": macros(16000)}, {"a.c": ["last"]}, ["guard_is_broken"]),
        check("40000 macros", {"a.c": macros(40000)}, {"a.c": ["last"]}, ["guard_is_broken"]),
        # A full table in one file must not damage its neighbours.
        check("large file next to small ones", {"a.c": small, "b.c": prototypes(12000), "c.c": small},
              {"a.c": ["small"], "b.c": ["last"], "c.c": ["small"]}),
        check("70000 macros are refused", {"a.c": macros(70000)}, {}, must_fail="too many macros"),
        check("200000 functions are refused", {"a.c": functions(200000)}, {}, must_fail="too many"),
        check_same("700 variables in a function, the same every time", variables(700)),
        check_full(LIMITS),
    ]
    print(f"{sum(ok)} of {len(ok)} passed")
    return 0 if all(ok) else 1


if __name__ == "__main__":
    sys.exit(main())
