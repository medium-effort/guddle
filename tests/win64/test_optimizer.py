"""Checks the optimizer: random C programs must give the same results as with Microsoft's compiler.

Usage: python tests/win64/test_optimizer.py [first seed] [number of programs]

The order in which C runs the calls in `f() + g()` is not fixed, so functions with side effects are only
called in statements of their own. Every program has functions with integers of all sizes, floating point, structs, arrays, pointers, loops,
switches and calls. They avoid everything that C leaves undefined, so all compilers must agree.
"""
import os
import pathlib
import random
import re
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import toolchain_paths

GPU2EXE = pathlib.Path(os.environ.get("GPU2EXE_TEST", toolchain_paths.exe_path(ROOT / "build")))
FUNCS = 30

INTS = {"signed char": (8, 1), "unsigned char": (8, 0), "short": (16, 1), "unsigned short": (16, 0), "int": (32, 1),
        "unsigned": (32, 0), "long long": (64, 1), "unsigned long long": (64, 0)}
HEAD = """
extern int printf(const char *, ...);
typedef unsigned long long u64;
struct S { int a; unsigned char b; short c; long long d; double e; struct { unsigned x, y; } in; float f; };
struct P { int x, y; };
struct Q { long long v[5]; };
static int gi = 3; static unsigned ga[16]; static long long gl[8]; static double gd[8]; static unsigned char gb[32];
static struct S gs[4];
static u64 mix(u64 h, u64 v) { h ^= v + 0x9e3779b97f4a7c15ull + (h << 6) + (h >> 2); return h * 1099511628211ull; }
static u64 mixd(u64 h, double d) { union { double d; u64 u; } c; c.d = d; if (d != d) c.u = 1; return mix(h, c.u); }
static struct P mkp(int x, int y) { struct P p; p.x = y; p.y = x; return p; }
static struct Q mkq(long long x) { struct Q q; int i; for (i = 0; i < 5; i++) q.v[i] = x * (i + 1); return q; }
static struct S mks(int a, double e) { struct S s = {0}; s.a = a; s.e = e; s.in.y = (unsigned)a * 3u; s.f = 0.5f; return s; }
static long long sump(struct P p, struct Q q, struct S *s) { return (long long)p.x - p.y + q.v[1] + q.v[4] + s->a; }
static double avg(double a, float b, double c, double d, double e, int f) { return a * 0.5 + b - c * d + e / (f | 1); }
static int seven(int a, int b, int c, int d, int e, int f, long long g) { return (int)((unsigned)a + 3u * (unsigned)b - (unsigned)c + ((unsigned)d ^ (unsigned)e) + (unsigned)f * (unsigned)g); }
static int clampi(int a, int lo, int hi) { if (a < lo) return lo; if (a > hi) return hi; return a; }
static unsigned bits(unsigned a) { unsigned n = 0; while (a) { a &= a - 1; n++; } return n; }
static short narrow(long long a) { a = a * 3 + 1; return (short)a; }
static struct S *at(int i) { return &gs[i & 3]; }
static double pickd(double a, double b, int k) { return k & 1 ? a : b; }
static int kind(int a) { switch (a & 7) { case 0: return 3; case 1: case 2: return a; case 5: return gi; default: return -a; } }
static int both(int a, int b) { return clampi(a, -9, 9) + kind(b); }
static int counter(int a) { static int n; n += a & 3; return n; }
static void bump(int *p, long long *q) { *p = (int)((unsigned)*p + 7u); *q ^= *p; }
"""


