"""Checks division by constants: it must give the same results as the processor's own division.

Usage: python tests/win64/test_division.py [seed]
"""
import pathlib
import random
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import toolchain_paths

GPU2EXE = toolchain_paths.exe_path(ROOT / "build")
TYPES = {"int": (32, True), "unsigned": (32, False), "long long": (64, True), "unsigned long long": (64, False)}
SMALL = ("signed char", "unsigned char", "short", "unsigned short")
rnd = random.Random(int(sys.argv[1]) if len(sys.argv) > 1 else 1)


def constants(bits, signed):
    top = 1 << (bits - signed)
    c = set(range(1, 130)) | {1000, 1461, 3600, 10007, 86400, 146097, 1000000007 % top}
    for k in range(7, bits - signed):
        c |= {(1 << k) - 1, 1 << k, (1 << k) + 1}
    c |= {(1 << 30) - 1, 1 << 30, (1 << 30) + 1, top - 1, top - 2, top // 3, top // 5}
    c |= {rnd.randrange(1, 1 << rnd.randint(2, bits - signed)) for _ in range(120)}
    c = sorted(x for x in c if 0 < x < top)
    return c + [-x for x in rnd.sample(c, 40)] + [-1] if signed else c


def source(name, bits, signed):
    """For every constant one function with the quotient, the remainder, both, and a mix; all against a real division."""
    word = f"{'' if signed else 'unsigned '}{'long long' if bits == 64 else 'int'}"
    end = ("" if signed else "u") + ("ll" if bits == 64 else "")
    cs = constants(bits, signed)
    out = ["extern int printf(const char *, ...);", f"typedef {word} T; typedef unsigned long long u64;", "extern T values[]; extern int num_values;"]
    small = rnd.choice(SMALL)
    for i, c in enumerate(cs):
        out.append(f"static __declspec(noinline) T q{i}(T a) {{ return a / {c}{end}; }}  static __declspec(noinline) T r{i}(T a) {{ return a % {c}{end}; }}\n"
                   f"static __declspec(noinline) T b{i}(T a, T b) {{ T q = a / {c}{end}, r = a % {c}{end}; return q ^ (r + b); }}\n"
                   f"static __declspec(noinline) T s{i}(T a, T *p) {{ {small} n = ({small})a; a = p[0] / {c}{end}; p[1] = n % {c}{end}; return a + n; }}")
    out.append(f"static const struct {{ T c; T (*q)(T), (*r)(T), (*b)(T, T), (*s)(T, T *); }} all[] = {{")
    out += [f"{{{c}{end}, q{i}, r{i}, b{i}, s{i}}}," for i, c in enumerate(cs)]
    out.append(f"""}};
int check_{name}(void) {{
    int i, k, bad = 0;
    for (i = 0; i < {len(cs)}; i++) for (k = 0; k < num_values + 6; k++) {{
        volatile T d = all[i].c;
        T c = d, a = k < num_values ? values[k] : (T)((u64)c * (u64)(k - num_values + 2) - (u64)(k & 1)), q, r, m[2];
        {small} n = ({small})a;
        {"if (c == -1 && a == (T)((u64)1 << " + str(bits - 1) + ")) continue;" if signed else ""}
        q = a / d; r = a % d; m[0] = a;
        if (all[i].q(a) != q || all[i].r(a) != r || all[i].b(a, 5) != (T)(q ^ (r + 5)) || all[i].s(a, m) != (T)(q + n) || m[1] != (T)(n % d)) {{
            if (bad++ < 5) printf("{name}: %lld by %lld\\n", (long long)a, (long long)c);
        }}
    }}
    return bad;
}}""")
    values = {0, 1, 2, 3, 5, 7, 9, 10, 99, 100}
    for k in range(3, bits + 1):
        values |= {(1 << k) - 1, 1 << k, (1 << k) + 1}
    values |= {rnd.getrandbits(rnd.randint(4, bits)) for _ in range(60)}
    if signed:
        values |= {-v for v in values}
    values = sorted({((v + (1 << (bits - 1))) % (1 << bits)) - (1 << (bits - 1)) if signed else v % (1 << bits) for v in values})
    lowest = -(1 << (bits - 1))
    text = [f"({v + 1}{end} - 1)" if v == lowest else f"{v}{end}" for v in values]
    return "\n".join(out).replace("extern T values[]; extern int num_values;", f"static T values[] = {{{', '.join(text)}}}; static int num_values = {len(values)};"), len(cs) * (len(values) + 6)


def main():
    checks = 0
    with tempfile.TemporaryDirectory(prefix="g2e_div_") as tmp:
        d = pathlib.Path(tmp)
        names = []
        for t, (bits, signed) in TYPES.items():
            names.append(t.replace(" ", "_"))
            text, n = source(names[-1], bits, signed)
            (d / f"{names[-1]}.c").write_text(text)
            checks += n
        (d / "main.c").write_text("extern int printf(const char *, ...);\n" + "".join(f"int check_{n}(void);\n" for n in names) +
                                  f"int main(void) {{ int bad = {' + '.join(f'check_{n}()' for n in names)}; printf(\"%d\\n\", bad); return bad != 0; }}\n")
        r = subprocess.run([str(GPU2EXE), "main.c", *[f"{n}.c" for n in names], "-o", "t.exe"], cwd=d, capture_output=True, text=True)
        if r.returncode:
            print("FAILED ", r.stdout, r.stderr)
            return 1
        r = subprocess.run([str(d / "t.exe")], capture_output=True, text=True, timeout=60)
        print(f"{r.stdout.strip().replace(chr(10), '; ')} wrong of {checks} divisions, exit {r.returncode}")
        return r.returncode


if __name__ == "__main__":
    sys.exit(main())
