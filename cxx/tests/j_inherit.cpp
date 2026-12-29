// Inheritance: several bases, virtual functions in more than one of them, using, protected, calls while building.
#include <stdio.h>
struct Named { const char* n; Named(const char* a) : n(a) {} const char* name() const { return n; } }; struct Counted { int k = 1; void up() { ++k; } int count() const { return k; } };
struct Item : Named, Counted { int price; Item(const char* a, int p) : Named(a), price(p) { up(); } int count() const { return Counted::count() * 10; } };
struct Animal { virtual ~Animal() { printf("~Animal "); } virtual const char* says() const = 0; virtual int legs() const { return 4; } void show() const { printf("%s %d\n", says(), legs()); } };
struct Swims { int depth = 7; virtual ~Swims() { printf("~Swims "); } virtual int dive(int m) { return depth + m; } };
struct Dog : Animal { const char* says() const override { return "woof"; } }; struct Duck : Animal, Swims { int feathers = 100; const char* says() const override { return "quack"; } int legs() const override { return 2; } int dive(int m) override { return feathers + m; } ~Duck() override { printf("~Duck "); } };
struct Base { int v; Base(int a) : v(a) { init(); } virtual void init() { v += 1; } virtual ~Base() {} int f(int) { return 1; } int f(double) { return 2; } }; struct Derived : Base { using Base::Base; using Base::f; int extra = 5; void init() override { v += 100; } int f(const char*) { return 3; } };
struct Deep : Derived { Deep() : Derived(50) { init(); } void init() override final { Derived::init(); v += 1000; } };
template <class D> struct Crtp { int twice() { return 2 * static_cast<D*>(this)->value(); } }; struct Me : Crtp<Me> { int value() { return 21; } };
struct Empty {}; struct Holder : Empty { int x = 3; };
int swim(Swims& s) { return s.dive(1); } int price(const Named& n) { return static_cast<const Item&>(n).price; }
int main() {
    Item i("pen", 3); printf("%s %d %d %d\n", i.name(), i.count(), i.Counted::count(), price(i)); Counted* c = &i; c->up(); printf("%d %d\n", c->count(), static_cast<Item*>(c)->price);
    Animal* z[2] = {new Dog, new Duck}; for (Animal* a : z) a->show(); Duck* d = static_cast<Duck*>(z[1]); Swims* s = d; printf("%d %d %d\n", swim(*d), s->dive(5), s->depth); Swims plain; printf("%d\n", swim(plain)); delete z[0]; printf("| "); delete s; printf("\n");
    Derived e(1); printf("%d %d %d %d %d\n", e.v, e.f(1), e.f(1.5), e.f("x"), e.extra); Deep p; printf("%d\n", p.v); Me me; printf("%d %d %d\n", me.twice(), (int)sizeof(Holder), (int)sizeof(Empty)); Swims* none = static_cast<Duck*>(nullptr); printf("%d\n", none == nullptr); return 0;
}
