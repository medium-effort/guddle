"""Random initial values of structs, unions and arrays, with and without inner braces, compared with Microsoft's compiler.

Usage: python tests/win64/test_initializers.py [first seed] [number of programs]
"""
import concurrent.futures
import pathlib
import random
import re
import subprocess
import sys
import tempfile

from test_optimizer import GPU2EXE, ROOT, msvc_environment, run

KEEP = ROOT / "results" / "random"

SCALARS = ["int", "unsigned", "char", "unsigned char", "short", "long long", "float", "double"]


class Program:
    def __init__(self, seed):
        self.r, self.types, self.structs, self.text = random.Random(seed), [], [], []
        for k in range(self.r.randint(5, 8)):
            self.new_struct(k)

    # A type is ("s", name), ("a", type, length), ("bits", type, width), ("p",) or ("struct"/"union", name, [(member, type), ...])
    def new_struct(self, k):
        r, kind = self.r, "union" if self.r.random() < 0.15 else "struct"
        members = [(f"m{i}", self.a_type(kind == "struct")) for i in range(r.randint(1, 4))]
        t = (kind, f"T{k}", members)
        self.structs.append(t)
        self.text.append(f"{kind} T{k} {{ " + " ".join(self.declare(m, n) + ";" for n, m in members) + " };")

    def a_type(self, bits=False):
        r, x = self.r, self.r.random()
        if x < 0.35 and self.structs:
            return r.choice(self.structs)
        if x < 0.60:
            inner = r.choice([("s", r.choice(SCALARS)), ("s", "char"), r.choice(self.structs) if self.structs else ("s", "int"), ("a", ("s", "int"), 2)])
            return ("a", inner, r.randint(1, 4) + (inner == ("s", "char")) * 2)
        if x < 0.68 and bits:
            return ("bits", r.choice(["int", "unsigned"]), r.randint(2, 20))
        return ("p",) if x < 0.74 else ("s", r.choice(SCALARS))

    def declare(self, t, name):
        if t[0] == "a":
            return self.declare(t[1], f"{name}[{t[2]}]")
        if t[0] == "bits":
            return f"{t[1]} {name} : {t[2]}"
        return f"const char *{name}" if t[0] == "p" else f"{t[1]} {name}" if t[0] == "s" else f"{t[0]} {t[1]} {name}"

    def scalar(self, t, local):
        r = self.r
        if t[0] == "p":
            return r.choice(['"abc"', '"x" "yz"', "text", "text + 1", "0", "&text[2]"])
        if t[0] == "bits":
            return str(r.randint(0, 2 ** (t[2] - 1) - 1))
        n = r.randint(1, 120)
        return r.choice([str(n), str(n), str(n), f"{n % 9} + 1", f"(int){n}", f"sizeof(int) * {n % 9}", f"'{chr(97 + n % 26)}'",
                         f"({n})", "SEVEN"] + ([f"-{n}"] if "unsigned" not in t[1] else []) + ([f"{n}.5"] if t[1] in ("float", "double") else []) +
                        (["one", f"one + {n % 9}", f"twice({n % 9})", f"one > 0 ? {n} : 3"] if local else []))

    def members(self, t):
        if t[0] == "a":
            return [(f"[{i}]", t[1]) for i in range(t[2])]
        return [("." + n, m) for n, m in t[2]]

    def has_pointer(self, t):  # an address is different in every program, so it may not be read as a number
        return t[0] == "p" or t[0] in ("a", "struct", "union") and any(self.has_pointer(m) for _, m in self.members(t))

    def value(self, t, local, last, depth=0, first=False):
        """The values for t, as a list. `last`: nothing follows, so the end may be missing. `first`: this is the first value of
        something without braces, so it may not start with a brace: that would belong to the whole."""
        r = self.r
        if t[0] in ("s", "bits", "p"):
            return [self.scalar(t, local)]
        if t[0] == "a" and t[1] == ("s", "char") and r.random() < 0.6:
            text = '"' + "abcdefg"[:r.randint(0, t[2] - 1)] + '"'
            return [text if first else r.choice([text, text, "{" + text + "}"])]
        if t[0] in ("struct", "union") and r.random() < 0.12 and depth:
            return [r.choice([f"v{t[1]}", f"make{t[1]}()", f"({t[0]} {t[1]})" + self.braces(t, local, depth)])] if local else self.inner(t, local, last, depth)
        return [self.braces(t, local, depth)] if r.random() < 0.4 and not first else self.inner(t, local, last, depth)

    def inner(self, t, local, last, depth):
        parts, out = self.members(t)[:1 if t[0] == "union" else None], []
        stop = self.r.randint(1, len(parts)) if last and self.r.random() < 0.3 else len(parts)
        for i, (_, m) in enumerate(parts[:stop]):
            out += self.value(m, local, last and i == stop - 1, depth + 1, i == 0)
        return out

    def braces(self, t, local, depth=0):
        r, parts, out, i = self.r, self.members(t), [], 0
        if r.random() < 0.08:
            return "{0}"
        jump = r.random() < 0.25
        used = set()
        while True:
            name = ""
            if (jump and r.random() < 0.4) or (t[0] == "union" and r.random() < 0.3 and not out):
                free = [k for k in range(len(parts)) if k not in used and (t[0] != "union" or not self.has_pointer(parts[k][1]))]
                if free:
                    i = r.choice(free)
                    name = parts[i][0] + " = "
                elif out:
                    break
            if i >= len(parts) or i in used or (t[0] == "union" and out):
                break
            used.add(i)
            end = r.random() < 0.15 or i == len(parts) - 1 or (i + 1) in used or t[0] == "union"
            v = self.value(parts[i][1], local, end and not jump, depth + 1)
            out.append(name + ", ".join(v))
            i += 1
            if end and not jump:
                break
        return "{" + ", ".join(out) + r.choice(["", "", ","]) + "}"

    def show(self, t, place):
        if t[0] == "a":
            return "".join(self.show(t[1], f"{place}[{i}]") for i in range(t[2]))
        if t[0] == "union":  # the other members may contain bytes that were never set
            return self.show(t[2][0][1], f"{place}.{t[2][0][0]}")
        if t[0] == "struct":
            return "".join(self.show(m, f"{place}.{n}") for n, m in t[2])
        if t[0] == "p":
            return f"str({place});"
        return f"num((double){place});"

    def source(self, variables=24):
        r, out, calls = self.r, [], []
        for k in range(variables):
            t = r.choice([r.choice(self.structs), ("a", r.choice(self.structs), r.randint(1, 5)), ("a", ("a", ("s", r.choice(SCALARS)), r.randint(1, 4)), r.randint(1, 4)),
                          ("a", ("a", ("s", "char"), 5), 3)])
            where = r.choice(["global", "static", "local", "local"])
            text, size = self.braces(t, where == "local"), ""
            name = f"{'g' if where == 'global' else 'x'}{k}"
            decl = self.declare(t, name)
            if t[0] == "a" and r.random() < 0.4:  # the length follows from the values
                full = ("a", t[1], t[2])
                text = "{" + ", ".join(sum((self.value(t[1], where == "local", i == t[2] - 1) for i in range(t[2])), [])) + "}"
                decl = self.declare(full, name).replace(f"{name}[{t[2]}]", f"{name}[]")
                size = f"num(sizeof {name} / sizeof {name}[0]);"
            body = f'printf("\\n{name}:"); {size}{self.show(t, name)}'
            if where == "global":
                out.append(f"{decl} = {text};\nstatic void f{k}(int one) {{ {body} }}")
            else:
                out.append(f"static void f{k}(int one) {{\n    {'static ' if where == 'static' else ''}{decl} = {text};\n    {body}\n}}")
            calls.append(f"f{k}(1);")
        helpers = "".join(f"{s[0]} {s[1]} v{s[1]} = {self.braces(s, False)};\nstatic {s[0]} {s[1]} make{s[1]}(void) {{ return v{s[1]}; }}\n" for s in self.structs)
        return ("int printf(const char *, ...);\nenum { SEVEN = 7 };\nchar text[] = \"hello\";\nstatic void num(double d) { printf(\" %.2f\", d); }\n"
                "static void str(const char *s) { printf(\" %s\", s ? s : \"null\"); }\nstatic int twice(int x) { return 2 * x; }\n" +
                "\n".join(self.text) + "\n" + helpers + "\n".join(out) + "\nint main(void) { " + " ".join(calls) + " return 0; }\n")


