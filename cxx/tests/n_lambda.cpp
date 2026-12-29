// Lambdas: captures by value and by reference, mutable, auto parameters, `this`, function pointers, returned and stored lambdas.
#include <stdio.h>
#include <stdlib.h>
struct Loud { int v; Loud(int a) : v(a) {} Loud(const Loud& o) : v(o.v) { printf("copy%d ", v); } ~Loud() { printf("~%d ", v); } };
template <class F> int twice(F f) { return f(1) + f(2); } template <class T, class F> void each(T* a, int n, F&& f) { for (int i = 0; i < n; i++) f(a[i]); }
template <class T, class L> void sort(T* a, int n, L less) { for (int i = 1; i < n; i++) for (int k = i; k > 0 && less(a[k], a[k - 1]); k--) { T t = a[k]; a[k] = a[k - 1]; a[k - 1] = t; } }
auto adder(int n) { return [n](int x) { return x + n; }; } template <class T> auto scaler(T k) { return [k](auto x) { return x * k; }; }
int apply(int (*f)(int), int x) { return f(x); } auto global = [](int a, int b) { return a * 10 + b; };
struct Counter { int n = 0; int step; Counter(int s) : step(s) {} void run(int times) { auto one = [this] { n += step; }; for (int i = 0; i < times; i++) one(); } int sum(const int* a, int k) { int t = 0; each(a, k, [&](int v) { t += v * step; }); return t; } };
template <class... A> int total(A... a) { auto add = [&] { return (a + ... + 0); }; return add(); }
struct Vec { double x, y; };
int main() {
    int a = 5, b = 7; auto f = [a, &b](int c) { b += c; return a + b; }; int r = f(1); printf("%d %d\n", r, b); a = 100; r = f(1); printf("%d %d\n", r, b);
    auto count = [n = 0]() mutable { return ++n; }; count(); count(); int c3 = count(); auto other = count; int c4 = other(), c5 = count(); printf("%d %d %d\n", c3, c4, c5);
    printf("%d %d %d\n", twice([](int x) { return x * x; }), twice(adder(10)), [=] { return a - b; }()); printf("%d %.1f\n", scaler(3)(4), scaler(0.5)(3)); printf("%d %d\n", global(4, 2), apply([](int x) { return x + 1; }, 41));
    int d[6] = {5, 2, 9, 1, 7, 3}; sort(d, 6, [](int x, int y) { return x > y; }); each(d, 6, [](int v) { printf("%d ", v); }); printf("\n"); qsort(d, 6, sizeof(int), [](const void* x, const void* y) { return *(const int*)x - *(const int*)y; }); int k = 0; each(d, 6, [&k](int& v) { v += k++; }); each(d, 6, [](const auto& v) { printf("%d ", v); }); printf("\n");
    Counter q(3); q.run(4); printf("%d %d\n", q.n, q.sum(d, 6)); { Loud l(1); auto keep = [l] { return l.v; }; int v = keep(); printf("| %d | ", v); } printf("\n");
    const int size = 4; auto fixed = [size] { const int k = 3; int m[k] = {}; return (int)(sizeof m / sizeof m[0]) + size + m[1]; }; printf("%d %d\n", fixed(), total(1, 2, 3, 4)); auto fact = [](auto self, int n) -> int { return n < 2 ? 1 : n * self(self, n - 1); }; printf("%d\n", fact(fact, 6));
    auto outer = [&](int x) { auto inner = [&, x](int y) { b += y; return x * y; }; return inner(2) + inner(3); }; r = outer(10); printf("%d %d\n", r, b); auto text = [](int v) -> const char* { if (v > 0) return "plus"; return "minus"; }; printf("%s %s\n", text(1), text(-1));
    Vec v{1.5, 2.5}; auto len = [&v] { return v.x + v.y; }; v.x = 10; printf("%.1f\n", len()); auto swap2 = [](auto& p, auto& s) { auto t = p; p = s; s = t; }; swap2(a, b); swap2(v.x, v.y); printf("%d %d %.1f\n", a, b, v.x); int (*fp)(int, int) = global; printf("%d\n", fp(1, 2)); return 0;
}
