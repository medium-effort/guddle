"""Tests C++ goto and label statements against cl.exe.

    python cxx/test_goto.py
    python cxx/test_goto.py nested loops

Valid programs are compiled through the C output path and the direct IR
bundle path, then run and compared with cl.exe. Invalid programs must be
rejected by both cl.exe and the front end with a clear label diagnostic.
One extra front-only case checks the standard restriction on jumping into
the scope of a local variable; MSVC accepts that case with a warning, while
this front end rejects it deliberately.
"""
import argparse
import hashlib
import os
import re
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
BUILD = ROOT / "build"
WORK = BUILD / "goto"
sys.path.insert(0, str(ROOT / "scripts"))
import toolchain_paths


def msvc_env():
    vswhere = Path(os.environ["ProgramFiles(x86)"]) / "Microsoft Visual Studio/Installer/vswhere.exe"
    vs = subprocess.run([str(vswhere), "-latest", "-products", "*", "-property", "installationPath"],
                        capture_output=True, text=True, timeout=30).stdout.strip()
    out = subprocess.run(f'"{vs}\\VC\\Auxiliary\\Build\\vcvars64.bat" >nul 2>&1 && set',
                         shell=True, capture_output=True, text=True, timeout=30).stdout
    env = dict(l.split("=", 1) for l in out.splitlines() if "=" in l)
    for k, v in os.environ.items():
        if k.lower() not in {x.lower() for x in env}:
            env[k] = v
    return env


def run(cmd, env=None, timeout=60):
    try:
        p = subprocess.run([str(c) for c in cmd], cwd=WORK, env=env, capture_output=True, timeout=timeout)
        text = (p.stdout + p.stderr).replace(b"\r\n", b"\n").decode("utf-8", "replace")
        return p.returncode, text
    except subprocess.TimeoutExpired:
        return -1, f"no result after {timeout} s"


def reference(src, env):
    key = WORK / f"{src.stem}.{hashlib.sha1(src.read_bytes()).hexdigest()[:12]}.ref"
    if not key.exists():
        exe = WORK / f"{src.stem}.ref.exe"
        exe.unlink(missing_ok=True)
        code, log = run(["cl", "/nologo", "/std:c++17", "/EHsc", "/w", "/Od", src,
                         f"/Fo{src.stem}.ref.obj", f"/Fe{exe.name}"], env)
        if exe.exists():
            rc, out = run([exe], env, 30)
            key.write_text("ok\n%d\n%s" % (rc, out), encoding="utf-8")
        else:
            key.write_text("rejected\n" + log, encoding="utf-8")
    head, _, rest = key.read_text(encoding="utf-8").partition("\n")
    return rest if head == "ok" else None


def preprocess(src, env):
    pre = WORK / f"{src.stem}.i"
    p = subprocess.run(["cl", "/nologo", "/std:c++17", "/D_HAS_EXCEPTIONS=0", "/EP", str(src)],
                       cwd=WORK, env=env, capture_output=True, timeout=60)
    if p.returncode != 0 or not p.stdout:
        return None, "cl /EP failed: " + p.stderr.decode("utf-8", "replace")[:240]
    pre.write_bytes(p.stdout)
    return pre, ""


def ours_c(src, pre, front, gpu2exe, env):
    c, exe = WORK / f"{src.stem}.c", WORK / f"{src.stem}.exe"
    for p in (c, exe):
        p.unlink(missing_ok=True)
    code, log = run([front, "--cpu", pre, c], env)
    if code != 0 or not c.exists():
        return None, "front C failed (%d): %s" % (code, log.strip()[:300])
    ctext = c.read_text(encoding="utf-8", errors="replace")
    if "goto L" not in ctext or not re.search(r"\bL\d+:;", ctext):
        return None, "printed C has no goto/label pair"
    code, log = run([gpu2exe, c, "-o", exe, "-llibcpmt"], env)
    if code != 0 or not exe.exists():
        return None, "gpu2exe C failed (%d): %s" % (code, log.strip()[:300])
    rc, out = run([exe], env, 30)
    return "%d\n%s" % (rc, out), ""