class Func:
    def __init__(self, rnd, name, earlier):
        self.r, self.name, self.earlier = rnd, name, earlier
        self.vars, self.floats, self.loops, self.count = {}, [], [], 0

    def pick(self, *a):
        return self.r.choice(a)

    def const(self):
        r = self.r
        return r.choice([str(r.randint(0, 9)), str(r.randint(0, 300)), hex(r.getrandbits(31)), str(-r.randint(1, 200)),
                         hex(r.getrandbits(32)) + "u", hex(r.getrandbits(63)) + "ll", "0", "1", "255", "65535"])

    def index(self, size, depth):
        if self.loops and self.r.random() < 0.6:
            i = self.r.choice(self.loops)
            return self.pick(f"{i} & {size - 1}", f"({i} + {self.r.randint(0, 5)}) & {size - 1}", f"(unsigned)({i} * 3) % {size}u")
        return f"(unsigned)({self.integer(depth - 1)}) % {size}u" if self.r.random() < 0.5 else f"({self.integer(depth - 1)}) & {size - 1}"

    def place(self, depth):
        """An integer that can be read or assigned."""
        r = self.r.random()
        if r < 0.62 and self.vars:
            return self.r.choice(list(self.vars))
        return self.r.choice([
            lambda: f"ga[{self.index(16, depth)}]", lambda: f"la[{self.index(8, depth)}]", lambda: f"gl[{self.index(8, depth)}]",
            lambda: f"gb[{self.index(32, depth)}]", lambda: f"s.{self.pick('a', 'b', 'c', 'd', 'in.x', 'in.y')}",
            lambda: f"ps->{self.pick('a', 'b', 'c', 'd', 'in.x', 'in.y')}", lambda: f"gs[{self.index(4, depth)}].{self.pick('a', 'b', 'c', 'd', 'in.y')}",
            lambda: "gi", lambda: "p.x", lambda: "p.y", lambda: f"q.v[{self.r.randint(0, 4)}]", lambda: "taken", lambda: "*pt",
            lambda: f"lb[{self.r.randint(0, 3)}]", lambda: f"cp[{self.index(16, depth)}]"])()

    def integer(self, depth):
        r = self.r
        if depth <= 0:
            return self.const() if r.random() < 0.3 else self.place(0)
        e = lambda: self.integer(depth - 1)
        return r.choice([
            lambda: self.place(depth), lambda: self.place(depth), self.const,
            lambda: f"((u64)({e()}) {self.pick('+', '-', '*')} (u64)({e()}))",
            lambda: f"((unsigned)({e()}) {self.pick('+', '-', '*')} (unsigned)({e()}))",
            lambda: f"((int)((unsigned)({e()}) {self.pick('+', '-', '*')} (unsigned)({e()})))",
            lambda: f"(({e()}) {self.pick('&', '|', '^')} ({e()}))",
            lambda: f"(({self.pick(*INTS)})({e()}))",
            lambda: f"((unsigned)({e()}) {self.pick('<<', '>>')} (({e()}) & 31))",
            lambda: f"((u64)({e()}) {self.pick('<<', '>>')} (({e()}) & 63))",
            lambda: f"((int)({e()}) >> {r.randint(0, 31)})", lambda: f"((long long)({e()}) >> {r.randint(0, 63)})",
            lambda: f"((unsigned)({e()}) {self.pick('/', '%')} {self.pick('1u', '2u', '3u', '7u', '10u', '16u', '100u', '641u', '0x80000000u', '4294967295u')})",
            lambda: f"((int)({e()}) {self.pick('/', '%')} {self.pick('1', '2', '3', '5', '-7', '10', '16', '1000', '1073741824', '2147483647')})",
            lambda: f"((unsigned)({e()}) {self.pick('/', '%')} ((unsigned)({e()}) | 1u))",
            lambda: f"((long long)(int)({e()}) {self.pick('/', '%')} ((long long)(({e()}) & 0xffff) + 1))",
            lambda: f"(({self.cond(depth - 1)}) ? ({e()}) : ({e()}))",
            lambda: f"({self.cond(depth - 1)})",
            lambda: f"(~({e()}))", lambda: f"((unsigned)-(long long)(int)({e()}))",
            lambda: f"((int)({self.floating(depth - 1)} > 1e9 ? 5 : {self.pick('3', 'gi')}))",
            lambda: f"seven((int)({e()}), (int)({e()}), (int)({e()}), (int)({e()}), (int)({e()}), (int)({e()}), (long long)({e()}))",
            lambda: f"mkp((int)({e()}), (int)({e()})).{self.pick('x', 'y')}",
            self.rotation, self.rotation,
            lambda: f"clampi((int)({e()}), {r.randint(-50, 0)}, {r.randint(1, 50)})", lambda: f"bits((unsigned)({e()}))",
            lambda: f"narrow((long long)({e()}))", lambda: f"at((int)({e()}))->{self.pick('a', 'b', 'c', 'd')}",
            lambda: f"kind((int)({e()}))", lambda: f"both((int)({e()}), (int)({e()}))",
            lambda: f"((unsigned)({e()}) * {self.pick('1u', '2u', '4u', '12u', '64u', '0x80000000u', '2654435761u')})",
            lambda: f"((int)((unsigned)({e()}) * {self.pick('1u', '3u', '8u', '24u')} + {self.pick('0u', '1u')}))" if depth < 2 else self.rotation(),
        ])()

    def moved(self):
        """A pointer or index that changes just before a branch, and is used on one side or on both."""
        r = self.r
        t, base, size = r.choice([("unsigned char", "gb", 32), ("unsigned", "ga", 16), ("long long", "gl", 8)])
        k, at = r.randint(1, 3), r.randint(0, size - 5)
        use = lambda: r.choice([f"u0 = (unsigned)*m;", f"u1 += (unsigned)(m - {base});", f"u0 ^= (unsigned)m[1]; m = {base};", f"*m = ({t})u0;",
                                f"i += (int)*m & 1;", f"u1 = (unsigned)i;", f"u0 = (unsigned){base}[i];", f"i = (int)({base}[i] & 3);"])
        change = r.choice([f"m += {k};", "m++;", f"i += {k};", "i++;", "m++; i++;"])
        cond = self.cond(1)
        shape = r.randint(0, 2)
        body = (f"{change} if ({cond}) {{ {use()} }} {use()}" if shape == 0 else f"{change} if ({cond}) {{ {use()} }} else {{ {use()} }} {use()}" if shape == 1 else
                f"int w; for (w = 0; w < 2; w++) {{ {change} if ({cond}) {{ {use()} break; }} }}")
        return f"{{ {t} *m = {base} + {at % 2}; long long i = {at % 2}; {body} u1 += (unsigned)(m - {base}) + (unsigned)i; }}"

    def maybe(self):
        """An assignment that may not happen, and then a condition that depends on it."""
        v, a, b = self.r.choice(list(self.vars)), self.r.randint(0, 9), self.r.randint(0, 9)
        change = self.pick(f"({self.cond(1)}) {self.pick('&&', '||')} ({v} = {b});", f"({self.cond(1)}) ? ({v} = {b}) : (u0 ^= 1);",
                           f"({self.cond(1)}) ? ({v} = {a + 1}) : ({v} = {b});", f"h += ({self.cond(1)}) && ({v} = {b}, u1 & 1);")
        return f"{self.pick(f'{v} = {a}; ', '')}{change} if ({self.pick(v, f'{v} == {b}', f'{v} != {a}')}) u1 += {self.r.randint(3, 99)};"

    def rotation(self):
        """A rotation, or something that only looks like one."""
        r = self.r
        bits = r.choice([32, 32, 64])
        t = "unsigned" if bits == 32 else "u64"
        x = y = f"({t}){self.place(0)}"
        k = r.randint(1, bits - 1)
        m = bits - k
        odd = r.random()
        if odd < 0.15:
            m = r.randint(1, bits - 1)
        elif odd < 0.25:
            y = f"({t}){self.place(0)}"
        elif odd < 0.35:
            x = y = x.replace("(unsigned)", "(int)").replace("(u64)", "(long long)")
        left, right = f"(({x}) << {k})", f"(({y}) >> {m})"
        if "(int)" in x or "(long long)" in x:
            left = f"(({t})({x}) << {k})"
        if r.random() < 0.5:
            left, right = right, left
        both = f"({left} {self.pick('|', '|', '|', '^', '+')} {right})"
        return both if r.random() < 0.6 else f"({both} ^ ({t}){self.place(0)} ^ {both})"

    def call(self, depth):
        if not self.earlier:
            return self.const()
        return f"{self.r.choice(self.earlier)}((int)({self.integer(depth)}), (unsigned)({self.integer(depth)}), (long long)({self.integer(depth)}), {self.floating(depth)})"

    def cond(self, depth):
        r = self.r
        e = lambda: self.integer(depth - 1)
        cmp = lambda: self.pick("<", ">", "<=", ">=", "==", "!=")
        if depth <= 0:
            return f"({self.place(0)}) {cmp()} ({self.const()})"
        return r.choice([
            lambda: f"(int)({e()}) {cmp()} (int)({e()})", lambda: f"(unsigned)({e()}) {cmp()} (unsigned)({e()})",
            lambda: f"(long long)({e()}) {cmp()} (long long)({e()})", lambda: f"({self.floating(depth - 1)}) {cmp()} ({self.floating(depth - 1)})",
            lambda: f"({self.cond(depth - 1)}) {self.pick('&&', '||')} ({self.cond(depth - 1)})", lambda: f"!({self.cond(depth - 1)})",
            lambda: f"(({e()}) & {1 << r.randint(0, 12)}) != 0", lambda: f"!({e()})",
        ])()

    def floating(self, depth):
        r = self.r
        if depth <= 0:
            return r.choice(self.floats + ["1.5", "0.25", "-3.0", "s.e", "ps->e", "(double)s.f", f"gd[{r.randint(0, 7)}]"])
        e = lambda: self.floating(depth - 1)
        return r.choice([
            lambda: f"({e()} {self.pick('+', '-', '*')} {e()})", lambda: f"({e()} {self.pick('+', '-', '*')} {e()})",
            lambda: f"({e()} / ({e()} * 0.0 + 4.0))", lambda: f"(double)(int)({self.integer(depth - 1)})",
            lambda: f"(double)(({self.integer(depth - 1)}) & 0xffff)", lambda: f"(-({e()}))", lambda: f"({self.cond(depth - 1)} ? {e()} : {e()})",
            lambda: f"pickd({e()}, {e()}, (int)({self.integer(depth - 1)}))",
            lambda: f"avg({e()}, 0.5f, {e()}, {e()}, {e()}, (int)({self.integer(depth - 1)}))", lambda: f"(double)(float)(({self.integer(0)}) & 1023)",
        ])()

    def tame(self, e):  # keeps values finite
        return f"tame({e})"

    def statement(self, depth):
        r = self.r
        pad = "    "
        kind = r.random()
        if kind < 0.30 or depth <= 0:
            return pad + r.choice([
                lambda: f"{self.place(1)} = {self.integer(3)};", lambda: f"{self.place(1)} {self.pick('&', '|', '^')}= {self.integer(2)};",
                lambda: f"{self.place(1)} = (unsigned){self.place(0)} + {self.integer(2)};",
                lambda: f"{r.choice(self.floats)} = {self.tame(self.floating(3))};", lambda: f"s.e = {self.tame(self.floating(2))};",
                lambda: f"gd[{self.index(8, 1)}] = {self.tame(self.floating(2))};", lambda: f"s.f = (float){self.tame(self.floating(2))};",
                lambda: f"u{r.randint(0, 1)}{self.pick('++', '--')};", lambda: f"u0 {self.pick('+', '-', '*')}= {self.integer(2)};",
                lambda: f"ga[{self.index(16, 1)}] {self.pick('+', '-', '*')}= (unsigned)({self.integer(2)});",
                lambda: f"u0 = {self.rotation()} + {self.rotation()} + ({self.integer(1)});",
                self.moved, self.moved,
                lambda: f"u1 = (unsigned)counter((int)({self.integer(1)}));", lambda: f"at({self.place(0)})->d = narrow({self.place(0)});",
                lambda: f"u1 {self.pick('+', '^')}= {self.rotation()} ^ {self.rotation()} ^ {self.rotation()};",
                lambda: f"la[{r.randint(0, 7)}] = (int)({self.rotation()} + (unsigned)({self.integer(2)}));",
            ])()
        if kind < 0.45:
            return pad + r.choice([
                lambda: f"s = gs[{self.index(4, 1)}];", lambda: f"gs[{self.index(4, 1)}] = s;", lambda: f"p = mkp((int)({self.integer(1)}), {self.place(0)});",
                lambda: f"q = mkq({self.integer(1)});", lambda: f"s = mks((int)({self.integer(1)}), {self.tame(self.floating(1))});",
                lambda: "ps = &s;", lambda: f"ps = &gs[{r.randint(0, 3)}];", lambda: "bump(&taken, &q.v[2]);", lambda: "*ps = s;",
                lambda: f"h = mix(h, sump(p, q, ps));", lambda: f"{{ struct P t = p; p.x = t.y; p.y = (int)({self.integer(1)}); }}",
                lambda: "pt = &taken;", lambda: "pt = &la[3];", lambda: "cp = gb + 4;", lambda: "cp = gb;",
                self.maybe, self.maybe,
                lambda: f"{r.choice(list(self.vars))} = {self.call(1)};", lambda: f"u1 = (unsigned){self.call(1)};",
                lambda: f"ga[u1++ & 15] = {self.const()};", lambda: f"if ((u0 = {self.integer(1)}) != 0) u1 += 3;",
            ])()
        if kind < 0.72:
            els = f" else {{\n{self.block(depth - 1)}{pad}}}" if r.random() < 0.5 else ""
            return f"{pad}if ({self.cond(2)}) {{\n{self.block(depth - 1)}{pad}}}{els}"
        if kind < 0.92 and len(self.loops) < 3:
            self.count += 1
            i = f"i{self.count}"
            n = r.randint(1, 7)
            self.loops.append(i)
            body = self.block(depth - 1)
            extra = r.choice(["", "", f"        if ({self.cond(1)}) continue;\n", f"        if ({self.cond(1)}) break;\n"])
            self.loops.pop()
            form = r.randint(0, 2)
            typ = r.choice(["int", "unsigned", "long long", "short", "unsigned char"])
            if form == 0:
                return f"{pad}{{ {typ} {i}; for ({i} = 0; {i} < {n}; {i}++) {{\n{extra}{body}{pad}}} }}"
            if form == 1:
                return f"{pad}{{ int {i} = {n}; while ({i}-- > 0) {{\n{extra}{body}{pad}}} }}"
            return f"{pad}{{ {typ} {i} = 0; do {{\n{body}{pad}}} while (++{i} < {n}); }}"
        first, size = r.randint(-5, 5), r.choice([6, 8, 16])
        if r.random() < 0.3:
            self.count += 1
            n = f"{self.count}"
            return (f"{pad}{{ int g{n} = 0; again{n}: if (g{n}++ > {r.randint(0, 4)}) goto done{n};\n{self.block(depth - 1)}"
                    f"{pad}if ({self.cond(1)}) goto again{n};\n{self.block(0)}{pad}goto again{n}; done{n}:; }}")
        cases = "".join(f"    case {c}:\n{self.block(0)}{r.choice(['        break;' + chr(10), ''])}" for c in r.sample(range(first, first + size), min(size, r.randint(2, 14))))
        return f"{pad}switch ((int)(({self.integer(1)}) & 15) - 5) {{\n{cases}    default:\n{self.block(0)}    }}"

    def block(self, depth):
        return "".join(self.statement(depth) + "\n" for _ in range(self.r.randint(1, 2)))

    def text(self):
        r = self.r
        decl = ["    int taken = a1, *pt = &taken; unsigned u0 = a2, u1 = 5; int la[8] = {1, 2, 3}; short lb[4] = {4, 5, 6, 7}; unsigned char *cp = gb;",
                "    struct S s = {1, 2, 3, 4, 5.0}, *ps = &gs[1]; struct P p = {1, 2}; struct Q q = {{3, 1, 4, 1, 5}}; u64 h = 17;"]
        self.vars = {"a1": 1, "a2": 1, "a3": 1, "u0": 1, "u1": 1}
        self.floats = ["a4"]
        for k in range(r.randint(1, 7)):
            t = r.choice(list(INTS))
            decl.append(f"    {t} v{k} = ({t}){r.choice(['a1', 'a2', 'a3', self.const()])};")
            self.vars[f"v{k}"] = 1
        for k in range(r.randint(0, 5)):
            decl.append(f"    {r.choice(['double', 'double', 'float'])} f{k} = {r.randint(1, 9)}.5f;")
            self.floats.append(f"f{k}")
        body = "".join(self.statement(3) + "\n" for _ in range(r.randint(2, 6)))
        end = "".join(f"    h = mix(h, (u64)(long long){v});\n" for v in self.vars) + "".join(f"    h = mixd(h, {f});\n" for f in self.floats)
        end += "    { int k; for (k = 0; k < 8; k++) h = mix(h, la[k]); for (k = 0; k < 4; k++) h = mix(h, lb[k]); }\n"
        end += "    h = mix(h, s.a); h = mix(h, s.b); h = mix(h, s.c); h = mix(h, s.d); h = mixd(h, s.e); h = mix(h, s.in.x); h = mix(h, s.in.y); h = mixd(h, s.f);\n"
        end += "    h = mix(h, taken); h = mix(h, p.x); h = mix(h, p.y); h = mix(h, q.v[0] ^ q.v[2] ^ q.v[4]);\n"
        return f"static long long {self.name}(int a1, unsigned a2, long long a3, double a4) {{\n    if (++calls > limit) return a1;\n" \
               + "\n".join(decl).replace("    int taken", "    int taken", 1) + "\n" + body + end + "    return (long long)h;\n}\n"


