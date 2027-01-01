/* Language features that once compiled to wrong code. Prints one line per failed check. */
#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <wchar.h>

static int failed;
#define CHECK(c) do { if (!(c)) { printf("FAILED line %d: %s\n", __LINE__, #c); failed = 1; } } while (0)

static int callee(void *p, int a) { (void)p; return a + 1; }

/* A type that is only known inside the function, used by va_arg. */
static void *local_type(int n, ...) {
    va_list ap; void *r;
    va_start(ap, n);
    { typedef int (*fn_t)(void *, int); r = (void *)va_arg(ap, fn_t); }
    va_end(ap);
    return r;
}

/* The value of a `case` gets the type of the `switch`, and a range has no maximum size. */
static int case_unsigned(unsigned x) { switch (x) { case -1: return 5; case 7: return 7; } return 6; }
static int case_ranges(unsigned x, int y, unsigned long long z) {
    int r = 0;
    switch (x) { case -20 ... -2: r = 1; break; case -1: r = 2; break; case 0 ... 999: r = 3; break; }
    switch (y) { case -2000000000 ... -5: r += 10; break; case 5 ... 7: r += 20; break; case 100 ... 2000000000: r += 30; break; default: r += 40; }
    switch (z) { case 0x7000000000000000ull ... 0x9000000000000000ull: r += 100; break; case 0 ... 1: r += 200; }
    return r;
}

/* Values without inner braces go to the members in order. */
struct bpoint { int x, y; };
struct bline { struct bpoint a, b; };
struct bmix { char s[4]; union { int i; float f; } u; struct { unsigned p : 3, q : 7; } b; int z[2][2]; struct bline l; };
static struct bline bl1 = {1, 2, 3, 4}, bl2[] = {1, 2, 3, 4, {{5, 6}, 7, 8}, 9};
static int bm[2][3] = {1, 2, 3, 4, 5}, bopen[][2] = {1, 2, 3, 4, 5};
static struct bmix bx1 = {"abc", 5, 6, 70, 1, 2, 3, 4, {{8, 9}, 10, 11}};
static struct bmix bx2 = {'a', 'b', 0, 0, 5, 6, 70, .z = {1, 2, 3, 4}, 8, 9, 10, 11};
static struct bpoint bmake(int x) { struct bpoint p = {x, x + 1}; return p; }
static int bsum(struct bmix m) {
    return m.s[0] + m.s[1] + m.u.i * 2 + m.b.p * 3 + m.b.q * 5 + m.z[0][0] + m.z[0][1] * 7 + m.z[1][0] * 11 + m.z[1][1] * 13
         + m.l.a.x * 17 + m.l.a.y * 19 + m.l.b.x * 23 + m.l.b.y * 29;
}
static __declspec(noinline) int no_braces(int n) {
    struct bpoint p = {n, 2};
    struct bline l1 = {p, 3, 4}, l2 = {n, 2, bmake(3)}, l3 = {(struct bpoint){n, 2}, 3, 4}, list[] = {p, 3, 4, l1, n, 2, 3};
    static struct bline s1 = {{1, 2}, {3, 4}}, s2 = {1, 2, 3, 4}, s3[] = {1, 2, 3, 4, 5};
    struct bmix m = {"abc", n + 4, 6, 70, n, 2, 3, 4, {{8, 9}, 10, n + 10}};
    int g[2][2] = {n, 2, 3}, ok = sizeof list / sizeof list[0] == 3 && sizeof s3 / sizeof s3[0] == 2;
    const struct bline *all[] = {&l1, &l2, &l3, &list[0], &list[1], &s1, &s2, &s3[0], &bl1, &bl2[0]};
    for (int i = 0; i < 10; i++) ok = ok && all[i]->a.x == 1 && all[i]->a.y == 2 && all[i]->b.x == 3 && all[i]->b.y == 4;
    ok = ok && list[2].a.x == 1 && list[2].b.x == 3 && list[2].b.y == 0 && s3[1].a.x == 5 && s3[1].a.y == 0;
    return ok && bsum(m) == bsum(bx1) && g[0][0] == 1 && g[0][1] == 2 && g[1][0] == 3 && g[1][1] == 0;
}

