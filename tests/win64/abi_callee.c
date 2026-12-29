#include "abi.h"
int shared_counter = 5;
const char *shared_text = "shared";
int shared_array[4] = {1, 2, 3, 4};
long long ints(char a, short b, int c, long d, long long e, unsigned char f, unsigned g) { return a + b * 3LL + c * 5LL + d * 7LL + e * 11 + f * 13LL + g * 17LL; }
double floats(float a, double b, float c, double d, float e, double f) { return a + b * 2 + c * 3 + d * 5 + e * 7 + f * 11; }
double mixed(int a, double b, long long c, float d, int e, double f, unsigned short g) { return a + b * 2 + c * 3 + d * 4 + e * 5 + f * 6 + g * 7; }
int structs(struct S1 a, struct S2 b, struct S3 c, struct S4 d, struct S8 e, struct D8 f, struct S12 g, struct S16 h, int last) {
    return a.a + b.a * 2 + (c.a + c.b * 2 + c.c * 3) * 3 + (int)(d.f * 4) + (e.a - e.b) * 5 + (int)(f.d * 6) + (g.a + g.b + g.c) * 7 + (int)h.a * 8 + (int)(h.b * 9) + last;
}
struct S1 r1(int x) { struct S1 s; s.a = (char)(x + 1); return s; }
struct S3 r3(int x) { struct S3 s; s.a = (char)x; s.b = (char)(x + 1); s.c = (char)(x + 2); return s; }
struct S4 r4(int x) { struct S4 s; s.f = x * 0.5f; return s; }
struct S8 r8(int x) { struct S8 s; s.a = x; s.b = -x; return s; }
struct D8 rd8(int x) { struct D8 s; s.d = x / 4.0; return s; }
struct S12 r12(int x, int y) { struct S12 s; s.a = x; s.b = y; s.c = x * y; return s; }
struct S16 r16(int x, double y) { struct S16 s; s.a = x * 10000000000LL; s.b = y; return s; }
struct S40 r40(int x, int a, int b, int c, int d) { struct S40 s; int i; for (i = 0; i < 10; i++) s.v[i] = x * i + a + b * 2 + c * 3 + d * 4; return s; }
int vsum(int n, va_list ap) { int s = 0, i; for (i = 0; i < n; i++) s += va_arg(ap, int); return s; }
int sum_ints(int n, ...) { va_list ap, cp; int a, b; va_start(ap, n); va_copy(cp, ap); a = vsum(n, ap); b = vsum(n, cp); va_end(cp); va_end(ap); return a == b ? a : -1; }
double sum_mixed(const char *fmt, ...) {
    va_list ap; double s = 0; va_start(ap, fmt);
    for (; *fmt; fmt++) {
        if (*fmt == 'i') s += va_arg(ap, int);
        else if (*fmt == 'l') s += (double)va_arg(ap, long long);
        else if (*fmt == 'd') s += va_arg(ap, double);
        else if (*fmt == 's') { const char *t = va_arg(ap, const char *); while (*t) s += *t++; }
    }
    va_end(ap); return s;
}
struct S8 va_structs(int n, ...) {
    va_list ap; struct S8 t = {0, 0}; int i; va_start(ap, n);
    for (i = 0; i < n; i++) { struct S8 a = va_arg(ap, struct S8); struct S12 b = va_arg(ap, struct S12); t.a += a.a + b.a; t.b += a.b + b.b * b.c; }
    va_end(ap); return t;
}
long long callback(cb6 f, int x) { return f(x, x * 10000000000LL, x * 0.5, x * 0.25f, x + 1, x + 2) + 1; }
void sort_ints(int *v, int n, cmp_fn c) { int i, j; for (i = 1; i < n; i++) for (j = i; j > 0 && c(&v[j - 1], &v[j]) > 0; j--) { int t = v[j]; v[j] = v[j - 1]; v[j - 1] = t; } }
int big_frame(int x) { char buf[300000]; int i, s = 0; for (i = 0; i < 300000; i += 1000) buf[i] = (char)(x + i / 1000); for (i = 0; i < 300000; i += 1000) s += buf[i]; return s; }
int changes_copy(struct S40 s) { int i; for (i = 0; i < 10; i++) s.v[i] *= 2; return s.v[9]; }
int keeps_registers(int a, int b, int c, int d, int e, int f) { int i, t = 0; for (i = 0; i < 9; i++) { t += a * i + b; a ^= c; b += d; c -= e; d ^= f; e += i; } shared_counter++; return t; }
signed char small_ret(int x) { return (signed char)x; }
unsigned short small_uret(int x) { return (unsigned short)x; }
float fret(float x) { return x * 1.5f; }
