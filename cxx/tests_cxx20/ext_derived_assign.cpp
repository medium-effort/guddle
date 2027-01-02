#include <stdio.h>

struct BaseA {
    unsigned long long base_a;
    int assigned;
    BaseA() : base_a(0), assigned(0) {}
    BaseA(const BaseA& o) : base_a(o.base_a), assigned(o.assigned) {}
    BaseA& operator=(const BaseA& o) {
        base_a = o.base_a + 10;
        assigned += 1;
        return *this;
    }
};

struct BaseB {
    unsigned long long base_b;
    BaseB() : base_b(0) {}
    BaseB& operator=(const BaseB& o) {
        base_b = o.base_b + 20;
        return *this;
    }
};

struct Derived : BaseA, BaseB {
    unsigned long long derived_value;
    Derived() : derived_value(0) {}
};

struct Nested : Derived {
    unsigned long long nested_value;
    Nested() : nested_value(0) {}
};

int main() {
    Derived a, b;
    a.base_a = 1;
    a.base_b = 2;
    a.derived_value = 3;
    b.base_a = 40;
    b.base_b = 50;
    b.derived_value = 60;
    a = b;
    printf("derived %llu %d %llu %llu\n", a.base_a, a.assigned, a.base_b, a.derived_value);

    Nested x, y;
    x.base_a = 4;
    x.base_b = 5;
    x.derived_value = 6;
    x.nested_value = 7;
    y.base_a = 70;
    y.base_b = 80;
    y.derived_value = 90;
    y.nested_value = 100;
    x = y;
    printf("nested %llu %d %llu %llu %llu\n", x.base_a, x.assigned, x.base_b,
           x.derived_value, x.nested_value);
    return 0;
}
