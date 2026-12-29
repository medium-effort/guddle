// Namespaces: nested, unnamed, inline, aliases, using, and functions found through the types of their arguments.
#include <stdio.h>
namespace geo { struct Point { int x, y; }; int sum(Point p) { return p.x + p.y; } namespace detail { int twice(int v) { return 2 * v; } int level = 3; } inline namespace v2 { int version() { return 2; } } int far(const Point& a) { return detail::twice(sum(a)) + detail::level; } }
namespace geo { int later(); Point operator+(const Point& a, const Point& b) { return Point{a.x + b.x, a.y + b.y}; } }
int geo::later() { return detail::level * 10; }
namespace { int hidden = 5; int secret() { return hidden++; } }
namespace g = geo::detail;
namespace a::b::c { enum Kind { One = 1, Two }; Kind next(Kind k) { return k == One ? Two : One; } }
namespace util { template <class T> T biggest(T a, T b) { return a < b ? b : a; } template <class T> struct Box { T v; T get() const { return v; } }; }
using util::Box; using namespace a::b;
int level = 100;
int main() {
    geo::Point p{1, 2}, q = {3, 4}; printf("%d %d %d\n", geo::sum(p), sum(q), far(p + q)); // sum and far are found through Point
    printf("%d %d %d %d\n", geo::version(), geo::v2::version(), geo::later(), g::twice(21));
    int s1 = secret(), s2 = secret(); printf("%d %d %d\n", s1, s2, hidden); printf("%d %d %d\n", level, ::level, geo::detail::level);
    printf("%d %d\n", c::next(c::One), next(a::b::c::Two)); Box<int> b{7}; Box<util::Box<double>> bb{{2.5}}; printf("%d %.1f %d %.1f\n", b.get(), bb.get().get(), util::biggest(3, 9), util::biggest<double>(1, 0.5));
    { using namespace geo; Point r = p + p; printf("%d %d\n", r.x, version()); } { using geo::detail::twice; printf("%d\n", twice(4)); }
    return 0;
}
