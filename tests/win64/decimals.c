/* Sums with decimals in tables and other places the compiler calculates itself. Each value must be the same as the one a
   function calculates, and a few are compared with the bits that Microsoft's compiler gives. */
#include <math.h>
#include <stdio.h>
#include <string.h>

typedef float real;
enum { SEVEN = 7 };

#define VALUES(X) \
    X(0.5 * 0.8) X(0.25 * 0.8) X(1.0) X(0.1 + 0.2) X(1.0 / 3) X(1 / 3.0) X(2.0 - 0.7) X(-0.3) X(-(0.5 * 0.3)) X((0.1 + 0.2) * 3) \
    X(1 / 3) X(7 / 2 * 1.5) X(1.5 * 7 / 2) X((float)0.1) X((float)0.1 * 3) X(0.1f) X(0.1f * 0.8f) X(0.1f * 0.8) X(1.0f / 3.0f) \
    X((int)3.9) X((int)3.9 * 0.5) X((int)(3.9 * 2)) X(3.14159265358979323846 / 180) X(1e300 * 10) X(1 ? 0.1 : 0.2) X(0 ? 0.1 : 2) \
    X(0.1 < 0.2) X((0.1 < 0.2) * 0.3) X(!0.5) X(0.5 && 0.2) X(1u * 0.1) X(-1u * 1.0) X(5000000000 * 0.1) X('a' * 0.1) \
    X(sizeof(int) * 0.1) X(SEVEN * 0.1) X((real)SEVEN / 3) X(100 / 3 * 0.1) X(-5 / 2 * 1.0) X((unsigned char)44.4 * 0.1) \
    X((float)16777217 * 1.0) X(16777217 * 1.0f) X((1 ? 1 : 2.0) / 2) X((0 ? 1.5f : 1) / 3) X(0.3f == 0.3) X(18446744073709551615ull * 1.0) \
    X(-0.0) X(-(-0.5)) X(((0.5))) X(0x1p-3 + .5) X(1.5 > 1 ? 2.5 : 1)

#define AS_ITEM(e) e,
#define AS_TEXT(e) #e,
#define X8(e) e, e, e, e, e, e, e, e

static const char *const text[] = { VALUES(AS_TEXT) };
double doubles[] = { VALUES(AS_ITEM) };
float floats[] = { VALUES(AS_ITEM) };
double long_table[] = { X8(0.5 * 0.8), X8(7 / 2 * 1.5), X8((float)0.1), X8(-(0.1f * 0.8f)), X8(0.25 * SEVEN), X8(2) };
struct { int a; float f; double d; struct { float x[2]; } in; } mixed = { 1.9 * 2, 0.5 * 0.8, 0.25 * 0.8, { { 0.1 * 0.1, 1.0 / 7 } } };
double limits[] = { INFINITY, -INFINITY, HUGE_VAL, HUGE_VALF, 1 / HUGE_VAL }, not_a_number = NAN;
enum { TWENTY_NINE = (int)(0.29 * 100), YES = 0.1 + 0.2 > 0.3 };
int ten[(int)(2.5 * 4)];

static int failed;

static void same(const char *where, const char *what, double got, double want) {
    if (memcmp(&got, &want, sizeof got) == 0) return;
    printf("%s, %s: %.17g instead of %.17g\n", where, what, got, want);
    failed = 1;
}

static void bits(const char *what, double got, unsigned long long want) {
    double d;
    memcpy(&d, &want, sizeof d);
    same("bits", what, got, d);
}

int main(void) {
    static double inner[] = { VALUES(AS_ITEM) };
    static float inner_floats[] = { VALUES(AS_ITEM) };
    double local[] = { VALUES(AS_ITEM) };
    double row[] = { 0.5 * 0.8, 7 / 2 * 1.5, (float)0.1, -(0.1f * 0.8f), 0.25 * SEVEN, 2 };
    int i, picked = 0;
    for (i = 0; i < (int)(sizeof local / sizeof *local); i++) {
        same("global double", text[i], doubles[i], local[i]);
        same("global float", text[i], floats[i], (float)local[i]);
        same("static double", text[i], inner[i], local[i]);
        same("static float", text[i], inner_floats[i], (float)local[i]);
    }
    for (i = 0; i < 48; i++) same("long table", "", long_table[i], row[i / 8]);
    bits("0.5 * 0.8", doubles[0], 0x3fd999999999999a);
    bits("0.1 + 0.2", doubles[3], 0x3fd3333333333334);
    bits("7 / 2 * 1.5", doubles[11], 0x4012000000000000);
    bits("0.1f * 0.8f", doubles[16], 0x3fb47ae160000000);
    bits("0.1f * 0.8", doubles[17], 0x3fb47ae14ccccccd);
    same("struct", "f", mixed.f, (float)(0.5 * 0.8));
    same("struct", "d", mixed.d, 0.25 * 0.8);
    same("struct", "x", mixed.in.x[1], (float)(1.0 / 7));
    same("struct", "a", mixed.a, 3);
    same("limits", "", (limits[0] > 1e308) + (limits[1] < -1e308) * 2 + (limits[2] > 1e308) * 4 + (limits[3] > 1e308) * 8 + (limits[4] == 0) * 16, 31);
    same("limits", "NAN", not_a_number != not_a_number, 1);
    switch (14) { case (int)(3.5 * 4): picked = 1; }
    same("integers", "", TWENTY_NINE * 1000 + YES * 100 + (int)(sizeof ten / sizeof *ten) + picked, 28111);
    printf(failed ? "decimals: FAILED\n" : "decimals: ok\n");
    return failed;
}
