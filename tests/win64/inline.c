// Small functions that take the place of their calls: results must not change.
#include <malloc.h>
#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>

typedef long long i64;
struct P { int x, y; };
struct B { i64 v[5]; };
static int failed;
#define CHECK(c) do { if (!(c)) { printf("line %d: %s\n", __LINE__, #c); failed = 1; } } while (0)

static int sq(int a) { return a * a; }
static int twice(int a) { a += a; return a; }                         // changes its own parameter
static int early(int a) { if (a < 0) return -1; if (a > 9) return 9; return a; }
static signed char low(int a) { return (signed char)a; }              // narrow result
static unsigned char ulow(int a) { return (unsigned char)a; }
static _Bool any(int a) { return a & 6; }
static double half(double d, int k) { if (k) return d * 0.5; return d; }
static float mixf(int a, float b, double c, i64 d) { return (float)(a + b * c - d); }
static struct P swap(struct P p) { struct P q; q.x = p.y; q.y = p.x; return q; }
static struct B big(i64 a) { struct B b = {{a, a + 1, a + 2, a + 3, a + 4}}; return b; }
static i64 sum(struct B b) { b.v[0]++; return b.v[0] + b.v[1] + b.v[4]; } // by value: the caller's must not change
static void add(int *p, int n) { *p += n; }
static int *same(int *p) { return p; }
static int five(int a, int b, int c, int d, int e) { return a - b + c - d + e; }
static int count(int n, ...) { va_list a; int i, s = 0; va_start(a, n); for (i = 0; i < n; i++) s += va_arg(a, int); va_end(a); return s; }
static int next(void) { static int k; return ++k; }                   // one k for all copies
static int loop(int n) { int s = 0; while (n > 0) { if (n == 3) { n--; continue; } s += n--; } return s; }
static int jump(int n) { int s = 0; again: s += n; if (--n > 0) goto again; return s; }
static int pick(int n) { switch (n) { case 0: return 5; case 1: return 7; case 2: return 1; case 3: return 0; case 4: return 8; default: return -n; } }
static int fact(int n) { return n < 2 ? 1 : n * fact(n - 1); }
static int odd(int n);
static int even(int n) { return n == 0 ? 1 : odd(n - 1); }
static int odd(int n) { return n == 0 ? 0 : even(n - 1); }
static int nested(int a) { return sq(twice(a)) + early(sq(a)); }
static int deep(int a) { return nested(a) + nested(a + 1); }
static void nothing(void) {}
static int room(int n) { char *p = (char *)_alloca(n); memset(p, 1, n); return p[n - 1] + p[0]; }
static jmp_buf env;
static int leave(int a) { if (a) longjmp(env, a); return 0; }
static int catcher(int a) { volatile int seen = 1; int r = setjmp(env); if (r) return r + seen; seen = 10; return leave(a); }
static int zeroed(void) { int a[4] = {0}; a[1]++; return a[0] + a[1] + a[2] + a[3]; }
__declspec(noinline) int visible(int a) { return a ^ 0x55; }          // also has to exist for other files
static int apply(int (*f)(int), int a) { return f(a); }

int main(void) {
    int i, s = 0, v = 3;
    struct P p = {1, 2};
    struct B b = big(10);
    CHECK(sq(3) + sq(sq(2)) * sq(-1) == 25);
    CHECK(twice(v) == 6 && v == 3);
    CHECK(early(-5) == -1 && early(5) == 5 && early(50) == 9);
    CHECK(low(200) == -56 && ulow(456) == 200 && any(8) == 0 && any(12) == 1);
    CHECK(half(3.0, 1) + half(3.0, 0) == 4.5);
    CHECK(mixf(1, 2.0f, 1.5, 3) == 1.0f);
    p = swap(p);
    CHECK(p.x == 2 && p.y == 1 && swap(swap(p)).x == 2);
    CHECK(sum(b) == 36 && b.v[0] == 10 && sum(big(1)) == 9);
    add(&v, 4); add(same(&v), v);
    CHECK(v == 14);
    CHECK(five(1, 2, 3, 4, sq(5)) == 23 && count(3, 1, sq(2), 3) == 8);
    CHECK(next() == 1 && next() == 2 && next() + next() == 7);
    for (i = 0; i < 6; i++) s += loop(i) * 3 + jump(i + 1) + pick(i) + zeroed();
    CHECK(s == 156);
    CHECK(fact(6) == 720 && even(10) == 1 && odd(7) == 1);
    CHECK(nested(2) == 20 && deep(2) == 65);
    nothing();
    CHECK(room(40) + room(5000) == 4);
    CHECK(catcher(5) == 15 && catcher(0) == 0);
    CHECK(apply(sq, 7) == 49 && apply(visible, 0) == 0x55 && visible(0x55) == 0);
    CHECK((sq(2) ? sq(3) : sq(4)) + (v > 100 && sq(1)) == 9);
    { int a[4] = {1, 2, 3, 4}; a[sq(1)] += sq(a[sq(1) + 1]); CHECK(a[1] == 11); }
    printf(failed ? "inline: FAILED\n" : "inline: ok\n");
    return failed;
}
