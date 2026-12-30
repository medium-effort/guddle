/* Code that looks like well-known macros but means something else. gpucc recognised some expressions of Linux by their
   beginning and end only and gave the answer Linux needs. Every expression here must really be calculated, in each
   place where the compiler does that in its own way. */
#include <stdio.h>

#define H8(w) ((unsigned int)((!!((w) & (1ULL << 0))) + (!!((w) & (1ULL << 1))) + (!!((w) & (1ULL << 2))) + \
    (!!((w) & (1ULL << 3))) + (!!((w) & (1ULL << 4))) + (!!((w) & (1ULL << 5))) + (!!((w) & (1ULL << 6))) + (!!((w) & (1ULL << 7)))))
#define H16(w) (H8(w) + H8((w) >> 8))
#define H32(w) (H16(w) + H16((w) >> 16))
#define H64(w) (H32(w) + H32((w) >> 32))   /* counts bits */
#define G16(w) (H8(w) - H8((w) >> 8))
#define G32(w) (G16(w) + H16((w) >> 16))
#define G64(w) (G32(w) + H32((w) >> 32))   /* does not */
#define K32(w) (H16(w) * H16((w) >> 16))
#define K64(w) (K32(w) + H32((w) >> 32))

#define BIT(n, i, v) (n) & (1ULL << i) ? v :
#define LOG_LOW(n) BIT(n, 9, 9) BIT(n, 8, 8) BIT(n, 7, 7) BIT(n, 6, 6) BIT(n, 5, 5) BIT(n, 4, 4) BIT(n, 3, 3) BIT(n, 2, 2) 1
#define LOG_TOP(n) (n) < 2 ? 0 : BIT(n, 63, 63) BIT(n, 62, 62) BIT(n, 40, 40) BIT(n, 32, 32) BIT(n, 12, 12) BIT(n, 11, 11)
#define LOG(n) (LOG_TOP(n) BIT(n, 10, 10) LOG_LOW(n))
#define ODD(n) (LOG_TOP(n) BIT(n, 10, 77) LOG_LOW(n))

#define VALUES(X) \
    X(0, H64(0x0123456789abcdefULL), 32) X(1, G64(0x0123456789abcdefULL), 22) X(2, K64(0x0123456789abcdefULL), 108) \
    X(3, H64(~0ULL), 64) X(4, G64(~0ULL), 48) X(5, K64(~0ULL), 288) X(6, H64(0xf0f1ULL), 9) X(7, G64(0xf0f1ULL), 1) \
    X(8, LOG(1024ULL), 10) X(9, ODD(1024ULL), 77) X(10, ODD(2048ULL), 11) X(11, LOG(1), 0) X(12, LOG(4294967296ULL), 32) \
    X(13, sizeof(struct { int : (-0); int x; }), 4) X(14, sizeof(struct { int : 5; int x; }), 8) \
    X(15, sizeof(struct { int : (-0); char c[9]; int z; }), 16) X(16, sizeof(struct { int : 5; char c[12]; }), 16) \
    X(17, sizeof(struct { int : (-!!(0)); long long x; }) + 1, 9)

#define AS_ENUM(i, e, want) E##i = (int)(e),
#define AS_ITEM(i, e, want) (int)(e),
#define AS_WANT(i, e, want) want,
#define AS_CODE(i, e, want) { int v = (int)(e), c = 0; if ((e) == want) c = 1; check(i, "code", v, want); check(i, "condition", c, 1); \
    check(i, "array size", (int)sizeof(char[(int)(e) + 5]), want + 5); }
enum { VALUES(AS_ENUM) COUNT = 18 };
static int global[] = { VALUES(AS_ITEM) };
static const int want[] = { VALUES(AS_WANT) };
static int failed;
static void check(int i, const char *where, int got, int expected) {
    if (got != expected) { printf("expression %d, %s: %d instead of %d\n", i, where, got, expected); failed = 1; }
}

/* the names and bodies of Linux, but other helpers: here 5 means "is defined" */
#define __is_defined(x) (x == 5)
#define IS_BUILTIN(option) __is_defined(option)
#define IS_MODULE(option) __is_defined(option##_MODULE)
#define OPT_A 5
#define OPT_B 1
#define OPT_B_MODULE 5
#define __AC(X, Y) (X + 1)
#define _AC(X, Y) __AC(X, Y)
#define SIZE (_AC(1, UL) << 3)
static int macros(void) {
    int r = 0;
#if IS_BUILTIN(OPT_A)
    r |= 1;
#endif
#if IS_BUILTIN(OPT_B)
    r |= 2;
#endif
#if IS_MODULE(OPT_B)
    r |= 4;
#endif
#if SIZE == 16
    r |= 8;
#endif
#if _AC(7, UL) == 8
    r |= 16;
#endif
    return r;
}

/* Long tables are divided between many GPU threads. Each of them must be able to read a struct. */
struct named { int a, b, c; };
#define ROW (int)sizeof(struct { int a; int b; }), sizeof(struct { char c[9]; int d; }), \
    (int)(sizeof(union { char a[3]; struct { long long x, y, z; } in; short *p; })), sizeof(struct { struct named n; int (*f)(int, int); }), \
    sizeof(struct { struct { int a : 3, b : 4; } x[3]; char t; }), 7,
#define ROWS ROW ROW ROW ROW ROW ROW ROW ROW
static const int row[] = { 8, 16, 24, 24, 16, 7 };
static int long_global[] = { ROWS ROWS }, one_row[] = { ROW };
static struct { int i; long long n; } pairs[] = { { 1, sizeof(struct { int a; int b; }) }, { 2, sizeof(struct { short s[5]; }) }, { 3, 4 }, { 5, 6 } };
static void tables(void) {
    static int long_static[] = { ROWS ROWS ROWS ROWS ROWS ROWS ROWS ROWS ROWS ROWS ROWS ROWS ROWS ROWS ROWS ROWS };
    static int picked[] = { [3] = sizeof(struct { int a; int b; }), [1] = 5, [40] = sizeof(struct { char c[6]; }), 9 };
    int i;
    for (i = 0; i < (int)(sizeof(long_global) / sizeof(int)); i++) check(200 + i, "long global table", long_global[i], row[i % 6]);
    for (i = 0; i < (int)(sizeof(long_static) / sizeof(int)); i++) check(1000 + i, "long static table", long_static[i], row[i % 6]);
    for (i = 0; i < 6; i++) check(200 + i, "short table", one_row[i], row[i]);
    check(300, "picked", picked[3] * 1000 + picked[1] * 100 + picked[40] * 10 + picked[41], 8569);
    check(301, "pairs", (int)(pairs[0].n * 100 + pairs[1].n), 810);
}

int main(void) {
    static int inner[] = { VALUES(AS_ITEM) };
    int local[] = { VALUES(AS_ITEM) }, enums[] = { E0, E1, E2, E3, E4, E5, E6, E7, E8, E9, E10, E11, E12, E13, E14, E15, E16, E17 }, i;
    for (i = 0; i < COUNT; i++) {
        check(i, "enum", enums[i], want[i]);
        check(i, "global", global[i], want[i]);
        check(i, "static", inner[i], want[i]);
        check(i, "local", local[i], want[i]);
    }
    VALUES(AS_CODE)
    tables();
    check(100, "macros", macros(), 1 | 4 | 8 | 16);
    printf(failed ? "lookalike: FAILED\n" : "lookalike: ok\n");
    return failed;
}