def program(seed):
    rnd = random.Random(seed)
    parts, names = [], []
    for k in range(FUNCS):
        parts.append(Func(rnd, f"t{k}", names[-6:]).text())
        names.append(f"t{k}")
    main = "int main(void) {\n    int k;\n" + "".join(
        f"    calls = 0; for (k = 0; k < 3; k++) printf(\"{n} %d %llx\\n\", k, {n}(k * 1234567 - 5, (unsigned)k * 77u + 9u, (long long)k << 33 ^ 12345, k * 0.75));\n" for n in names)
    main += "    { u64 h = 1; for (k = 0; k < 16; k++) h = mix(h, ga[k]); for (k = 0; k < 8; k++) { h = mix(h, gl[k]); h = mixd(h, gd[k]); }\n" \
            "      for (k = 0; k < 32; k++) h = mix(h, gb[k]); for (k = 0; k < 4; k++) { h = mix(h, gs[k].a); h = mix(h, gs[k].d); h = mixd(h, gs[k].e); }\n" \
            "      printf(\"end 0 %llx\\n\", h); }\n    return 0;\n}\n"
    return HEAD + "static int calls, limit = 400;\nstatic double tame(double d) { return d > 1e6 || d < -1e6 || d != d ? 1.25 : d; }\n" + "\n".join(parts) + main