def build(folder, env, cl, names):
    """Compiles all programs with both compilers. Returns what went wrong in gpu2exe, and the programs on which Microsoft's compiler crashes."""
    ref = subprocess.Popen([cl, "/nologo", "/Od", "/MP4", "/w", "/std:c11", "/c", *(f"{n}.c" for n in names)], cwd=folder, env=env, stdout=subprocess.PIPE, text=True)
    (folder / "o").mkdir()
    failed = {}

    def compile_with_gpu(some, seconds):
        try:
            r = subprocess.run([GPU2EXE, "-c", "--outdir", "o", *(f"{n}.c" for n in some)], cwd=folder, capture_output=True, text=True, timeout=seconds)
            return "" if r.returncode == 0 else "does not compile: " + (r.stdout + r.stderr).strip()[-300:]
        except subprocess.TimeoutExpired:
            return "gpu2exe hangs"

    all_wrong = compile_with_gpu(names, 60)
    errors = [line for line in ref.communicate()[0].splitlines() if "error" in line]
    crashed = {n for n in names for line in errors if "C1001" in line and re.search(rf"\b{n}\.c", line)}  # Microsoft's compiler has mistakes too
    errors = [line for line in errors if "C1001" not in line]
    if errors:
        sys.exit("the test program is wrong: " + "\n".join(errors[:4]))
    names = [n for n in names if n not in crashed]
    if all_wrong:  # find out which ones it is
        for n in names:
            error = compile_with_gpu([n], 10)
            if error:
                failed[n] = error
            if len(failed) == 5:
                sys.exit("\n".join(f"{n}: {e}" for n, e in failed.items()))
    link = [cl.with_name("link.exe"), "/nologo", "/subsystem:console", "msvcrt.lib", "ucrt.lib", "vcruntime.lib", "legacy_stdio_definitions.lib", "kernel32.lib"]
    todo = [(f"{n}.obj", f"cl_{n}.exe") for n in names]
    for n in names:
        if n not in failed:
            todo.append((next(f"o/{x}" for x in (f"{n}.obj", f"{n}.o") if (folder / "o" / x).exists()), f"gpu_{n}.exe"))

    def link_one(job):
        r = subprocess.run([*link, job[0], ROOT / "build/gpu2exe_rt.lib", f"/out:{job[1]}"], cwd=folder, env=env, capture_output=True, text=True)
        return r.stdout[-400:] if r.returncode else ""

    with concurrent.futures.ThreadPoolExecutor(4) as pool:
        for job, error in zip(todo, pool.map(link_one, todo)):
            if error:
                sys.exit(f"link failed for {job[1]}: {error}")
    return failed, crashed


