#include <stdio.h>

struct A {
    int a = 1;
    int get() const { return a; }
    void set(int x) { a = x; }
};
struct B : virtual A { int b = 2; int base_b() const { return get() + b; } };
struct C : virtual A { int c = 3; int base_c() const { return get() + c; } };
struct D : B, C { int d = 4; int total() const { return get() + b + c + d; } };

int main() {
    D d;
    d.set(10);
    B* pb = &d;
    C* pc = &d;
    printf("%d %d %d %d %d %d %zu\n", d.get(), pb->base_b(), pc->base_c(), d.total(), d.a, pc->get(), sizeof(D));
    A* pa = pc;
    pa->set(20);
    printf("%d %d %d\n", d.a, pb->get(), d.get());
    return 0;
}