def msvc_environment():
    vswhere = pathlib.Path(os.environ["ProgramFiles(x86)"], "Microsoft Visual Studio/Installer/vswhere.exe")
    vs = subprocess.run([vswhere, "-latest", "-products", "*", "-property", "installationPath"], capture_output=True, text=True).stdout.strip()
    out = subprocess.run(f'cmd /c ""{vs}\\VC\\Auxiliary\\Build\\vcvars64.bat" >nul 2>&1 && set"', capture_output=True, text=True).stdout
    return dict(line.split("=", 1) for line in out.splitlines() if "=" in line)


def run(exe):
    try:
        r = subprocess.run([exe], capture_output=True, text=True, timeout=20)
        return r.stdout.splitlines() + ([] if r.returncode == 0 else [f"exit code {r.returncode & 0xFFFFFFFF:#x}"])
    except subprocess.TimeoutExpired:
        return ["did not finish"]


def same_every_time(tmp, files, times=6):
    """Compiling again must give exactly the same files, and must not hang. With GPU2EXE_LONG=1, several warps work
    together on every function, as they otherwise do only on long ones. Without GPUCC_NO_PAR_SPLIT, the order of the
    strings in .rdata depends on which part of a program is parsed first; nothing else may differ."""
    bad = set()
    for long in ("1000", "1"):
        seen = {}
        for k in range(times):
            out = tmp / f"again{long}"
            out.mkdir(exist_ok=True)
            try:
                r = subprocess.run([GPU2EXE, "-c", "--outdir", out.name, *files], cwd=tmp, capture_output=True, text=True, timeout=30,
                                   env={**os.environ, "GPU2EXE_LONG": long, "GPUCC_NO_PAR_SPLIT": "1"})
            except subprocess.TimeoutExpired:
                sys.exit(f"gpu2exe hangs (GPU2EXE_LONG={long}, attempt {k + 1})")
            if r.returncode:
                sys.exit(f"gpu2exe failed (GPU2EXE_LONG={long}, attempt {k + 1}): " + (r.stdout + r.stderr)[-1500:])
            for o in out.iterdir():
                data = bytearray(o.read_bytes())
                data[4:8] = bytes(4)  # time of the compilation
                if seen.setdefault(o.name, data) != data:
                    bad.add(f"{o.name} (GPU2EXE_LONG={long})")
    if bad:
        print("not the same every time:", ", ".join(sorted(bad)[:5]))
    return len(bad)


