"""Compares thousands of random #if conditions with Microsoft's preprocessor.

    python tests/win64/test_conditions.py [seed]

Conditions use macros with parameters, ## and nested calls, which gpu2exe evaluates in several ways.
"""
import pathlib
import random
import re
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import toolchain_paths

GPU2EXE = toolchain_paths.exe_path(ROOT / "build")
VSWHERE = r"C:\Program Files (x86)\Microsoft Visual Studio\Installer\vswhere.exe"
COUNT = 4000
rng = random.Random(int(sys.argv[1]) if len(sys.argv) > 1 else 1)

MACROS = """
#define ZERO 0
#define ONE 1
#define BIG 0xF0
#define NEG (-3)
#define UNS 5u
#define EMPTY
#define ALIAS ONE
#define ALIAS2 ALIAS
#define RAW 2 + 3
#define FAMILY 100
#define DESK (FAMILY == 100)
#define PHONE (FAMILY == 3 || FAMILY == 2)
#define PART(x) (x)
#define BARE(x) x
#define TWICE(x) x * 2
#define MASK(v) ((v) & BIG)
#define PREREQ(a, b) (MAJ > (a) || (MAJ == (a) && MIN >= (b)))
#define MAJ 4
#define MIN 2
#define ADD3(a, b, c) (a) + b - (c)
#define NOARG() 7
#define HAS_ONE 1
#define HAS_TWO 0
#define HAS(x) HAS_ ## x
#define JOIN(a, b) a ## b
#define PROLOG(x) (!defined(HAS_ ## x)) && ((!defined(ONLY)) || (defined(ONLY) && defined(SPECIAL_ ## x)))
#define IGNORE(x) 1
#define USES_DEF(x) (defined(MAJ) && (x))
#define SELF SELF + 1
#define FN PART
#define LONG_ONE ((FAMILY >> 2) \\
    + 1)
"""
ATOMS = ["0", "1", "2", "7", "0x10", "3u", "010", "100L", "ZERO", "ONE", "BIG", "NEG", "UNS", "ALIAS", "ALIAS2", "RAW", "FAMILY",
         "DESK", "PHONE", "MAJ", "MIN", "NOT_THERE", "LONG_ONE", "SELF", "defined(ONE)", "defined NOT_THERE", "!defined(PART)", "defined ONE"]
BINARY = ["+", "-", "*", "&", "|", "^", "&&", "||", "&&", "||", "==", "!=", "<", ">", "<=", ">="]


def signed(text):
    """`x ? -1 : 1u` is unsigned in C, but not for Microsoft's preprocessor."""
    return text.replace("UNS", "ONE").replace("3u", "3")


def expr(depth, in_call=False):
    """A random condition; `defined` is not used in arguments, where compilers differ."""
    r = rng.random()
    if depth <= 0 or r < 0.2:
        a = rng.choice(ATOMS)
        return "MAJ" if in_call and "defined" in a else a
    e = lambda: expr(depth - 1, in_call)
    c = lambda: expr(depth - 1, True)
    if r < 0.5:
        op = rng.choice(BINARY)
        # In parentheses, because Microsoft's preprocessor reads `5 > 4 > 3` as `5 > (4 > 3)`.
        return f"({e()} {op} {e()})" if op[0] in "=!<>" else f"{e()} {op} {e()}"
    if r < 0.6:
        return f"({e()})"
    if r < 0.66:
        return rng.choice(["!", "-", "~", "+"]) + f"({e()})"
    return rng.choice([
        lambda: f"PART({c()})", lambda: f"PART ( {c()} )", lambda: f"BARE({c()})", lambda: f"TWICE({c()})", lambda: f"MASK({c()})",
        lambda: f"PREREQ({c()}, {c()})", lambda: f"ADD3({c()}, {c()}, {c()})", lambda: "NOARG()",
        lambda: f"HAS({rng.choice(['ONE', 'TWO', 'NONE', ' ONE '])})", lambda: f"JOIN({rng.choice(['MA', 'O', 'X', 'BI'])}, {rng.choice(['J', 'NE', 'G'])})",
        lambda: "MAJ" if in_call else f"PROLOG({rng.choice(['ONE', 'NONE'])})", lambda: f"IGNORE({c()})",
        lambda: "MIN" if in_call else f"USES_DEF({c()})", lambda: f"FN({c()})", lambda: f"PART({c()}) /* note */",
        lambda: f"PART(\\\n {c()})", lambda: f"({e()} ? {signed(e())} : {signed(e())})", lambda: f"EMPTY {e()}", lambda: f"PART(PART({c()}))",
    ])()


