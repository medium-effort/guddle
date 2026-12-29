/* Macro expansion that is easy to get wrong. Every case is compared as text, without its spaces. */
#include <stdio.h>
#include <string.h>

static int failed;
static void check(int line, const char *got, const char *want) {
    char a[400]; size_t n = 0;
    for (; *got; got++) if (*got != ' ') a[n++] = *got;
    a[n] = 0;
    if (strcmp(a, want)) { printf("FAILED line %d: %s instead of %s\n", line, a, want); failed = 1; }
}
#define STR_(...) #__VA_ARGS__
#define STR(...) STR_(__VA_ARGS__)
#define CHECK(want, ...) check(__LINE__, STR(__VA_ARGS__), want)

#define ID(x) x
#define TWO(a, b) a b
#define PART(x) (x)
#define WR(x) ID(x) ID(x)
#define DOSET(a, b) a = b
#define SET(a, b) DOSET(a, b)
#define CAT(a, b) a ## b
#define XCAT(a, b) CAT(a, b)

/* a macro that mentions itself is expanded only once, however often its text is read again */
#define SELF SELF + 1
#define foo (ctx->foo)
#define bar bar.x
#define log(x) wrap(log(x))
#define ping pong + 1
#define pong ping + 2

/* another name for a macro with parameters */
#define FN PART
#define FN2 FN
#define min MIN
#define MIN(a, b) ((a) < (b) ? (a) : (b))

/* examples from the C standard and other known cases */
#define f(a) a*g
#define g(a) f(a)
#define x3 3
#define F2(a) F2(x3 * (a))
#define z z[0]
#define h G2(~
#define G2 F2
#define m(a) a(w)
#define w 0,1
#define t(a) a
#define NIL(x) x
#define G_0(arg) NIL(G_1)(arg)
#define G_1(arg) NIL(arg)
#define EMPTY
#define LPAREN (
#define CALL(x) PART LPAREN x )

#undef foo
struct ctx { int foo; } the_ctx, *ctx = &the_ctx;
#define foo (ctx->foo)

int main(void) {
    int value = 0;
#define value value + 1
    CHECK("SELF+1", SELF);
    CHECK("SELF+1SELF+1", WR(SELF));
    CHECK("(SELF+1)", PART(SELF));
    CHECK("((SELF+1))", PART(PART(SELF)));
    CHECK("wrap(log(1))wrap(log(1))", WR(log(1)));
    CHECK("wrap(log(wrap(log(1))))", log(log(1)));
    CHECK("(ctx->foo)=1", SET(foo, 1));
    CHECK("(ctx->foo)=bar.x", SET(foo, bar));
    CHECK("(ctx->foo)=bar.x", SET(ID(foo), ID(ID(bar))));
    CHECK("(ctx->foo)=wrap(log((ctx->foo)))", SET(foo, log(foo)));
    CHECK("ping+2+1=pong+1+2", SET(ping, pong));
    CHECK("ping+2+1ping+2+1", WR(ping));
    CHECK("((9))", FN(FN(9)));
    CHECK("(((9)))", FN2(FN2(FN2(9))));
    CHECK("((9))((9))", WR(FN(FN(9))));
    CHECK("((1)<(((2)<(3)?(2):(3)))?(1):(((2)<(3)?(2):(3))))", min(1, min(2, 3)));
    CHECK("2*9*g", f(2)(9));
    CHECK("F2(3*(1))+F2(3*(F2(3*(2))))", F2(1) + F2(F2(2)));
    CHECK("z[0]", z);
    CHECK("z[0]+z[0]", ID(z) + ID(ID(z)));
    CHECK("42", G_0(42));
    CHECK("(5)", CALL(5));
    CHECK("(5)", ID(CALL(5)));
    CHECK("SELF+1(3)", ID(ID(SELF) ID(FN)(3)));
    CHECK("SELF+1", XCAT(SE, LF));
    foo = 5;
    SET(foo, foo + 1);
    if (foo != 6) { puts("FAILED: assignment through a macro that mentions itself"); failed = 1; }
    if ((WR(+ value)) != 2) { puts("FAILED: value counted too often"); failed = 1; }
#define A1 5
#define N(x) x
#if N(N(N(A1))) != 5 || FN(FN(FN(A1))) != 5 || PART(2 == SELF) || !PART(PART(1 == SELF)) || min(4, min(3, 7)) != 3
    puts("FAILED: #if"); failed = 1;
#endif
    if (!failed) puts("all macro checks passed");
    return failed;
}