def main():
    first, count = int(sys.argv[1]) if len(sys.argv) > 1 else 1, int(sys.argv[2]) if len(sys.argv) > 2 else 40
    env, wrong = msvc_environment(), 0
    cl = next(pathlib.Path(p, "cl.exe") for p in env.get("Path", env.get("PATH", "")).split(";") if pathlib.Path(p, "cl.exe").exists())
    with tempfile.TemporaryDirectory(prefix="g2e_init_") as folder:
        folder = pathlib.Path(folder)
        texts = {f"i{seed}": Program(seed).source() for seed in range(first, first + count)}
        for name, text in texts.items():
            (folder / f"{name}.c").write_text(text)
        failed, crashed = build(folder, env, cl, list(texts))
        for name, text in texts.items():
            if name in crashed:
                continue
            a = run(folder / f"cl_{name}.exe")
            b = [failed[name]] if name in failed else run(folder / f"gpu_{name}.exe")
            if a != b:
                wrong += 1
                KEEP.mkdir(parents=True, exist_ok=True)
                (KEEP / f"{name}.c").write_text(text)
                bad = [(x, y) for x, y in zip(a, b) if x != y] or [("", "ends early")]
                if wrong <= 5:
                    print(f"program {name}, {len(bad)} different:\n  Microsoft {bad[0][0][:230]}\n  gpu2exe   {bad[0][1][:300]}")
    print(f"{count - len(crashed)} programs with 24 variables each: {wrong} different" + (f" ({len(crashed)} skipped: Microsoft's compiler crashes)" if crashed else ""))
    return 1 if wrong else 0


if __name__ == "__main__":
    sys.exit(main())