/* {0} without inner braces, in local variables. The memory must become zero, also when registers hold other values. */
struct zcopy { unsigned a, b, c; };
struct zouter { struct zcopy in; unsigned z; };
struct zbits { struct { unsigned x : 3, y : 5; } f; int n; };
static __declspec(noinline) unsigned zero_fill(const unsigned *s, const unsigned char *p) {
    const unsigned *q = s;
    struct zcopy one = {0}, many[32] = {0};
    struct zouter o1[4] = {0}, o2[3] = {{0}};
    struct zbits b = {5};
    unsigned sum = one.a + one.b + one.c;
    for (int i = 0; i < 32; i++) sum += many[i].a + many[i].b + many[i].c;
    for (int i = 0; i < 4; i++) sum += o1[i].in.a + o1[i].in.b + o1[i].in.c + o1[i].z;
    for (int i = 0; i < 3; i++) sum += o2[i].in.a + o2[i].in.b + o2[i].in.c + o2[i].z;
    return sum + (q[0] & 0xFFu) + p[0] + b.f.x * 1000 + b.f.y + b.n;
}

/* An assignment that may not happen says nothing about the value afterwards. */
#define MAYBE(name, first, change, result) static __declspec(noinline) int name(int c) { int x = first, y = 0; change; (void)y; result }
MAYBE(maybe1, 1, c && (x = 5), if (x == 5) return 1; return 0;)
MAYBE(maybe2, 0, c || (x = 5), switch (x) { case 0: return 10; case 5: return 50; } return 7;)
MAYBE(maybe3, 0, c ? (x = 5) : (x = 6), if (x == 6) return 6; return 5;)
MAYBE(maybe4, 0, c && (x = 3, y = 4), if (x && y) return x * y; return -1;)
MAYBE(maybe5, 0, while (c-- && (x = 5)), return x ? 1 : 2;)
MAYBE(maybe6, 0, c && (c > 5 || (x = y = 5)), if (x) return 1; return y ? 2 : 0;)
MAYBE(maybe7, 5, c && (x &= 0), if (x) return 1; return 0;)
static __declspec(noinline) int maybe8(int c) { int x = 0, a[2] = {c && (x = 5), 7}; if (x) return a[1]; return a[0]; }
MAYBE(maybe9, 0, y = c ? (x = 5, 1) : 0, if (x) return y + 10; return y;)

static unsigned long long bits(double d) { unsigned long long u; memcpy(&u, &d, 8); return u; }

static const wchar_t g_wide[] = L"g\u00e9\x20ac";
static const wchar_t *g_ptrs[] = { L"one", L"two", L"three" };
static const wchar_t *g_tail = L"abcdef" + 2;
static struct { wchar_t name[6]; int n; } g_rec = { L"xyz", 7 };

static char g_braced[] = {"braced"};
static wchar_t g_wbraced[] = {L"wide",};
static const long long g_cond = 1 ? -1 : 0u;

static jmp_buf jb;
static void jump_out(int depth) { char pad[300]; pad[depth] = 1; if (depth == 0) longjmp(jb, 42); jump_out(depth - 1); pad[0]++; }

/* Structs nested deeper than ten levels. */
struct N0 { double d; };
struct N1 { struct N0 b; char w; };
struct N2 { struct N1 b; char w; };
struct N3 { struct N2 b; char w; };
struct N4 { struct N3 b; char w; };
struct N5 { struct N4 b; char w; };
struct N6 { struct N5 b; char w; };
struct N7 { struct N6 b; char w; };
struct N8 { struct N7 b; char w; };
struct N9 { struct N8 b; char w; };
struct N10 { struct N9 b; char w; };
struct N11 { struct N10 b; char w; };
struct N12 { struct N11 b; char w; };
struct N13 { struct N12 b; char w; };
struct N14 { struct N13 b; char w; };
struct N15 { struct N14 b; char w; };
struct N16 { struct N15 b; char w; };
struct N17 { struct N16 b; char w; };
struct N18 { struct N17 b; char w; };
struct N19 { struct N18 b; char w; };
struct N20 { struct N19 b; char w; };
union NU { struct N20 n; char raw[8]; };
struct NA { struct N12 two[2]; union NU u; };

