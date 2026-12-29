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
int main() { Vec<int> v; for (int i = 0; i < 6; i++) v.push((i * 7) % 5); sort(v, Less()); for (auto& x : v) printf("%d ", x); sort(v, Greater()); for (int x : v) printf("%d ", x); printf("\n");
  Vec<Pair<int, double>> q; q.push(make(1, 2.5)); q.push(make(2, 4.5)); double s = 0; for (auto& e : q) s += e.first * e.second; printf("%.2f %d %.1f\n", s, mx(3, 9), mx(2.5, 1.5));
  Arr<double, 4> a; for (int i = 0; i < 4; i++) a.d[i] = i * 1.5; printf("%d %.1f %d %d %.3f\n", a.size(), a.sum(), fib<20>(), quarter(100), quarter(1.0)); return 0; }