def ours_ir(src, pre, front, gpu2exe, env):
    bundle, obj, exe = WORK / f"{src.stem}.gxir", WORK / f"{src.stem}.ir.obj", WORK / f"{src.stem}.ir.exe"
    for p in (bundle, obj, exe):
        p.unlink(missing_ok=True)
    code, log = run([front, "--cpu", "--ir-bundle", bundle, pre], env)
    if code != 0 or not bundle.exists():
        return None, "front IR failed (%d): %s" % (code, log.strip()[:300])
    code, log = run([gpu2exe, "-c", "--from-ir", bundle, "-o", obj], env)
    if code != 0 or not obj.exists() or obj.stat().st_size < 20:
        return None, "gpu2exe IR object failed (%d): %s" % (code, log.strip()[:300])
    code, log = run([gpu2exe, "--from-ir", bundle, "-o", exe, "-llibcpmt"], env)
    if code != 0 or not exe.exists():
        return None, "gpu2exe IR link failed (%d): %s" % (code, log.strip()[:300])
    rc, out = run([exe], env, 30)
    return "%d\n%s" % (rc, out), ""


LOG_HEADER = r'''
extern "C" int printf(const char*, ...);
struct Log {
    const char* n;
    Log(const char* a) : n(a) { printf("+%s ", n); }
    ~Log() { printf("-%s ", n); }
};
'''

VALID = [
    ("forward_backward", r'''
extern "C" int printf(const char*, ...);
int f(int n) {
    int s = 0;
    goto second;
first:
    s += 100;
    return s;
second:
    s += n;
    if (n > 0) goto first;
    return s;
}
int loop(int n) {
    int s = 0;
top:
    if (n <= 0) goto end;
    s += n;
    n--;
    goto top;
end:
    return s;
}
int main() {
    printf("%d %d %d %d\n", f(0), f(1), f(3), loop(5));
    return 0;
}
'''),
    ("nested_blocks", LOG_HEADER + r'''
int nest(int k) {
    Log a("a");
    {
        Log b("b");
        {
            Log c("c");
            if (k == 0) goto out;
            printf("deep ");
        }
        printf("mid ");
    }
    printf("outer ");
out:
    printf("out ");
    return k;
}
int tail() {
    Log a("a");
    {
        Log b("b");
        goto after;
    }
after:
    printf("after ");
    return 0;
}
int sibling() {
    { Log a("a"); goto done; }
    { Log b("b"); }
done:
    printf("done ");
    return 0;
}
int main() {
    printf("| "); nest(0); printf("| "); nest(1);
    printf("| "); tail(); printf("| "); sibling(); printf("\n");
    return 0;
}
'''),
    ("loops", LOG_HEADER + r'''
int find(int target) {
    Log fn("fn");
    for (Log q("q"); target < 10; target++) {
        for (int i = 0; i < 3; i++) {
            Log li("li");
            for (int j = 0; j < 3; j++) {
                Log lj("lj");
                if (i == 1 && j == target) goto found;
                printf("(%d,%d) ", i, j);
            }
        }
    }
    printf("miss ");
    return -1;
found:
    printf("found ");
    return 0;
}
int main() {
    find(1);
    printf("| ");
    find(7);
    printf("\n");
    return 0;
}
'''),
    ("destructor_jumps", LOG_HEADER + r'''
int reinit() {
    int n = 0;
again:
    Log x(n == 0 ? "x0" : "x1");
    n++;
    if (n < 2) goto again;
    return n;
}
int keep() {
    Log y("y");
    int n = 0;
loop:
    n++;
    if (n < 3) goto loop;
    return n;
}
int leave_and_return(int k) {
    Log a("a");
    {
        Log b("b");
        if (k) goto out;
    }
    printf("fall ");
out:
    printf("out ");
    return k;
}
int main() {
    printf("%d ", reinit());
    printf("| %d ", keep());
    printf("| "); leave_and_return(1);
    printf("| "); leave_and_return(0);
    printf("\n");
    return 0;
}
'''),
    ("templates_lambdas_end", LOG_HEADER + r'''
template <class T> T tw(T x) {
    T y = x;
    goto done;
    y = x + 1;
done:
    return y;
}
int lam(int k) {
    auto f = [&](int v) {
        Log a("a");
        if (v) goto out;
        printf("no ");
    out:
        return v + k;
    };
    return f(1);
}
void last(int k) {
    if (k) goto done;
    printf("x ");
done: ;
}
int main() {
    printf("%d %d ", tw(3), tw(4));
    printf("| %d ", lam(1));
    last(1);
    last(0);
    printf("ok\n");
    return 0;
}
'''),
]

