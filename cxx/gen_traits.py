"""Writes a test for Microsoft's <type_traits>: every trait on every type below. Microsoft's compiler gives the right
answers, which become static_asserts:  python gen_traits.py out.cpp"""
import subprocess, sys
from pathlib import Path
from test import msvc_env

SETUP = """struct C { int m; int f(int) const; }; struct D : C { char d; }; union U { int a; float b; }; enum E { e1, e2 }; enum class S : short { s1 };
struct Empty {}; struct EmptyD : Empty {}; struct Poly { virtual void f(); int x; }; struct Abs { virtual int f() = 0; }; struct Fin final { int x; }; struct Dt { ~Dt(); }; struct Tmpl2;
template <class T> struct Holder { T t; }; template <class... A> struct Many {};
"""
TYPES = """int|const int|volatile long|unsigned char|signed char|char|bool|wchar_t|char16_t|short|unsigned long long|float|const double|long double|void|const void|std::nullptr_t|int*|const int*|int* const|void*|int**|int&|const int&|int&&|int[3]|const int[3]|int[]|int[2][3]|int(int)|int(*)(int)|int(&)(int)|void() const|void(int, ...)|int C::*|int (C::*)(int) const|C|const C|D|U|E|S|Empty|EmptyD|Poly|Abs|Fin|Dt|Holder<int>|const Holder<Holder<char>>|Many<int, char>|std::integral_constant<int, 3>|std::true_type""".split("|")
UNARY = """is_void is_null_pointer is_integral is_floating_point is_array is_pointer is_lvalue_reference is_rvalue_reference is_function is_member_object_pointer is_member_function_pointer is_enum is_union is_class is_arithmetic is_fundamental
is_object is_scalar is_compound is_reference is_member_pointer is_const is_volatile is_signed is_unsigned is_empty is_polymorphic is_final is_trivially_copyable is_trivially_destructible is_destructible is_default_constructible rank extent""".split()
SAME = "remove_cv remove_const remove_reference remove_cvref_ remove_pointer add_pointer add_const add_lvalue_reference add_rvalue_reference decay remove_extent remove_all_extents".split()
PAIRS = "int|const int|int&|const int&|int&&|double|bool|void|char*|const char*|void*|const void*|std::nullptr_t|E|S|int[3]|int*|int(*)(int)|int(int)|C&|const C&|D&|D*|C*|const C*".split("|")


def main():
    q = [f"std::{t}_v<{a}>" for t in UNARY for a in TYPES if not (a in ("Holder<int>",) and t == "x")]
    q += [f"std::is_same_v<{f'std::{t}_t<{a}>' if t != 'remove_cvref_' else f'std::remove_cv_t<std::remove_reference_t<{a}>>'}, {b}>" for t in SAME for a in TYPES[::2] + TYPES[17:34] for b in ("int", "const int", "int*", "int&", "int&&", "C", "int[3]", "const int[3]", "int(*)(int)", "void", "const void*")]
    q += [f"std::{t}_v<{a}, {b}>" for t in ("is_convertible", "is_base_of", "is_same", "is_assignable", "is_constructible") for a in PAIRS for b in PAIRS if not (t in ("is_assignable", "is_constructible") and ("C" in a + b or "D" in a + b))]
    q += ["std::conjunction_v<std::true_type, std::is_same<int, int>>", "std::conjunction_v<std::true_type, std::false_type>", "std::disjunction_v<std::false_type, std::is_pointer<int*>>", "std::negation_v<std::is_void<int>>",
          "std::is_same_v<std::conditional_t<(sizeof(int) > 2), char, long>, char>", "std::is_same_v<std::underlying_type_t<S>, short>", "std::is_same_v<std::make_unsigned_t<const long>, const unsigned long>", "std::is_same_v<std::make_signed_t<unsigned char>, signed char>",
          "std::is_same_v<std::common_type_t<int, double, char>, double>", "std::is_same_v<std::void_t<int, char>, void>", "std::alignment_of_v<double> + std::extent_v<int[2][5], 1>", "std::is_same_v<std::enable_if_t<true, int*>, int*>", "std::is_same_v<std::common_type_t<int*, const int*>, const int*>"]
    out = Path(sys.argv[1]).resolve(); env = msvc_env(); probe = out.with_suffix(".probe.cpp")
    probe.write_text("#include <type_traits>\n#include <cstdio>\n" + SETUP + "static const int r[] = {\n" + "".join(f"(int)({x}),\n" for x in q) + "};\nint main() { for (int x : r) printf(\"%d\\n\", x); }\n")
    exe = out.with_suffix(".probe.exe")
    p = subprocess.run(["cl", "/nologo", "/std:c++17", "/w", "/Od", str(probe), f"/Fo{out.with_suffix('.probe.obj')}", f"/Fe{exe}"], env=env, capture_output=True, text=True, cwd=out.parent, shell=True)
    if p.returncode:
        sys.exit("\n".join(l for l in p.stdout.splitlines() if "error" in l)[:1500])
    v = subprocess.run([str(exe)], capture_output=True, text=True).stdout.split()
    out.write_text("#include <type_traits>\n" + SETUP + "".join(f"static_assert({x} == {y});\n" for x, y in zip(q, v)))
    print(len(q), "static_asserts,", sum(y != "0" for y in v), "of them not zero")


if __name__ == "__main__":
    main()
