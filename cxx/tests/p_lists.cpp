// { } lists for std::initializer_list, and typeid.
#include <initializer_list>
#include <stdio.h>
#include <typeinfo>
#include <vector>
struct Loud { int v; Loud(int a) : v(a) { printf("+%d ", v); } Loud(const Loud& o) : v(o.v) { printf("c%d ", v); } ~Loud() { printf("~%d ", v); } };
int sum(std::initializer_list<int> l) { int s = 0; for (int x : l) s += x; return s; } template <class T> T biggest(std::initializer_list<T> l) { T b = *l.begin(); for (const T& x : l) if (b < x) b = x; return b; }
struct Bag { int n; const char* how; Bag(std::initializer_list<int> l) : n((int)l.size()), how("list") {} Bag(int a, int b) : n(a * b), how("two") {} Bag() : n(-1), how("none") {} }; template <class T> class Box { T t; }; enum Color { red }; union Both { int a; float b; };
template <class... A> int all(A... a) { return sum({a..., 100}); }
int main() {
    std::vector<int> v{3, 1, 2}; std::vector<double> d = {1.5, 2.5}; for (int x : {1, 2, 3}) printf("%d ", x); printf("%d %d %.1f %d %.1f\n", (int)v.size(), v[0], d[1], sum({4, 5, 6}), biggest({1.5, 9.25, 3.0}));
    Bag a{4, 5}, b(4, 5), c{}, e = {1, 2, 3}; printf("%s %d %s %d %s %d %s %d\n", a.how, a.n, b.how, b.n, c.how, c.n, e.how, e.n); for (const Loud& x : {Loud(1), Loud(2)}) printf("[%d] ", x.v); printf("\n"); { std::vector<Loud> l{7, 8}; printf("| "); } printf("\n");
    auto l = {10, 20, 30}; printf("%d %d\n", (int)l.size(), all(1, 2, 3)); std::vector<std::vector<int>> g{{1, 2}, {3}, {}}; printf("%d %d %d\n", (int)g.size(), (int)g[0].size(), (int)g[2].size()); v = {9, 8, 7, 6}; v.insert(v.end(), {5, 4}); for (int x : v) printf("%d ", x); printf("%d\n", sum({}));
    std::vector<int> big{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30}; printf("%d %d\n", (int)big.size(), big[29]);
    int i = 0; printf("%s, %s, %s, %s, %s, %s, %s, %s, %s\n", typeid(i).name(), typeid(unsigned long long).name(), typeid(Loud).name(), typeid(Box<Box<int>>).name(), typeid(const char*).name(), typeid(Color).name(), typeid(Both).name(), typeid(int(char, double)).name(), typeid(std::vector<int>).name()); printf("%d %d\n", typeid(i) == typeid(int), typeid(i) == typeid(long)); return 0;
}
