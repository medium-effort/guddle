/* Variables that ask for more alignment than usual, in all three ways to write it. */
#include <stdio.h>

char pad0; __declspec(align(64)) int g0; char pad1; __declspec(align(64)) int g1 = 1; char pad2; int __declspec(align(64)) g2[4];
char pad3 = 1; __declspec(align(64)) int g3[4] = { 1 }; static char pad4; static __declspec(align(64)) int g4;
char pad5; int g5 __attribute__((aligned(64))); char pad6; _Alignas(64) int g6; char pad7; _Alignas(256) char g7[3];
typedef struct __declspec(align(64)) { int x; } Line;
char pad8; Line g8; char pad9; Line g9[2]; char pad10 = 2; Line g10 = { 1 };
char pad11; const __declspec(align(32)) float g11[8] = { 1 };

static int failed;

static void check(const char *name, const void *p, unsigned n) {
    if ((size_t)p % n == 0) return;
    printf("%s is at %u after a multiple of %u\n", name, (unsigned)((size_t)p % n), n);
    failed = 1;
}
#define CHECK(x, n) check(#x, &x, n)

int main(void) {
    static char s0; static __declspec(align(64)) int s1; static char s2 = 1; static int s3 __attribute__((aligned(64))) = 4;
    CHECK(g0, 64); CHECK(g1, 64); CHECK(g2, 64); CHECK(g3, 64); CHECK(g4, 64); CHECK(g5, 64); CHECK(g6, 64); CHECK(g7, 256);
    CHECK(g8, 64); CHECK(g9, 64); CHECK(g10, 64); CHECK(g11, 32); CHECK(s1, 64); CHECK(s3, 64);
    failed |= sizeof(Line) != 64 || pad0 + pad1 + pad2 + pad3 + pad4 + pad5 + pad6 + pad7 + pad8 + pad9 + pad10 + pad11 + s0 + s2 != 4;
    printf(failed ? "align: FAILED\n" : "align: ok\n");
    return failed;
}
