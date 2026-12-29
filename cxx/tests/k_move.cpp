// Moving, forwarding, templates with any number of parameters, fold expressions, structured bindings.
#include <stdio.h>
#include <string.h>
template <class T> struct rr { typedef T type; }; template <class T> struct rr<T&> { typedef T type; }; template <class T> struct rr<T&&> { typedef T type; };
template <class T> typename rr<T>::type&& move(T&& t) noexcept { return static_cast<typename rr<T>::type&&>(t); } template <class T> T&& forward(typename rr<T>::type& t) noexcept { return static_cast<T&&>(t); }
class Str { char* p; int n; public: static int alive, copies; Str(const char* s = "") : n((int)strlen(s)) { p = new char[n + 1]; memcpy(p, s, n + 1); alive++; } Str(const Str& o) : p(new char[o.n + 1]), n(o.n) { memcpy(p, o.p, n + 1); alive++; copies++; } Str(Str&& o) noexcept : p(o.p), n(o.n) { o.p = nullptr; o.n = 0; alive++; }
    ~Str() { delete[] p; alive--; } Str& operator=(Str o) { char* t = p; p = o.p; o.p = t; int k = n; n = o.n; o.n = k; return *this; } const char* c() const { return p ? p : "(moved)"; } int size() const { return n; } friend Str operator+(const Str& a, const Str& b) { Str r; delete[] r.p; r.n = a.n + b.n; r.p = new char[r.n + 1]; memcpy(r.p, a.p, a.n); memcpy(r.p + a.n, b.p, b.n + 1); return r; } };
int Str::alive = 0; int Str::copies = 0;
template <class T> struct Ptr { T* p; explicit Ptr(T* a = nullptr) : p(a) {} Ptr(Ptr&& o) : p(o.p) { o.p = nullptr; } Ptr(const Ptr&) = delete; Ptr& operator=(Ptr&& o) { delete p; p = o.p; o.p = nullptr; return *this; } ~Ptr() { delete p; } T* operator->() const { return p; } T& operator*() const { return *p; } explicit operator bool() const { return p != nullptr; } };
template <class T, class... A> Ptr<T> make(A&&... a) { return Ptr<T>(new T(forward<A>(a)...)); }
int which(int&) { return 1; } int which(const int&) { return 2; } int which(int&&) { return 3; } template <class T> int pass(T&& t) { return which(forward<T>(t)); }
template <class... T> int count(T...) { return sizeof...(T); } template <class... T> auto sum(T... t) { return (t + ... + 0); } template <class... T> bool all(T... t) { return (t && ...); }
void print() { printf("\n"); } template <class T, class... R> void print(const T& a, const R&... r) { printf("%d ", (int)a); print(r...); } template <class... T> void each(T... t) { ((printf("<%d>", t)), ...); printf("\n"); }
template <class... T> struct Tuple; template <> struct Tuple<> { static const int size = 0; }; template <class H, class... T> struct Tuple<H, T...> : Tuple<T...> { H h; static const int size = 1 + Tuple<T...>::size; Tuple(H a, T... t) : Tuple<T...>(t...), h(a) {} };
struct Pair { int a; double b; }; Pair get() { return {4, 2.5}; } Str greet(const char* n) { Str s("hi "); return s + n; }
int main() {
    { Str a("one"), b = a, c = move(a); printf("%s %s %s %d %d\n", a.c(), b.c(), c.c(), Str::alive, Str::copies); b = c; c = Str("two"); printf("%s %s %s\n", b.c(), c.c(), (b + c + "!").c()); printf("%s %d\n", greet("you").c(), greet("me").size()); Ptr<Str> p = make<Str>("owned"); Ptr<Str> q = move(p); printf("%d %d %s\n", !p, (bool)q, q->c()); q = make<Str>(b); printf("%s\n", (*q).c()); } printf("%d\n", Str::alive);
    int x = 1; const int y = 2; printf("%d %d %d %d %d\n", pass(x), pass(y), pass(5), which(x), which(move(x))); printf("%d %d %.1f %d %d\n", count(), count(1, 'a', 2.0), sum(1, 2.5, 3), all(true, 1, 'x'), all(true, false)); print(1, 2L, 'A', true); each(7, 8, 9);
    Tuple<int, double, char> t(1, 2.5, 'c'); printf("%d %d %.1f %c\n", t.size, t.h, static_cast<Tuple<double, char>&>(t).h, static_cast<Tuple<char>&>(t).h); auto [i, d] = get(); int arr[3] = {5, 6, 7}; auto& [u, v, w] = arr; v = 60; printf("%d %.1f %d %d\n", i, d, u + w, arr[1]); return 0;
}