def table(conds, name):
    """C source with a table of answers. Every condition is asked again after a macro has changed."""
    r = random.Random(len(conds))
    parts = [MACROS + f"const char {name}[] = {{\n"]
    line = parts[0].count("\n")
    lines = {}
    for i, c in enumerate(conds):
        change = r.choice(["MAJ 5", "FAMILY 2", "ONE 0", "HAS_NONE 1", "ONLY 1", "NOT_THERE 6", "ZERO 9", "MAJ 4", "FAMILY 100", "ONE 1"])
        off = r.choice(["ONLY", "HAS_NONE", "NOT_THERE"])
        ask = f"#if {c}\n'1',\n#else\n'0',\n#endif\n"
        parts.append(f"{ask}#undef {change.split()[0]}\n#define {change}\n{ask}#undef {off}\n{ask}")
        lines[i] = (line, line + parts[-1].count("\n"))
        line = lines[i][1]
    return "".join(parts) + "0};\n", lines


def main():
    vs = subprocess.run([VSWHERE, "-latest", "-products", "*", "-property", "installationPath"], capture_output=True, text=True).stdout.strip()
    cl = sorted(pathlib.Path(vs, "VC", "Tools", "MSVC").glob("*/bin/Hostx64/x64/cl.exe"))[-1]
    conds = [expr(rng.randint(1, 4)) for _ in range(COUNT)]
    refused = []
    with tempfile.TemporaryDirectory(prefix="g2e_cond_") as tmp:
        d = pathlib.Path(tmp)
        while True:  # leave out what the reference refuses; it stops at the first one
            text, lines = table(conds, "answers")
            (d / "ref.c").write_text(text)
            ref = subprocess.run([str(cl), "/nologo", "/EP", "/Zc:preprocessor", "ref.c"], cwd=d, capture_output=True, text=True)
            m = re.search(r"ref\.c\((\d+)\): (fatal )?error (.*)", ref.stderr)
            if not m:
                break
            i = next(i for i, (a, b) in lines.items() if a < int(m.group(1)) <= b)
            refused.append((conds.pop(i), m.group(3)))
        want = "".join(re.findall(r"^'([01])',", ref.stdout, re.M))
        # The same conditions directly, and through a header that more files use.
        (d / "one.c").write_text(table(conds, "one")[0])
        (d / "conds.h").write_text(table(conds, "NAME")[0])
        for n in ("two", "three"):
            (d / f"{n}.c").write_text(f'#define NAME {n}\n#include "conds.h"\n')
        (d / "main.c").write_text("#include <stdio.h>\nextern const char one[], two[], three[];\nint main(void) { puts(one); puts(two); puts(three); return 0; }\n")
        r = subprocess.run([str(GPU2EXE), "main.c", "one.c", "two.c", "three.c", "-o", "t.exe"], cwd=d, capture_output=True, text=True)
        if r.returncode:
            print("FAILED ", r.stdout, r.stderr)
            return 1
        got = subprocess.run([str(d / "t.exe")], capture_output=True, text=True).stdout.split()
        bad = 0
        for name, g in zip(("one.c", "two.c", "three.c"), got):
            wrong = [k for k in range(len(want)) if g[k:k + 1] != want[k]]
            bad += len(wrong) + (len(g) != len(want))
            for k in wrong[:4]:
                print(f"FAILED  {name}: #if {conds[k // 3]!r} (time {k % 3 + 1}) must be {want[k]}")
        print(f"{len(got)} files with {len(want)} conditions, {want.count('1')} of them true: {bad} wrong ({len(refused)} left out)")
        return bad != 0 or len(got) != 3 or len(refused) > COUNT // 20


if __name__ == "__main__":
    sys.exit(main())
