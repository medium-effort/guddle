// Microsoft's own <vector>, unchanged.
#include <stdio.h>
#include <vector>
struct Loud { int v; static int alive, copies, moves; Loud(int a = 0) : v(a) { alive++; } Loud(const Loud& o) : v(o.v) { alive++; copies++; } Loud(Loud&& o) noexcept : v(o.v) { o.v = -1; alive++; moves++; } Loud& operator=(const Loud& o) { v = o.v; copies++; return *this; } Loud& operator=(Loud&& o) noexcept { v = o.v; o.v = -1; moves++; return *this; } ~Loud() { alive--; } }; int Loud::alive = 0, Loud::copies = 0, Loud::moves = 0;
struct Point { double x, y; };
std::vector<int> primes(int n) { std::vector<char> no(n + 1); std::vector<int> r; for (int i = 2; i <= n; i++) { if (no[i]) continue; r.push_back(i); for (int k = i * 2; k <= n; k += i) no[k] = 1; } return r; }
int main() {
    std::vector<int> v; for (int i = 0; i < 10; i++) v.push_back(i * i); int s = 0; for (int x : v) s += x; printf("%d %d %d\n", (int)v.size(), s, (int)v.capacity());
    auto p = primes(100); printf("%d primes:", (int)p.size()); for (auto x : p) printf(" %d", x); printf("\n");
    std::vector<Point> q; q.push_back({1.5, 2}); q.emplace_back(); q.back().y = 7; q.resize(4); printf("%.1f %.1f %d\n", q[0].x, q[1].y, (int)q.size());
    { std::vector<Loud> a; for (int i = 0; i < 5; i++) a.emplace_back(i); std::vector<Loud> b = a; b.erase(b.begin() + 1); b.insert(b.begin(), Loud(42)); std::vector<Loud> c = std::move(a); printf("alive %d copies %d moves %d |", Loud::alive, Loud::copies, Loud::moves); for (const Loud& x : b) printf(" %d", x.v); printf(" | %d %d\n", (int)a.size(), (int)c.size()); } printf("alive %d\n", Loud::alive);
    std::vector<std::vector<int>> grid(3, std::vector<int>(4, 1)); grid[1][2] = 5; int t = 0; for (auto& row : grid) for (int x : row) t += x; printf("%d\n", t); v.clear(); v.shrink_to_fit(); printf("%d %d\n", (int)v.empty(), (int)v.capacity()); v.assign(3, 8); v.pop_back(); v.reserve(50); printf("%d %d %d\n", v.front(), (int)v.size(), (int)v.capacity()); return 0;
}
