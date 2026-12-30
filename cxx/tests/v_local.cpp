// Classes and enums inside functions, also in templates and next to lambdas; conversions through a class's own operator.
extern "C" int printf(const char*, ...);
template <class T, class F> T best(const T* a, int n, F better) { T r = a[0]; for (int i = 1; i < n; i++) if (better(a[i], r)) r = a[i]; return r; }
template <class T> T sum3(T a, T b, T c) { using Num = T; const int n = 3; struct Row { Num v[n]; Num sum() const { Num s{}; for (int i = 0; i < n; i++) s = s + v[i]; return s; } }; Row r{{a, b, c}}; return r.sum(); }
struct View { const char* p; View(const View&) = default; View(const char* q) : p(q) {} };
struct Text { const char* s; operator View() const { return View(s); } };
struct Holder { Text t; View get() const { return t; } int count() { struct In { int k; In(int x) : k(x) { printf("[%d", x); } ~In() { printf("]"); } }; In a(1), b(2); return a.k + b.k; } };
void take(View v) { printf("%s\n", v.p); }
int main() {
    struct Less { bool operator()(int a, int b) const { return a < b; } }; struct More { int calls = 0; bool operator()(double a, double b) { calls++; return a > b; } };
    int v[] = {4, 2, 8, 6}; double d[] = {1.5, 9.25, 3}; printf("%d %.2f\n", best(v, 4, Less{}), best(d, 3, More())); printf("%d %.2f\n", sum3(1, 2, 3), sum3(0.5, 0.25, 1.0));
    enum Color { Red, Green = 5, Blue }; enum class Mode : char { Off, On }; Color c = Blue; Mode m = Mode::On; switch (c) { case Red: printf("red\n"); break; case Blue: printf("blue %d %d %d\n", c, (int)m, (int)sizeof(m)); break; default: break; }
    struct Base { virtual int f() const { return 1; } virtual ~Base() {} }; struct Derived : Base { int k = Green; int f() const override { return Base::f() + k; } }; Base* b = new Derived; printf("%d\n", b->f()); delete b;
    static const struct { const char* name; int n; } table[] = {{"one", 1}, {"two", 2}}; for (const auto& t : table) printf("%s=%d ", t.name, t.n); struct P { int x, y; } p{3, 4}, *q = &p; typedef struct { int z; } Z; Z z{7}; printf("%d %d %d\n", p.x, q->y, z.z);
    using Int = int; auto twice = [](Int x) { Int y = 2 * x; return y + Red; }; printf("%d\n", twice(21));
    Holder h{{"hi"}}; printf("%s\n", h.get().p); take(h.t); View w = h.t; View u(h.t); const View& r = h.t; View l{h.t}; printf("%s %s %s %s\n", w.p, u.p, r.p, l.p); printf(" %d\n", h.count()); return 0;
}