int main(void) {
    volatile double zero = 0.0; volatile float zerof = 0.0f; volatile double x = 2.5;
    CHECK(bits(-zero) == 0x8000000000000000ull);
    CHECK(1.0 / -(double)zerof < 0);
    CHECK(-x == -2.5 && -(-x) == 2.5);

    /* Decimal literals must be rounded to the nearest double. */
    CHECK(bits(3.14159265358979323846) == 0x400921fb54442d18ull && bits(1e23) == 0x44b52d02c7e14af6ull);
    CHECK(bits(1.0e-10) == 0x3ddb7cdfd9d7bdbbull && bits(5e-324) == 1 && bits(2.2250738585072014e-308) == 0x10000000000000ull);
    CHECK(bits(123456789012345678901234567890.0) == 0x45f8ee90ff6c373eull && bits(1.7976931348623157e308) == 0x7fefffffffffffffull);
    CHECK(bits(1.00000017881393432617187499f) == 0x3ff0000020000000ull && bits(0x1.8p-1074) == 2 && 0x.8p1 == 1.0);

    CHECK(local_type(1, callee) == (void *)callee);

    CHECK(sizeof(long double) == sizeof(double));
    CHECK(sizeof(1.0L) == 8);
    { char b[40]; long double v = 1.25L; sprintf(b, "%.3Lf", v * 2); CHECK(strcmp(b, "2.500") == 0); }

    CHECK(sizeof(L"abc") == 8 && sizeof(wchar_t) == 2);
    CHECK(wcslen(L"abc") == 3 && L"abc"[2] == L'c' && L"abc"[3] == 0);
    CHECK(wcscmp(L"ab" "cd", L"abcd") == 0 && wcscmp("ab" L"cd", L"abcd") == 0);
    CHECK(sizeof(g_wide) == 8 && g_wide[1] == 0xe9 && g_wide[2] == 0x20ac && g_wide[3] == 0);
    CHECK(L'\u20ac' == 0x20ac && L'\xffff' == 0xffff && L'A' == 65);
    CHECK(L'é' == 0xe9 && L"€"[0] == 0x20ac && sizeof(L"€") == 4);
    CHECK(sizeof(L"😀") == 6 && L"😀"[0] == 0xd83d && L"😀"[1] == 0xde00);
    CHECK(wcscmp(g_ptrs[2], L"three") == 0 && wcscmp(g_tail, L"cdef") == 0);
    CHECK(wcscmp(g_rec.name, L"xyz") == 0 && g_rec.name[5] == 0 && g_rec.n == 7);
    { wchar_t l[] = L"local"; wchar_t big[10] = L"hi"; CHECK(sizeof(l) == 12 && wcscmp(l, L"local") == 0 && big[1] == 'i' && big[9] == 0); }
    { char s[] = "plain", t[8] = "ab"; CHECK(sizeof(s) == 6 && strcmp(s, "plain") == 0 && t[1] == 'b' && t[7] == 0); }

    CHECK(sizeof(g_braced) == 7 && strcmp(g_braced, "braced") == 0);
    CHECK(sizeof(g_wbraced) == 10 && wcscmp(g_wbraced, L"wide") == 0);
    { char l[] = {"local"}; char m[][3] = {"ab", {"cd"}}; CHECK(sizeof(l) == 6 && strcmp(l, "local") == 0 && sizeof(m) == 6 && m[1][1] == 'd'); }

    /* `?:` has the common type of both branches, also when the condition is a constant. */
    CHECK((1 ? -1 : 0u) > 0 && (0 ? 1u : -1) > 0 && g_cond == 0xffffffffll);
    CHECK(sizeof(1 ? 'a' : 1ll) == 8);
    { char b[60]; int five = 5; sprintf(b, "%lld %.1f", 1 ? five : 0ll, 1 ? five : 0.5); CHECK(strcmp(b, "5 5.0") == 0); }
    { unsigned three = 3; CHECK(three - 5 > 0); }

    { volatile int c = '\xff'; CHECK(c == -1 && '\377' < 0 && 'a' == 97); }
#if '\377' < 0
    CHECK(1);
#else
    CHECK(!"#if and C code disagree about signed char");
#endif

    CHECK(sizeof(struct N9) == 80 && sizeof(struct N10) == 88 && sizeof(struct N11) == 96 && sizeof(struct N20) == 168 && sizeof(struct NA) == 376);
    { struct NA n, m; memset(&n, 0, sizeof n); n.u.n.w = 5; n.two[1].b.w = 6; m = n; CHECK(m.u.n.w == 5 && m.two[1].b.w == 6 && ((char *)&m)[208 + 160] == 5); }

    /* A switch over a constant whose labels stand in an inner { }. */
    { int r = 0; switch (2) { case 1: r = 1; break; { case 2: r = 20; case 3: r++; } } CHECK(r == 21); }
    { int r = 0; switch (3) { case 1: { r = 1; break; case 3: r = 30; } break; default: r = 9; } CHECK(r == 30); }
    { int r = 0; switch (7) { case 1: switch (r) { case 7: r = 70; } break; default: r = 9; } CHECK(r == 9); }
    { int r = 0; switch (4) { case 0: while (r < 9) { r++; case 4: r += 3; } } CHECK(r == 11); }

    { unsigned s = 0x12345600u; unsigned char p = 0x55; CHECK(zero_fill(&s, &p) == 5085); }
    CHECK(no_braces(1) && bsum(bx1) == bsum(bx2) && bsum(bx1) == 1529);
    CHECK(sizeof bl2 / sizeof bl2[0] == 3 && bl2[1].a.x == 5 && bl2[1].b.y == 8 && bl2[2].a.x == 9 && bl2[2].b.x == 0);
    CHECK(sizeof bopen / sizeof bopen[0] == 3 && bopen[2][0] == 5 && bopen[2][1] == 0 && bm[0][2] == 3 && bm[1][1] == 5 && bm[1][2] == 0);

    CHECK(maybe1(0) == 0 && maybe1(1) == 1 && maybe2(0) == 50 && maybe2(1) == 10 && maybe3(0) == 6 && maybe3(1) == 5);
    CHECK(maybe4(0) == -1 && maybe4(1) == 12 && maybe5(0) == 2 && maybe5(1) == 1 && maybe6(0) == 0 && maybe6(1) == 1 && maybe6(9) == 0);
    CHECK(maybe7(0) == 1 && maybe7(1) == 0 && maybe8(0) == 0 && maybe8(1) == 7 && maybe9(0) == 0 && maybe9(1) == 11);

    CHECK(case_unsigned(0xFFFFFFFFu) == 5 && case_unsigned(7) == 7 && case_unsigned(0) == 6);
    CHECK(case_ranges(-2, -5, 0x8000000000000000ull) == 111 && case_ranges(-1, 6, 1) == 222 && case_ranges(999, 100, 2) == 33);
    CHECK(case_ranges(1000, -4, 0x9000000000000000ull) == 140 && case_ranges(-21, 99, 0x9000000000000001ull) == 40 && case_ranges(0, 2000000001, 0x6FFFFFFFFFFFFFFFull) == 43);
    { int r = 0; switch (0xFFFFFFFFu) { case -1: r = 5; break; default: r = 6; } CHECK(r == 5); }

    { int r = setjmp(jb); if (r == 0) { jump_out(5); CHECK(0); } else CHECK(r == 42); }

    if (!failed) puts("all language checks passed");
    return failed;
}
