// Shared by abi_caller.c and abi_callee.c. Each file is built with gpu2exe and with MSVC, and all
// four combinations are linked, so any disagreement about the calling convention shows up.
#include <stdarg.h>
struct S1 { char a; };
struct S2 { short a; };
struct S3 { char a, b, c; };
struct S4 { float f; };
struct S8 { int a, b; };
struct D8 { double d; };
struct S12 { int a, b, c; };
struct S16 { long long a; double b; };
struct S40 { int v[10]; };
typedef int (*cmp_fn)(const void *, const void *);
typedef long long (*cb6)(int, long long, double, float, int, long long);
long long ints(char a, short b, int c, long d, long long e, unsigned char f, unsigned g);
double floats(float a, double b, float c, double d, float e, double f);
double mixed(int a, double b, long long c, float d, int e, double f, unsigned short g);
int structs(struct S1 a, struct S2 b, struct S3 c, struct S4 d, struct S8 e, struct D8 f, struct S12 g, struct S16 h, int last);
struct S1 r1(int x); struct S3 r3(int x); struct S4 r4(int x); struct S8 r8(int x);
struct D8 rd8(int x); struct S12 r12(int x, int y); struct S16 r16(int x, double y); struct S40 r40(int x, int a, int b, int c, int d);
int sum_ints(int n, ...);
double sum_mixed(const char *fmt, ...);
int vsum(int n, va_list ap);
struct S8 va_structs(int n, ...);
long long callback(cb6 f, int x);
void sort_ints(int *v, int n, cmp_fn c);
int big_frame(int x);
int changes_copy(struct S40 s);
int keeps_registers(int a, int b, int c, int d, int e, int f);
signed char small_ret(int x); unsigned short small_uret(int x); float fret(float x);
extern int shared_counter; extern const char *shared_text; extern int shared_array[4];
