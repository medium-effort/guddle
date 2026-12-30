struct Item { int v; };
struct Iter {
    const Item *p;
    explicit Iter(const Item *x) : p(x) {}
    const Item &operator*() const { return *p; }
    Iter &operator++() { ++p; return *this; }
    bool operator!=(const Iter &o) const { return p != o.p; }
};
struct Bag {
    const Item *a;
    int n;
    Iter begin() const { return Iter(a); }
    Iter end() const { return Iter(a + n); }
};
int sum_members(const Bag &b) {
    int s = 0;
    for (const Item &it : b) s += it.v;
    return s;
}
struct Span {
    const int *a;
    int n;
};
const int *begin(const Span &s) { return s.a; }
const int *end(const Span &s) { return s.a + s.n; }
int sum_free(const Span &s) {
    int t = 0;
    for (int x : s) t += x;
    return t;
}
int main() {
    Item xs[3] = {{1}, {2}, {3}};
    Bag b{xs, 3};
    int ys[3] = {4, 5, 6};
    Span s{ys, 3};
    return sum_members(b) == 6 && sum_free(s) == 15 ? 0 : 1;
}
