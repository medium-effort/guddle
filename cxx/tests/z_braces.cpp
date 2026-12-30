// { } around the parts of arrays and simple classes may be left out.
#include <array>
#include <stdio.h>
#include <string>
struct P { int a, b; }; struct Line { P from, to; const char* name; }; struct Name { char t[4]; int n; }; struct Big { int m[2][2]; P p; double d; }; struct Text { std::string s; int n; }; struct Der : P { int c; };
P gp[] = {1, 2, 3, 4, 5}; const Name names[] = {"abc", 1, "de", 2}; int grid[][2] = {1, 2, 3, 4, 5}; Line gl{1, 2, 3, 4, "line"}; constexpr std::array<int, 4> table{5, 6, 7}; static_assert(sizeof gp / sizeof *gp == 3 && sizeof names / sizeof *names == 2 && sizeof grid == 24 && table[2] == 7);
template <class... T> std::array<int, sizeof...(T)> list(T... t) { return {t...}; } template <class... T> int pairs(T... t) { P x[] = {t..., 9}; int s = 0; for (auto& p : x) s = s * 100 + p.a * 10 + p.b; return s; } int sum(const std::array<int, 3>& a) { return a[0] + a[1] + a[2]; }
int main() {
    std::array<int, 3> q{4, 5, 6}, r = {7, 8}; std::array<P, 2> s{1, 2, 3, 4}; std::array<P, 2> t{{{1, 2}, {3, 4}}}; std::array<std::string, 2> u{"one", "two"}; std::array<std::array<int, 2>, 2> v{1, 2, 3}; printf("%d %d %d %d %s %d %d\n", q[1], r[2], s[1].a, t[1].b, u[1].c_str(), v[1][0], v[1][1]);
    P one{8, 9}; Line l{one, 3, 4, "x"}; Line k = {5, 6, one}; Big b{1, 2, 3, 4, 5, 6, 7.5}; Big c{{{1}, {2}}, one}; Text w[] = {"a", 1, std::string("b"), 2}; Der d{1, 2, 3}; printf("%d %d %d %d %d %d | %d %d %.1f | %d %d %.1f | %d %s%d | %d\n", l.from.b, l.to.b, k.from.a, k.to.a, k.to.b, k.name == nullptr, b.m[1][0], b.p.b, b.d, c.m[1][0], c.p.a, c.d, (int)(sizeof w / sizeof *w), w[1].s.c_str(), w[1].n, d.c);
    printf("%d %d %d %d | %s %d %s %d | %d %d | %s %d\n", gp[1].b, gp[2].a, gp[2].b, table[3], names[0].t, names[0].n, names[1].t, names[1].n, grid[2][0], grid[2][1], gl.name, gl.to.a); auto z = list(3, 2, 1); printf("%d %d %d %d\n", (int)z.size(), z[0], pairs(1, 2, 3), sum({1, 2, 3})); return 0;
}
