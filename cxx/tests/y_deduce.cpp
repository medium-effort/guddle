// Class templates without written arguments, with and without deduction guides; std::variant, std::visit and std::optional.
#include <array>
#include <functional>
#include <optional>
#include <stdio.h>
#include <string>
#include <tuple>
#include <utility>
#include <variant>
#include <vector>
template <class T> struct Box { T v; Box(T x) : v(x) {} T get() const { return v; } }; template <class T, class U = int> struct Two { T a; U b; Two(T x, U y = 7) : a(x), b(y) {} }; template <class T, int N> struct Row { T d[N]; Row(const T (&x)[N]) { for (int i = 0; i < N; i++) d[i] = x[i]; } int n() const { return N; } }; template <class T> struct Text { T v; Text(T x) : v(x) {} }; Text(const char*) -> Text<std::string>;
template <class F> struct Later { F f; Later(F g) : f(g) {} ~Later() { f(); } }; template <class... Ts> struct overloaded : Ts... { using Ts::operator()...; }; template <class... Ts> overloaded(Ts...) -> overloaded<Ts...>;
struct Num { double v; }; struct Neg { int depth; }; using Tok = std::variant<Num, Neg, std::string>; Box global(2.5); const std::pair both{1, 'c'};
int main() {
    Box a(3); Box b{4.5}; const Box c = 'x'; Two d(1.5); Two e(1, 2.5f); int raw[] = {1, 2, 3}; Row r(raw); Text t("text"); Box copy(a); printf("%d %.1f %c %d %d %d %d %.1f %d %d %s %d %.1f %d%c\n", a.get(), b.get(), c.get(), d.b, (int)sizeof(d), e.a, (int)sizeof(e), (double)e.b, r.n(), r.d[2], t.v.c_str(), copy.v, global.v, both.first, both.second);
    std::pair p(1, 2.5); std::vector v{3, 1, 2}; std::tuple u{1, 'a', std::string("s")}; std::array q{4, 5, 6}; std::optional o(9); std::function f = [](int x) { return x + 1; }; std::vector w(v.begin(), v.end() - 1); printf("%d %.1f %d %d %c %s %d %d %d %d\n", p.first, p.second, (int)v.size(), v[0], std::get<1>(u), std::get<2>(u).c_str(), (int)q.size(), *o, f(4), (int)w.size());
    { Later l([] { printf("later\n"); }); printf("first "); } printf("%d\n", Box(5).get() + std::pair(1, 2).second);
    std::vector<Tok> toks{Num{1.5}, Neg{2}, std::string("abc")}; for (auto& x : toks) std::visit(overloaded{[](Num n) { printf("num %.1f, ", n.v); }, [](Neg n) { printf("neg %d, ", n.depth); }, [](const std::string& s) { printf("str %s\n", s.c_str()); }}, x);
    Tok k = Neg{5}; k = std::string("now text"); printf("%d %s %d\n", (int)k.index(), std::get<std::string>(k).c_str(), std::holds_alternative<Num>(k)); if (auto* n = std::get_if<Num>(&toks[0])) printf("%.1f\n", n->v); std::optional<std::string> none, some = "value"; printf("%d %s %s\n", none.has_value(), some->c_str(), none.value_or("other").c_str()); some.reset(); constexpr int in[]{8, 9}; printf("%d %d\n", some.has_value(), in[1]); return 0;
}
