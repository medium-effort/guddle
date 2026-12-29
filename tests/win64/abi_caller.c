#include "abi.h"
int printf(const char *, ...);
int sprintf(char *, const char *, ...);
void qsort(void *, unsigned long long, unsigned long long, cmp_fn);
static int fails;
#define CHECK(e) do { if (!(e)) { printf("FAIL line %d: %s\n", __LINE__, #e); fails++; } } while (0)
static int up(const void *a, const void *b) { return *(const int *)a - *(const int *)b; }
static int down(const void *a, const void *b) { struct S40 t; int i; for (i = 0; i < 10; i++) t.v[i] = i; return changes_copy(t) == 18 ? *(const int *)b - *(const int *)a : 0; }
static long long cb(int a, long long b, double c, float d, int e, long long f) { return a + b + (long long)(c * 8) + (long long)(d * 8) + e + f; }
int main(void) {
    struct S1 s1 = {7}; struct S2 s2 = {-300}; struct S3 s3 = {1, 2, 3}; struct S4 s4 = {2.5f}; struct S8 s8 = {40, 2};
    struct D8 d8 = {1.5}; struct S12 s12 = {4, 5, 6}; struct S16 s16 = {9, 0.5}; struct S40 s40; char text[200];
    int v[6] = {5, 3, 9, 1, 7, 2}, i, keep1 = 11, keep2 = 22, keep3 = 33, keep4 = 44;
    double (*fp)(int, double, long long, float, int, double, unsigned short) = mixed;
    CHECK(sizeof(long) == 4 && sizeof(void *) == 8 && sizeof(long long) == 8 && sizeof(s16) == 16);
    CHECK(sizeof(va_list) == 8 && 0x7fffffffL + 0ULL == 2147483647ULL && (long)-1 < 0 && (unsigned long)-1 == 4294967295U);
    CHECK(ints(-1, -2, 3, -4L, 5000000000LL, 250, 4000000000U) == -1 - 6 + 15 - 28 + 55000000000LL + 3250 + 68000000000LL);
    CHECK(floats(1.5f, 2.5, 3.5f, 4.5, 5.5f, 6.5) == 1.5 + 5 + 10.5 + 22.5 + 38.5 + 71.5);
    CHECK(mixed(1, 2.5, 3, 4.5f, 5, 6.5, 65535) == 1 + 5 + 9 + 18 + 25 + 39 + 458745.0);
    CHECK(fp(1, 2.5, 3, 4.5f, 5, 6.5, 7) == 1 + 5 + 9 + 18 + 25 + 39 + 49.0);
    CHECK(structs(s1, s2, s3, s4, s8, d8, s12, s16, 1000) == 7 - 600 + 42 + 10 + 190 + 9 + 105 + 72 + 4 + 1000);
    CHECK(r1(5).a == 6); s3 = r3(20); CHECK(s3.a == 20 && s3.b == 21 && s3.c == 22);
    CHECK(r4(5).f == 2.5f); s8 = r8(9); CHECK(s8.a == 9 && s8.b == -9); CHECK(rd8(10).d == 2.5);
    s12 = r12(6, 7); CHECK(s12.a == 6 && s12.b == 7 && s12.c == 42);
    s16 = r16(3, 2.25); CHECK(s16.a == 30000000000LL && s16.b == 2.25);
    s40 = r40(2, 1, 1, 1, 1); CHECK(s40.v[0] == 10 && s40.v[9] == 28);
    CHECK(changes_copy(s40) == 56 && s40.v[9] == 28);
    CHECK(sum_ints(7, 1, 2, 3, 4, 5, 6, 7) == 28); CHECK(sum_ints(1, -5) == -5); CHECK(sum_ints(0) == 0);
    CHECK(sum_mixed("idldsi", 1, 2.5, 3000000000LL, 4.25, "ab", 5) == 3000000000.0 + 12.75 + 195);
    s12.a = 1; s12.b = 2; s12.c = 3; s8.a = 10; s8.b = 20;
    s8 = va_structs(2, s8, s12, s8, s12); CHECK(s8.a == 22 && s8.b == 52);
    CHECK(callback(cb, 4) == 4 + 40000000000LL + 16 + 8 + 5 + 6 + 1);
    qsort(v, 6, sizeof v[0], up); CHECK(v[0] == 1 && v[2] == 3 && v[5] == 9);
    qsort(v, 6, sizeof v[0], down); CHECK(v[0] == 9 && v[5] == 1);
    sort_ints(v, 6, up); CHECK(v[0] == 1 && v[5] == 9);
    CHECK(big_frame(3) == big_frame(3));
    for (i = 0; i < 5; i++) { keep1 += keeps_registers(i, 2, 3, 4, 5, 6) & 1; keep2 ^= i; keep3 += keep2; keep4 -= keep1 & 1; }
    CHECK(shared_counter == 10 && shared_text[2] == 'a' && shared_array[3] == 4 && keep2 == 18);
    CHECK(small_ret(200) == -56 && small_uret(-1) == 65535 && fret(3.0f) == 4.5f);
    sprintf(text, "%d %s %.3f %lld %c %x %.1f", -7, "str", 3.14159, 1234567890123LL, 'z', 48879, 2.5f);
    for (i = 0; text[i] && text[i] == "-7 str 3.142 1234567890123 z beef 2.5"[i]; i++) {}
    CHECK(i == 37 && text[i] == 0);
    printf(fails ? "%d checks failed\n" : "all checks passed\n", fails);
    return fails ? 1 : 0;
}
