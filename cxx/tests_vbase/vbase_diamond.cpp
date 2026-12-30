#include <stdio.h>

struct A { int a; A(int x = 1) : a(x) { printf("A%d ", a); } ~A() { printf("~A%d ", a); } };
struct B : virtual A { int b; B() : b(2) { printf("B "); } ~B() { printf("~B "); } };
struct C : virtual A { int c; C() : c(3) { printf("C "); } ~C() { printf("~C "); } };
struct D : B, C { int d; D() : d(4) { printf("D "); } ~D() { printf("~D "); } };

int main() {
    {
        D d;
        d.a = 7;
        B* pb = &d;
        C* pc = &d;
        A* pa = pb;
        A* pb2 = pc;
        pa->a += 5;
        D e = d;
        e.a += 10;
        D g;
        g = d;
        printf("| %d %d %d %d %d %d %d %d %d %zu\n",
               d.a, e.a, d.b, d.c, d.d, g.a, g.d, pb2->a, pc->a, sizeof(D));
    }
    return 0;
}
