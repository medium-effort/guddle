// Windows ABI layouts: #pragma pack, alignas / __declspec(align), __declspec(uuid) and __uuidof.
extern "C" int printf(const char*, ...);
typedef struct _GUID { unsigned long Data1; unsigned short Data2; unsigned short Data3; unsigned char Data4[8]; } GUID;
#pragma pack(push, 1)
struct P1 { char c; int i; double d; };
struct PP { char c; short s; int i; long long l; };
#pragma pack(pop)
#pragma pack(push, 2)
struct P2 { char c; double d; };
#pragma pack(pop)
#pragma pack(push)
#pragma pack(1)
struct P3 { char c; int i; };
#pragma pack(pop)
struct A { char c; alignas(16) int i; };
struct B { char c; alignas(4) int i; };
struct __declspec(align(32)) D { char c; int i; };
struct E { char c; __declspec(align(16)) int i; };
struct alignas(16) EmptyAl { };
struct M { char c; alignas(16) int i; };
#pragma pack(push, 1)
struct G { char c; alignas(16) int i; };
struct __declspec(align(32)) H { char c; int i; };
struct PM { char x; M m; };
#pragma pack(pop)
template <class T> struct TA { char c; alignas(T) char x[sizeof(T)]; };
template <int N> struct TN { char c; alignas(N) char x; };
union U { char c; alignas(16) int i; };
struct __declspec(uuid("6924ea0c-c3cd-4826-b10a-f64f4ed927c1")) IFoo { int a; };
struct __declspec(uuid("00000001-0000-0000-C000-000000000046")) IClassFactory;
struct IClassFactory { int v; };
template <class T> static unsigned long uuid_data1(const T& x) { return __uuidof(x).Data1; }
template <class T> static unsigned long uuid_type() { return __uuidof(T).Data1; }
int main() {
    printf("P1=%d/%d oi=%d od=%d\n", (int)sizeof(P1), (int)alignof(P1), (int)__builtin_offsetof(P1, i), (int)__builtin_offsetof(P1, d));
    printf("PP=%d/%d os=%d oi=%d ol=%d\n", (int)sizeof(PP), (int)alignof(PP), (int)__builtin_offsetof(PP, s), (int)__builtin_offsetof(PP, i), (int)__builtin_offsetof(PP, l));
    printf("P2=%d/%d od=%d P3=%d/%d oi=%d\n", (int)sizeof(P2), (int)alignof(P2), (int)__builtin_offsetof(P2, d), (int)sizeof(P3), (int)alignof(P3), (int)__builtin_offsetof(P3, i));
    printf("A=%d/%d oi=%d B=%d/%d oi=%d\n", (int)sizeof(A), (int)alignof(A), (int)__builtin_offsetof(A, i), (int)sizeof(B), (int)alignof(B), (int)__builtin_offsetof(B, i));
    printf("D=%d/%d oi=%d E=%d/%d oi=%d Empty=%d/%d\n", (int)sizeof(D), (int)alignof(D), (int)__builtin_offsetof(D, i), (int)sizeof(E), (int)alignof(E), (int)__builtin_offsetof(E, i), (int)sizeof(EmptyAl), (int)alignof(EmptyAl));
    printf("G=%d/%d oi=%d H=%d/%d oi=%d PM=%d/%d om=%d\n", (int)sizeof(G), (int)alignof(G), (int)__builtin_offsetof(G, i), (int)sizeof(H), (int)alignof(H), (int)__builtin_offsetof(H, i), (int)sizeof(PM), (int)alignof(PM), (int)__builtin_offsetof(PM, m));
    printf("TA=%d/%d TN=%d/%d U=%d/%d\n", (int)sizeof(TA<double>), (int)alignof(TA<double>), (int)sizeof(TN<8>), (int)alignof(TN<8>), (int)sizeof(U), (int)alignof(U));
    P1 p1{}; p1.c = 1; p1.i = 0x11223344; unsigned char* b1 = reinterpret_cast<unsigned char*>(&p1);
    A aobj{}; aobj.c = 2; aobj.i = 0x11223344; unsigned char* ba = reinterpret_cast<unsigned char*>(&aobj);
    printf("bytes P1=%02X%02X%02X%02X%02X A=%02X%02X%02X%02X%02X\n",
        b1[0], b1[1], b1[2], b1[3], b1[4], ba[0], ba[16], ba[17], ba[18], ba[19]);
    GUID g = __uuidof(IFoo); const GUID& r = __uuidof(IFoo); IFoo f; IFoo* fp = &f;
    auto a = __uuidof(f); auto b = __uuidof(fp); auto c = __uuidof(IClassFactory); auto d = __uuidof(*fp);
    printf("IFoo=%08lX-%04X-%04X-%02X%02X-%02X%02X%02X%02X%02X%02X\n", g.Data1, g.Data2, g.Data3, g.Data4[0], g.Data4[1], g.Data4[2], g.Data4[3], g.Data4[4], g.Data4[5], g.Data4[6], g.Data4[7]);
    printf("ref=%08lX:%08lX:%08lX sz=%d %d %d %d\n", r.Data1, a.Data1, b.Data1, (int)sizeof(__uuidof(IFoo)), (int)sizeof(c), (int)uuid_data1(f), (int)uuid_type<IFoo>());
    printf("deref=%08lX type=%08lX\n", d.Data1, b.Data1);
    printf("IClassFactory=%08lX-%04X-%04X-%02X%02X\n", c.Data1, c.Data2, c.Data3, c.Data4[0], c.Data4[1]);
    return 0;
}
