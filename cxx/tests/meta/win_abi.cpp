typedef struct _GUID { unsigned long Data1; unsigned short Data2; unsigned short Data3; unsigned char Data4[8]; } GUID;
#pragma pack(push, 1)
struct P1 { char c; int i; double d; };
#pragma pack(pop)
static_assert(sizeof(P1) == 13 && alignof(P1) == 1 && __builtin_offsetof(P1, i) == 1 && __builtin_offsetof(P1, d) == 5);
#pragma pack(push, 2)
struct P2 { char c; double d; };
#pragma pack(pop)
static_assert(sizeof(P2) == 10 && alignof(P2) == 2 && __builtin_offsetof(P2, d) == 2);
#pragma pack(4)
struct P4 { char c; double d; };
#pragma pack()
static_assert(sizeof(P4) == 12 && alignof(P4) == 4 && __builtin_offsetof(P4, d) == 4);
#pragma pack(push)
#pragma pack(1)
struct P3 { char c; int i; };
#pragma pack(pop)
static_assert(sizeof(P3) == 5 && alignof(P3) == 1 && __builtin_offsetof(P3, i) == 1);
struct A { char c; alignas(16) int i; };
static_assert(sizeof(A) == 32 && alignof(A) == 16 && __builtin_offsetof(A, i) == 16);
struct B { char c; alignas(4) int i; };
static_assert(sizeof(B) == 8 && alignof(B) == 4 && __builtin_offsetof(B, i) == 4);
struct F { char c; alignas(16) char x; };
static_assert(sizeof(F) == 32 && alignof(F) == 16 && __builtin_offsetof(F, x) == 16);
struct __declspec(align(32)) D { char c; int i; };
static_assert(sizeof(D) == 32 && alignof(D) == 32 && __builtin_offsetof(D, i) == 4);
struct E { char c; __declspec(align(16)) int i; };
static_assert(sizeof(E) == 32 && alignof(E) == 16 && __builtin_offsetof(E, i) == 16);
struct alignas(16) EmptyAl { };
static_assert(sizeof(EmptyAl) == 16 && alignof(EmptyAl) == 16);
struct alignas(2 * sizeof(void*)) AtomicLike { char c; };
static_assert(sizeof(AtomicLike) == 16 && alignof(AtomicLike) == 16);
union U { char c; alignas(16) int i; };
static_assert(sizeof(U) == 16 && alignof(U) == 16);
#pragma pack(push, 1)
struct G { char c; alignas(16) int i; };
struct __declspec(align(32)) H { char c; int i; };
#pragma pack(pop)
static_assert(sizeof(G) == 32 && alignof(G) == 16 && __builtin_offsetof(G, i) == 16);
static_assert(sizeof(H) == 32 && alignof(H) == 32 && __builtin_offsetof(H, i) == 1);
struct M { char c; alignas(16) int i; };
#pragma pack(push, 1)
struct PM { char x; M m; };
#pragma pack(pop)
static_assert(sizeof(PM) == 48 && alignof(PM) == 16 && __builtin_offsetof(PM, m) == 16);
template <class T> struct TA { char c; alignas(T) char x[sizeof(T)]; };
static_assert(sizeof(TA<double>) == 16 && alignof(TA<double>) == 8 && __builtin_offsetof(TA<double>, x) == 8);
template <int N> struct TN { char c; alignas(N) char x; };
static_assert(sizeof(TN<8>) == 16 && alignof(TN<8>) == 8 && __builtin_offsetof(TN<8>, x) == 8);
struct __declspec(uuid("6924ea0c-c3cd-4826-b10a-f64f4ed927c1")) IFoo { int a; };
struct __declspec(uuid("00000001-0000-0000-C000-000000000046")) IClassFactory;
struct IClassFactory { int v; };
static_assert(sizeof(__uuidof(IFoo)) == 16 && alignof(__uuidof(IFoo)) == 4);
static_assert(sizeof(__uuidof(IClassFactory)) == 16);
int main() { return 0; }