INVALID = [
    ("x_unknown_label", 'int f() { goto missing; return 0; }\n', "unknown label"),
    ("x_duplicate_label", 'int f() { L: ; L: ; return 0; }\n', "duplicate label"),
    ("x_goto_across_functions", 'int f() { goto L; return 0; }\nint g() { L: return 1; }\n', "unknown label"),
    ("x_label_at_end", 'int f() { L: }\n', "statement"),
]

FRONT_ONLY_INVALID = [
    ("x_jump_into_scope", 'struct A { ~A(); };\nint f() { goto L; A a; L: return 0; }\n', "scope"),
]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("names", nargs="*")
    ap.add_argument("--no-ir", action="store_true", help="skip the direct IR bundle path")
    a = ap.parse_args()
    front = BUILD / "front.cpu.exe"
    if not front.exists():
        front = BUILD / "front.exe"
    gpu2exe = toolchain_paths.exe_path(BUILD)
    for f in (front, gpu2exe):
        if not f.exists():
            print("missing %s; run cxx\\build.ps1 -HostOnly first" % f, file=sys.stderr)
            return 2
    WORK.mkdir(parents=True, exist_ok=True)
    if os.name == "nt":
        import ctypes
        ctypes.windll.kernel32.SetErrorMode(0x0001 | 0x0002)
    env = msvc_env()
    os.environ["PATH"] = env.get("Path", env.get("PATH", ""))

    def wanted(name):
        return not a.names or any(n in name for n in a.names)

    bad = total = 0
    print("testing goto and labels (%s)" % front.name)
    for name, text in VALID:
        if not wanted(name):
            continue
        total += 1
        src = WORK / f"{name}.cpp"
        src.write_text(text, encoding="utf-8")
        want = reference(src, env)
        if want is None:
            print("FAIL  %s: cl.exe rejected fixture" % name)
            bad += 1
            continue
        pre, err = preprocess(src, env)
        if pre is None:
            print("FAIL  %s: %s" % (name, err))
            bad += 1
            continue
        got_c, err_c = ours_c(src, pre, front, gpu2exe, env)
        ok = got_c == want
        if not ok:
            print("FAIL  %-22s C path: %s" % (name, err_c or "runtime differs"))
            if got_c is not None:
                print("  cl:   %r" % want[:200])
                print("  ours: %r" % got_c[:200])
            bad += 1
        if not a.no_ir:
            got_ir, err_ir = ours_ir(src, pre, front, gpu2exe, env)
            ok_ir = got_ir == want
            if not ok_ir:
                print("FAIL  %-22s IR path: %s" % (name, err_ir or "runtime differs"))
                if got_ir is not None:
                    print("  cl:   %r" % want[:200])
                    print("  ours: %r" % got_ir[:200])
                bad += 1
            ok = ok and ok_ir
        if ok:
            print("ok    %s" % name)

    for name, text, expect in INVALID:
        if not wanted(name):
            continue
        total += 1
        src = WORK / f"{name}.cpp"
        src.write_text(text, encoding="utf-8")
        want = reference(src, env)
        pre, err = preprocess(src, env)
        if pre is None:
            print("FAIL  %s: %s" % (name, err))
            bad += 1
            continue
        code, log = run([front, "--cpu", pre, WORK / f"{name}.c"], env)
        ok = want is None and code != 0 and expect in log
        if not ok:
            detail = "cl accepted" if want is not None else ("missing diagnostic %r" % expect if code != 0 else "front accepted")
            print("FAIL  %-22s invalid: %s" % (name, detail))
            bad += 1
        else:
            print("ok    %s" % name)

    for name, text, expect in FRONT_ONLY_INVALID:
        if not wanted(name):
            continue
        total += 1
        src = WORK / f"{name}.cpp"
        src.write_text(text, encoding="utf-8")
        pre, err = preprocess(src, env)
        if pre is None:
            print("FAIL  %s: %s" % (name, err))
            bad += 1
            continue
        code, log = run([front, "--cpu", pre, WORK / f"{name}.c"], env)
        ok = code != 0 and expect in log
        if ok:
            print("ok    %s (front rejects jump into local scope)" % name)
        else:
            print("FAIL  %-22s invalid: missing diagnostic %r" % (name, expect))
            bad += 1

    print("%d of %d passed" % (total - bad, total))
    return bad != 0


if __name__ == "__main__":
    sys.exit(main())
