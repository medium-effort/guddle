#include <stdio.h>
#include <stdlib.h>
struct Node { int v; Node(int a) : v(a) { printf("n%d ", v); } ~Node() { printf("d%d ", v); } int get() { return v; } };
template<class T> struct Uptr { T* p; Uptr(T* a) : p(a) {} ~Uptr() { delete p; } T* operator->() { return p; } T& operator*() { return *p; } };
template<class K, class V> struct Ent { K k; V v; Ent<K, V>* next; };
template<class K, class V> struct Map { Ent<K, V>* h[16]; int n; Map() : n(0) { for (int i = 0; i < 16; i++) h[i] = nullptr; } ~Map() { for (int i = 0; i < 16; i++) { Ent<K, V>* e = h[i]; while (e) { Ent<K, V>* x = e->next; delete e; e = x; } } }
  V& operator[](const K& k) { int b = (int)k & 15; for (Ent<K, V>* e = h[b]; e; e = e->next) if (e->k == k) return e->v; Ent<K, V>* e = new Ent<K, V>; e->k = k; e->v = V(0); e->next = h[b]; h[b] = e; n++; return e->v; } };
int main() { Uptr<Node> a(new Node(4)); a->v += 1; printf("%d %d\n", a->get(), (*a).v); Map<int, double> m; for (int i = 0; i < 40; i++) m[i % 20] += 0.5; printf("%d %.1f\n", m.n, m[3]); Map<long long, int> k; k[100000000000LL] = 5; printf("%d %d\n", k[100000000000LL], k.n); return 0; }