def main():
    first = int(sys.argv[1]) if len(sys.argv) > 1 else 1
    number = int(sys.argv[2]) if len(sys.argv) > 2 else 12
    keep = pathlib.Path(sys.argv[3]) if len(sys.argv) > 3 else None
    env = msvc_environment()
    cl = next(pathlib.Path(p, "cl.exe") for p in env.get("Path", env.get("PATH", "")).split(";") if pathlib.Path(p, "cl.exe").exists())
    wrong = 0
    with tempfile.TemporaryDirectory(prefix="g2e_opt_") as tmp:
        tmp = keep or pathlib.Path(tmp)
        tmp.mkdir(exist_ok=True)
        seeds = range(first, first + number)
        for s in seeds:
            (tmp / f"p{s}.c").write_text(program(s))
        ref = subprocess.Popen([cl, "/nologo", "/Od", "/MP4", "/w", "/c", *(f"p{s}.c" for s in seeds)], cwd=tmp, env=env, stdout=subprocess.PIPE, text=True)
        (tmp / "o").mkdir(exist_ok=True)
        r = subprocess.run([GPU2EXE, "-c", "--outdir", "o", *(f"p{s}.c" for s in seeds)], cwd=tmp, capture_output=True, text=True)
        errors = [line for line in ref.communicate()[0].splitlines() if "error" in line]
        if errors:
            sys.exit("the test program is wrong: " + "\n".join(errors[:3]))
        if r.returncode:
            sys.exit("gpu2exe failed: " + (r.stdout + r.stderr)[-1500:])
        unstable = same_every_time(tmp, [f"p{s}.c" for s in seeds])
        link = [cl.with_name("link.exe"), "/nologo", "/subsystem:console", "msvcrt.lib", "ucrt.lib", "vcruntime.lib", "legacy_stdio_definitions.lib", "kernel32.lib"]
        jobs = []
        for s in seeds:
            obj = next(f"o/{n}" for n in (f"p{s}.obj", f"p{s}.o") if (tmp / "o" / n).exists())
            for o, exe in ((f"p{s}.obj", f"ref{s}.exe"), (obj, f"gpu{s}.exe")):
                jobs.append(subprocess.Popen([*link, o, toolchain_paths.rt_lib_path(ROOT / "build"), f"/out:{exe}"], cwd=tmp, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True))
        for j in jobs:
            out = j.communicate()[0]
            if j.returncode:
                sys.exit("link failed: " + out[-800:])
        for s in seeds:
            want, got = run(tmp / f"ref{s}.exe"), run(tmp / f"gpu{s}.exe")
            if want != got:
                wrong += 1
                line = next((k for k, (a, b) in enumerate(zip(want, got)) if a != b), min(len(want), len(got)))
                print(f"program {s}: different from result {line}: {want[line:line + 1]} but gpu2exe {got[line:line + 1]}")
    print(f"{number} programs with {FUNCS} functions each: {wrong} different, {unstable} files not the same every time")
    sys.exit(1 if wrong or unstable else 0)


if __name__ == "__main__":
    main()
