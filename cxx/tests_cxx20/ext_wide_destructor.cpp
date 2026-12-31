#include <stdio.h>

static int destroyed = 0;

struct D {
    int value;
    D() : value(1) {}
    ~D() { destroyed += value; }
};

struct Wide {
    D f0; D f1; D f2; D f3; D f4; D f5; D f6; D f7; D f8; D f9;
    D f10; D f11; D f12; D f13; D f14; D f15; D f16; D f17; D f18; D f19;
    D f20; D f21; D f22; D f23; D f24; D f25; D f26; D f27; D f28; D f29;
    D f30; D f31; D f32; D f33; D f34; D f35; D f36; D f37; D f38; D f39;
    D f40; D f41; D f42; D f43; D f44; D f45; D f46; D f47; D f48; D f49;
    D f50; D f51; D f52; D f53; D f54; D f55; D f56; D f57; D f58; D f59;
    D f60; D f61; D f62; D f63; D f64; D f65; D f66; D f67; D f68; D f69;
};

int main() {
    {
        Wide w;
    }
    printf("%d\n", destroyed);
    return destroyed == 70 ? 0 : 1;
}
