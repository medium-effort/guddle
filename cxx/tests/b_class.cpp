#include <stdio.h>
class Counter { int v; int step = 2; public: Counter(int a) : v(a) {} Counter(int a, int s) : v(a), step(s) {} int get() const { return v; } Counter& add() { v += step; return *this; } };
struct V2 { double x, y; V2 operator+(const V2& o) const { V2 r{x + o.x, y + o.y}; return r; } bool operator==(const V2& o) const { return x == o.x && y == o.y; } };
V2 operator*(const V2& a, double k) { V2 r{a.x * k, a.y * k}; return r; }
int main() { Counter c(5); c.add().add(); Counter d(1, 10); d.add(); printf("%d %d\n", c.get(), d.get()); V2 a{1, 2}; V2 b{3, 4}; V2 s = (a + b) * 2.0; printf("%.1f %.1f %d\n", s.x, s.y, s == a); return 0; }
