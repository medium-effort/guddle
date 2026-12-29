#include <stdio.h>
#include <stdlib.h>
template<class T> struct Vec { T* p = nullptr; int n = 0; int c = 0; Vec() {} ~Vec() { for (int i = 0; i < n; i++) drop(p[i]); free(p); }
  T& push(const T& v) { grow(); p[n] = v; n++; return p[n - 1]; } T& operator[](int i) { return p[i]; } int size() const { return n; } T* begin() { return p; } T* end() { return p + n; }
  void grow() { if (n == c) { c = c ? c * 2 : 4; p = (T*)realloc(p, c * sizeof(T)); } } };
template<class T> void drop(T& x) {}
template<class T> T mx(T a, T b) { return a > b ? a : b; }
template<class T> void sw(T& a, T& b) { T t = a; a = b; b = t; }
struct Less { bool operator()(int a, int b) const { return a < b; } };
struct Greater { bool operator()(int a, int b) const { return a > b; } };
template<class T, class F> void sort(Vec<T>& v, F cmp) { for (int i = 0; i < v.size(); i++) for (int j = i + 1; j < v.size(); j++) if (cmp(v[j], v[i])) sw(v[i], v[j]); }
template<class A, class B> struct Pair { A first; B second; };
template<class A, class B> Pair<A, B> make(A a, B b) { Pair<A, B> r{a, b}; return r; }
template<int N> int fib() { if constexpr (N < 2) return N; else return fib<N - 1>() + fib<N - 2>(); }
template<class T, int N> struct Arr { T d[N]; int size() const { return N; } T sum() { T s = 0; for (int i = 0; i < N; i++) s += d[i]; return s; } };
template<class T> auto half(T x) { return x / 2; }
template<class T> auto quarter(T x) { return half(half(x)); }
struct S0 { int a; double b; S0(int x) : a(x), b(x * 0.5) {} bool operator<(const S0& o) const { return a < o.a; } bool operator>(const S0& o) const { return a > o.a; } };
struct By0 { bool operator()(const S0& x, const S0& y) const { return x < y; } };
int use0(int k) { Vec<S0*> v; for (int i = 0; i < 5; i++) v.push(new S0((i * k) % 7)); int s = 0; for (auto& x : v) s += x->a * 1; S0 m = mx(S0(k), S0(3)); Arr<S0*, 3> r; Pair<S0*, int> q = make(v[0], s); for (auto& x : v) delete x; return s + m.a + r.size() + q.second + quarter(k); }
struct S1 { int a; double b; S1(int x) : a(x), b(x * 0.5) {} bool operator<(const S1& o) const { return a < o.a; } bool operator>(const S1& o) const { return a > o.a; } };
struct By1 { bool operator()(const S1& x, const S1& y) const { return x < y; } };
int use1(int k) { Vec<S1*> v; for (int i = 0; i < 5; i++) v.push(new S1((i * k) % 7)); int s = 0; for (auto& x : v) s += x->a * 2; S1 m = mx(S1(k), S1(3)); Arr<S1*, 3> r; Pair<S1*, int> q = make(v[0], s); for (auto& x : v) delete x; return s + m.a + r.size() + q.second + quarter(k); }
struct S2 { int a; double b; S2(int x) : a(x), b(x * 0.5) {} bool operator<(const S2& o) const { return a < o.a; } bool operator>(const S2& o) const { return a > o.a; } };
struct By2 { bool operator()(const S2& x, const S2& y) const { return x < y; } };
int use2(int k) { Vec<S2*> v; for (int i = 0; i < 5; i++) v.push(new S2((i * k) % 7)); int s = 0; for (auto& x : v) s += x->a * 3; S2 m = mx(S2(k), S2(3)); Arr<S2*, 3> r; Pair<S2*, int> q = make(v[0], s); for (auto& x : v) delete x; return s + m.a + r.size() + q.second + quarter(k); }
struct S3 { int a; double b; S3(int x) : a(x), b(x * 0.5) {} bool operator<(const S3& o) const { return a < o.a; } bool operator>(const S3& o) const { return a > o.a; } };
struct By3 { bool operator()(const S3& x, const S3& y) const { return x < y; } };
int use3(int k) { Vec<S3*> v; for (int i = 0; i < 5; i++) v.push(new S3((i * k) % 7)); int s = 0; for (auto& x : v) s += x->a * 4; S3 m = mx(S3(k), S3(3)); Arr<S3*, 3> r; Pair<S3*, int> q = make(v[0], s); for (auto& x : v) delete x; return s + m.a + r.size() + q.second + quarter(k); }
struct S4 { int a; double b; S4(int x) : a(x), b(x * 0.5) {} bool operator<(const S4& o) const { return a < o.a; } bool operator>(const S4& o) const { return a > o.a; } };
struct By4 { bool operator()(const S4& x, const S4& y) const { return x < y; } };
int use4(int k) { Vec<S4*> v; for (int i = 0; i < 5; i++) v.push(new S4((i * k) % 7)); int s = 0; for (auto& x : v) s += x->a * 5; S4 m = mx(S4(k), S4(3)); Arr<S4*, 3> r; Pair<S4*, int> q = make(v[0], s); for (auto& x : v) delete x; return s + m.a + r.size() + q.second + quarter(k); }
struct S5 { int a; double b; S5(int x) : a(x), b(x * 0.5) {} bool operator<(const S5& o) const { return a < o.a; } bool operator>(const S5& o) const { return a > o.a; } };
struct By5 { bool operator()(const S5& x, const S5& y) const { return x < y; } };
int use5(int k) { Vec<S5*> v; for (int i = 0; i < 5; i++) v.push(new S5((i * k) % 7)); int s = 0; for (auto& x : v) s += x->a * 6; S5 m = mx(S5(k), S5(3)); Arr<S5*, 3> r; Pair<S5*, int> q = make(v[0], s); for (auto& x : v) delete x; return s + m.a + r.size() + q.second + quarter(k); }
struct S6 { int a; double b; S6(int x) : a(x), b(x * 0.5) {} bool operator<(const S6& o) const { return a < o.a; } bool operator>(const S6& o) const { return a > o.a; } };
struct By6 { bool operator()(const S6& x, const S6& y) const { return x < y; } };
int use6(int k) { Vec<S6*> v; for (int i = 0; i < 5; i++) v.push(new S6((i * k) % 7)); int s = 0; for (auto& x : v) s += x->a * 7; S6 m = mx(S6(k), S6(3)); Arr<S6*, 3> r; Pair<S6*, int> q = make(v[0], s); for (auto& x : v) delete x; return s + m.a + r.size() + q.second + quarter(k); }
struct S7 { int a; double b; S7(int x) : a(x), b(x * 0.5) {} bool operator<(const S7& o) const { return a < o.a; } bool operator>(const S7& o) const { return a > o.a; } };
struct By7 { bool operator()(const S7& x, const S7& y) const { return x < y; } };
int use7(int k) { Vec<S7*> v; for (int i = 0; i < 5; i++) v.push(new S7((i * k) % 7)); int s = 0; for (auto& x : v) s += x->a * 8; S7 m = mx(S7(k), S7(3)); Arr<S7*, 3> r; Pair<S7*, int> q = make(v[0], s); for (auto& x : v) delete x; return s + m.a + r.size() + q.second + quarter(k); }
struct S8 { int a; double b; S8(int x) : a(x), b(x * 0.5) {} bool operator<(const S8& o) const { return a < o.a; } bool operator>(const S8& o) const { return a > o.a; } };
struct By8 { bool operator()(const S8& x, const S8& y) const { return x < y; } };
int use8(int k) { Vec<S8*> v; for (int i = 0; i < 5; i++) v.push(new S8((i * k) % 7)); int s = 0; for (auto& x : v) s += x->a * 9; S8 m = mx(S8(k), S8(3)); Arr<S8*, 3> r; Pair<S8*, int> q = make(v[0], s); for (auto& x : v) delete x; return s + m.a + r.size() + q.second + quarter(k); }
struct S9 { int a; double b; S9(int x) : a(x), b(x * 0.5) {} bool operator<(const S9& o) const { return a < o.a; } bool operator>(const S9& o) const { return a > o.a; } };
struct By9 { bool operator()(const S9& x, const S9& y) const { return x < y; } };
int use9(int k) { Vec<S9*> v; for (int i = 0; i < 5; i++) v.push(new S9((i * k) % 7)); int s = 0; for (auto& x : v) s += x->a * 1; S9 m = mx(S9(k), S9(3)); Arr<S9*, 3> r; Pair<S9*, int> q = make(v[0], s); for (auto& x : v) delete x; return s + m.a + r.size() + q.second + quarter(k); }
struct S10 { int a; double b; S10(int x) : a(x), b(x * 0.5) {} bool operator<(const S10& o) const { return a < o.a; } bool operator>(const S10& o) const { return a > o.a; } };
struct By10 { bool operator()(const S10& x, const S10& y) const { return x < y; } };
int use10(int k) { Vec<S10*> v; for (int i = 0; i < 5; i++) v.push(new S10((i * k) % 7)); int s = 0; for (auto& x : v) s += x->a * 2; S10 m = mx(S10(k), S10(3)); Arr<S10*, 3> r; Pair<S10*, int> q = make(v[0], s); for (auto& x : v) delete x; return s + m.a + r.size() + q.second + quarter(k); }
struct S11 { int a; double b; S11(int x) : a(x), b(x * 0.5) {} bool operator<(const S11& o) const { return a < o.a; } bool operator>(const S11& o) const { return a > o.a; } };
struct By11 { bool operator()(const S11& x, const S11& y) const { return x < y; } };
int use11(int k) { Vec<S11*> v; for (int i = 0; i < 5; i++) v.push(new S11((i * k) % 7)); int s = 0; for (auto& x : v) s += x->a * 3; S11 m = mx(S11(k), S11(3)); Arr<S11*, 3> r; Pair<S11*, int> q = make(v[0], s); for (auto& x : v) delete x; return s + m.a + r.size() + q.second + quarter(k); }
struct S12 { int a; double b; S12(int x) : a(x), b(x * 0.5) {} bool operator<(const S12& o) const { return a < o.a; } bool operator>(const S12& o) const { return a > o.a; } };
struct By12 { bool operator()(const S12& x, const S12& y) const { return x < y; } };
int use12(int k) { Vec<S12*> v; for (int i = 0; i < 5; i++) v.push(new S12((i * k) % 7)); int s = 0; for (auto& x : v) s += x->a * 4; S12 m = mx(S12(k), S12(3)); Arr<S12*, 3> r; Pair<S12*, int> q = make(v[0], s); for (auto& x : v) delete x; return s + m.a + r.size() + q.second + quarter(k); }
struct S13 { int a; double b; S13(int x) : a(x), b(x * 0.5) {} bool operator<(const S13& o) const { return a < o.a; } bool operator>(const S13& o) const { return a > o.a; } };
struct By13 { bool operator()(const S13& x, const S13& y) const { return x < y; } };
int use13(int k) { Vec<S13*> v; for (int i = 0; i < 5; i++) v.push(new S13((i * k) % 7)); int s = 0; for (auto& x : v) s += x->a * 5; S13 m = mx(S13(k), S13(3)); Arr<S13*, 3> r; Pair<S13*, int> q = make(v[0], s); for (auto& x : v) delete x; return s + m.a + r.size() + q.second + quarter(k); }
struct S14 { int a; double b; S14(int x) : a(x), b(x * 0.5) {} bool operator<(const S14& o) const { return a < o.a; } bool operator>(const S14& o) const { return a > o.a; } };
struct By14 { bool operator()(const S14& x, const S14& y) const { return x < y; } };
int use14(int k) { Vec<S14*> v; for (int i = 0; i < 5; i++) v.push(new S14((i * k) % 7)); int s = 0; for (auto& x : v) s += x->a * 6; S14 m = mx(S14(k), S14(3)); Arr<S14*, 3> r; Pair<S14*, int> q = make(v[0], s); for (auto& x : v) delete x; return s + m.a + r.size() + q.second + quarter(k); }
struct S15 { int a; double b; S15(int x) : a(x), b(x * 0.5) {} bool operator<(const S15& o) const { return a < o.a; } bool operator>(const S15& o) const { return a > o.a; } };
struct By15 { bool operator()(const S15& x, const S15& y) const { return x < y; } };
int use15(int k) { Vec<S15*> v; for (int i = 0; i < 5; i++) v.push(new S15((i * k) % 7)); int s = 0; for (auto& x : v) s += x->a * 7; S15 m = mx(S15(k), S15(3)); Arr<S15*, 3> r; Pair<S15*, int> q = make(v[0], s); for (auto& x : v) delete x; return s + m.a + r.size() + q.second + quarter(k); }
struct S16 { int a; double b; S16(int x) : a(x), b(x * 0.5) {} bool operator<(const S16& o) const { return a < o.a; } bool operator>(const S16& o) const { return a > o.a; } };
struct By16 { bool operator()(const S16& x, const S16& y) const { return x < y; } };
int use16(int k) { Vec<S16*> v; for (int i = 0; i < 5; i++) v.push(new S16((i * k) % 7)); int s = 0; for (auto& x : v) s += x->a * 8; S16 m = mx(S16(k), S16(3)); Arr<S16*, 3> r; Pair<S16*, int> q = make(v[0], s); for (auto& x : v) delete x; return s + m.a + r.size() + q.second + quarter(k); }
struct S17 { int a; double b; S17(int x) : a(x), b(x * 0.5) {} bool operator<(const S17& o) const { return a < o.a; } bool operator>(const S17& o) const { return a > o.a; } };
struct By17 { bool operator()(const S17& x, const S17& y) const { return x < y; } };
int use17(int k) { Vec<S17*> v; for (int i = 0; i < 5; i++) v.push(new S17((i * k) % 7)); int s = 0; for (auto& x : v) s += x->a * 9; S17 m = mx(S17(k), S17(3)); Arr<S17*, 3> r; Pair<S17*, int> q = make(v[0], s); for (auto& x : v) delete x; return s + m.a + r.size() + q.second + quarter(k); }
struct S18 { int a; double b; S18(int x) : a(x), b(x * 0.5) {} bool operator<(const S18& o) const { return a < o.a; } bool operator>(const S18& o) const { return a > o.a; } };
struct By18 { bool operator()(const S18& x, const S18& y) const { return x < y; } };
int use18(int k) { Vec<S18*> v; for (int i = 0; i < 5; i++) v.push(new S18((i * k) % 7)); int s = 0; for (auto& x : v) s += x->a * 1; S18 m = mx(S18(k), S18(3)); Arr<S18*, 3> r; Pair<S18*, int> q = make(v[0], s); for (auto& x : v) delete x; return s + m.a + r.size() + q.second + quarter(k); }
struct S19 { int a; double b; S19(int x) : a(x), b(x * 0.5) {} bool operator<(const S19& o) const { return a < o.a; } bool operator>(const S19& o) const { return a > o.a; } };
struct By19 { bool operator()(const S19& x, const S19& y) const { return x < y; } };
int use19(int k) { Vec<S19*> v; for (int i = 0; i < 5; i++) v.push(new S19((i * k) % 7)); int s = 0; for (auto& x : v) s += x->a * 2; S19 m = mx(S19(k), S19(3)); Arr<S19*, 3> r; Pair<S19*, int> q = make(v[0], s); for (auto& x : v) delete x; return s + m.a + r.size() + q.second + quarter(k); }
int main() { long long t = 0;
t += use0(1);
t += use1(2);
t += use2(3);
t += use3(4);
t += use4(5);
t += use5(6);
t += use6(7);
t += use7(8);
t += use8(9);
t += use9(10);
t += use10(11);
t += use11(1);
t += use12(2);
t += use13(3);
t += use14(4);
t += use15(5);
t += use16(6);
t += use17(7);
t += use18(8);
t += use19(9);
printf("%lld\n", t); return 0; }
