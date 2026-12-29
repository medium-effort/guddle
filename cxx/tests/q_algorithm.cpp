// Microsoft's <algorithm>, <numeric> and <functional>.
#include <algorithm>
#include <functional>
#include <numeric>
#include <stdio.h>
#include <vector>
struct P { int a; double b; }; int twice(int x) { return 2 * x; } struct Adder { int n; int operator()(int x) const { return x + n; } };
template <class T> void show(const T& v) { for (auto& x : v) printf("%d ", (int)x); printf("\n"); }
int main() {
    std::vector<int> v; for (int i = 0; i < 40; i++) v.push_back(i * 7919 % 101); std::sort(v.begin(), v.end()); show(v); std::sort(v.begin(), v.end(), [](int a, int b) { return a > b; }); show(v); std::sort(v.begin(), v.end(), std::less<>()); std::reverse(v.begin(), v.end());
    printf("%d %d %d\n", v[0], std::accumulate(v.begin(), v.end(), 0), (int)std::count_if(v.begin(), v.end(), [](int x) { return x % 2 == 0; })); v.erase(std::remove_if(v.begin(), v.end(), [](int x) { return x % 3; }), v.end()); show(v);
    std::vector<P> p{{3, 1.5}, {1, 2.5}, {2, 0.5}}; std::sort(p.begin(), p.end(), [](const P& x, const P& y) { return x.b < y.b; }); for (auto& x : p) printf("%d:%.1f ", x.a, x.b); auto it = std::find_if(p.begin(), p.end(), [](const P& x) { return x.a == 1; }); printf("| %d %.1f\n", (int)(it - p.begin()), it->b);
    int a[] = {5, 3, 9, 1}; std::sort(a, a + 4); show(a); printf("%d %d %d %d\n", *std::max_element(a, a + 4), *std::min_element(a, a + 4), std::max(3, 7), std::min({4, 2, 8})); std::vector<int> w(4); std::transform(a, a + 4, w.begin(), twice); show(w); std::iota(w.begin(), w.end(), 10); show(w); std::fill(w.begin(), w.begin() + 2, 7); show(w); printf("%d %d\n", (int)std::binary_search(a, a + 4, 9), (int)(std::lower_bound(a, a + 4, 4) - a));
    int k = 5; std::function<int(int)> f = [k](int x) { return x + k; }; printf("%d ", f(3)); f = twice; printf("%d ", f(3)); f = Adder{100}; printf("%d ", f(3)); std::function<int(int)> g = f; f = nullptr; printf("%d %d %d\n", (int)!f, (int)(bool)g, g(1)); std::stable_sort(v.begin(), v.end()); std::unique(v.begin(), v.end()); std::next_permutation(a, a + 4); show(a); std::swap(a[0], a[3]); show(a); return 0;
}
