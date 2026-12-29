// Pointers to members: data and functions, .* and ->*, null, comparing, base classes, as template arguments' types, std::invoke, std::mem_fn, std::function.
#include <algorithm>
#include <functional>
#include <iterator>
#include <stdio.h>
#include <string>
#include <type_traits>
#include <vector>
struct Base { int id = 7; int twice() const { return id * 2; } }; struct Rec : Base { double w; std::string name; int n; int calls = 0; Rec(int i, double x, const char* s) : w(x), name(s), n(i) {} int add(int k) { calls++; return n + k; } const std::string& get() const { return name; } std::string longer(std::string s, int k) const { std::string r = name; while (k--) r += s; return r; } static int st(int x) { return -x; } int over(int) const { return 1; } int over(double) const { return 2; } };
template <class T, class C, class F> void sort_by(std::vector<C>& v, T F::*key) { std::sort(v.begin(), v.end(), [key](const C& a, const C& b) { return a.*key < b.*key; }); } template <class M> struct info; template <class R, class C, class... A> struct info<R (C::*)(A...)> { static constexpr int n = sizeof...(A); static constexpr bool cst = false; }; template <class R, class C, class... A> struct info<R (C::*)(A...) const> { static constexpr int n = sizeof...(A); static constexpr bool cst = true; };
static_assert(std::is_member_object_pointer_v<decltype(&Rec::w)> && std::is_member_function_pointer_v<decltype(&Rec::add)> && !std::is_member_pointer_v<decltype(&Rec::st)>); static_assert(info<decltype(&Rec::add)>::n == 1 && !info<decltype(&Rec::add)>::cst && info<decltype(&Rec::longer)>::n == 2 && info<decltype(&Rec::longer)>::cst); static_assert(std::is_same_v<decltype(&Rec::id), int Base::*>);
struct Op { const char* name; int (Rec::*f)(int); int Rec::*field; }; static const Op ops[] = {{"add", &Rec::add, &Rec::n}, {"none", nullptr, &Rec::calls}}; int Rec::*global = &Rec::n;
int main() {
    std::vector<Rec> v; v.emplace_back(3, 0.5, "c"); v.emplace_back(1, 2.5, "b"); v.emplace_back(2, 1.5, "a"); sort_by(v, &Rec::n); for (auto& r : v) printf("%d ", r.n); sort_by(v, &Rec::w); for (auto& r : v) printf("%.1f ", r.w); sort_by(v, &Rec::name); for (auto& r : v) printf("%s ", r.name.c_str()); printf("\n");
    Rec r(5, 1, "rec"); Rec* p = &r; const Rec cr(6, 1, "const"); int (Rec::*f)(int) = &Rec::add; double Rec::*d = &Rec::w; int Rec::*i = &Rec::id; int Rec::*none = nullptr; int (Rec::*o)(double) const = &Rec::over; auto g = &Rec::get; int (Rec::*b)() const = &Rec::twice;
    printf("%d %d ", (r.*f)(10), (p->*f)(20)); p->*d = 4.25; printf("%.2f %d %d %d %d %d\n", r.w, r.*i, none == nullptr, i != nullptr, i ? 1 : 0, none ? 1 : 0); printf("%s %s %d %d %d %s\n", (r.*g)().c_str(), (cr.*g)().c_str(), (r.*o)(1.0), (p->*b)(), f == &Rec::add, (cr.*(&Rec::longer))("-+", 3).c_str());
    for (auto& x : ops) printf("%s %d %d; ", x.name, x.f ? (r.*x.f)(1) : -1, r.*x.field); printf("%d %d\n", r.*global, r.calls); auto m = std::mem_fn(&Rec::add); std::function<int(Rec&, int)> h = &Rec::add; std::function k = [n = 3](int x) mutable { return n += x; }; printf("%d %d %d %d %d %d %s\n", std::invoke(&Rec::add, r, 1), std::invoke(&Rec::n, p), m(r, 2), h(r, 3), k(1), 0, std::invoke(&Rec::longer, cr, "ab", 2).c_str());
    std::vector<std::string> names; std::transform(v.begin(), v.end(), std::back_inserter(names), std::mem_fn(&Rec::name)); for (auto& s : names) printf("%s", s.c_str()); printf(" %d\n", (int)std::count_if(v.begin(), v.end(), std::bind(std::greater<>(), std::bind(&Rec::w, std::placeholders::_1), 1.0))); return 0;
}
