// Microsoft's <memory>, <tuple>, <optional>, <variant>, <array> and <utility>.
#include <array>
#include <memory>
#include <optional>
#include <stdio.h>
#include <tuple>
#include <utility>
struct A { int v; A(int x) : v(x) { printf("+%d ", v); } virtual ~A() { printf("~%d ", v); } virtual int get() const { return v; } }; struct B : A { B(int x) : A(x) {} int get() const override { return v * 10; } }; struct Free { void operator()(int* p) const { printf("free %d ", *p); } };
std::optional<int> half(int x) { if (x % 2) return std::nullopt; return x / 2; } std::tuple<int, char, double> three() { return {1, 'x', 2.5}; }
int main() {
    { auto p = std::make_unique<B>(3); std::unique_ptr<A> q = std::move(p); printf("%d %d ", p == nullptr, q->get()); q.reset(new A(5)); printf("%d ", q->get()); } printf("\n"); { auto s = std::make_shared<B>(4); std::shared_ptr<A> r = s; std::weak_ptr<A> w = r; printf("%d %d ", (int)s.use_count(), r->get()); s.reset(); printf("%d ", (int)w.use_count()); r.reset(); printf("%d ", (int)w.expired()); } printf("\n"); { int x = 9; std::unique_ptr<int, Free> f(&x); printf("%d ", (int)sizeof f); } printf("\n");
    printf("%d %d %d\n", half(8).value(), half(3).value_or(-1), (int)half(3).has_value()); auto [i, c, d] = three(); printf("%d %c %.1f %d\n", i, c, d, (int)std::tuple_size<decltype(three())>::value); auto t = std::make_tuple(7, 8.5); std::get<0>(t)++; int a; double b; std::tie(a, b) = t; printf("%d %.1f\n", a, b); std::array<int, 4> r{{4, 3, 2, 1}}; int s = 0; for (int x : r) s = s * 10 + x; printf("%d %d %d\n", s, (int)r.size(), r.back()); auto pr = std::make_pair(1, "one"); printf("%d %s\n", pr.first, pr.second); std::unique_ptr<int[]> arr(new int[3]{1, 2, 3}); printf("%d\n", arr[1]); return 0;
}
