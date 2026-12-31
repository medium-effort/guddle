#include <stdio.h>

struct Obj {};
struct Base : Obj {};
struct Derived : Base {};

struct Holder {
    int kind;
    Holder(bool) : kind(1) {}
    Holder(const Obj*) : kind(2) {}
};

static int pick(bool) { return 1; }
static int pick(const Obj*) { return 2; }

static int pick_void(bool) { return 1; }
static int pick_void(const void*) { return 2; }

int main() {
    Derived d;
    Holder h(&d);
    printf("%d %d %d\n", pick(&d), pick_void(&d), h.kind);
    return pick(&d) == 2 && pick_void(&d) == 2 && h.kind == 2 ? 0 : 1;
}
