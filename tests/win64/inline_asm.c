/* Regression tests for inline-asm branch labels, Win64 RSI/RDI preservation,
   in-process CMOVcc and .ifc/.ifnc assembly, and MSVC runtime intrinsics. */
#include <stdio.h>

typedef unsigned long long u64;

extern u64 __umulh(u64 a, u64 b);

static int failed = 0;

#define CHECK(c) do { if (!(c)) { printf("line %d: %s\n", __LINE__, #c); failed = 1; } } while (0)

static __declspec(noinline) int asm_with_branch(int n) {
    int sum = 0;
    for (int i = 0; i < n; i++) {
        int tmp = i;
        if (i & 1) {
            __asm__ __volatile__("addl $1, %0" : "+r"(tmp));
            sum += tmp;
        } else {
            sum += i * 2;
        }
    }
    return sum;
}

static __declspec(noinline) u64 clobber_rsi_rdi(u64 a, u64 b) {
    u64 out;
    __asm__ __volatile__(
        "movabsq $0x1122334455667788, %%rsi\n\t"
        "movabsq $0x8877665544332211, %%rdi\n\t"
        "movq %1, %0\n\t"
        "xorq %2, %0\n\t"
        : "=&r"(out)
        : "r"(a), "r"(b)
        : "rsi", "rdi"
    );
    return out;
}

static __declspec(noinline) int check_win64_rsi_rdi(void) {
    volatile u64 rsi_before = 0, rdi_before = 0;
    volatile u64 rsi_after = 0, rdi_after = 0;
    __asm__ __volatile__("movq %%rsi, %0\n\tmovq %%rdi, %1"
                         : "=m"(rsi_before), "=m"(rdi_before));
    u64 r = clobber_rsi_rdi(0x0f0f0f0f0f0f0f0fULL, 0x00ff00ff00ff00ffULL);
    __asm__ __volatile__("movq %%rsi, %0\n\tmovq %%rdi, %1"
                         : "=m"(rsi_after), "=m"(rdi_after));
    return r == 0x0ff00ff00ff00ff0ULL &&
           rsi_before == rsi_after &&
           rdi_before == rdi_after;
}

static __declspec(noinline) int cmov32_max(int a, int b) {
    int res = a;
    __asm__(
        "cmpl %2, %1\n\t"
        "cmovl %2, %0\n\t"
        : "+r"(res)
        : "r"(a), "r"(b)
        : "cc"
    );
    return res;
}

static __declspec(noinline) u64 cmov64_select(int cond, u64 a, u64 b) {
    u64 res = b;
    __asm__(
        "testl %1, %1\n\t"
        "cmovneq %2, %0\n\t"
        : "+r"(res)
        : "r"(cond), "r"(a)
        : "cc"
    );
    return res;
}

static __declspec(noinline) int asm_ifc_ifnc(int x) {
    int out = x;
    __asm__(
        ".ifc foo, foo\n\t"
        "addl $10, %0\n\t"
        ".else\n\t"
        "addl $100, %0\n\t"
        ".endif\n\t"
        ".ifnc bar, baz\n\t"
        "addl $3, %0\n\t"
        ".endif\n\t"
        ".ifc alpha, beta\n\t"
        "addl $1000, %0\n\t"
        ".else\n\t"
        "addl $2, %0\n\t"
        ".endif\n\t"
        ".ifnc same, same\n\t"
        "addl $10000, %0\n\t"
        ".endif\n\t"
        : "+r"(out)
    );
    return out;
}

int main(void) {
    /* i=0:0, i=1:2, i=2:4, i=3:4, i=4:8, i=5:6 => 24 */
    CHECK(asm_with_branch(6) == 24);
    CHECK(check_win64_rsi_rdi());
    CHECK(cmov32_max(3, 9) == 9);
    CHECK(cmov32_max(12, -4) == 12);
    CHECK(cmov64_select(1, 0x123456789abcdef0ULL, 0xdeadbeefcafebabeULL) == 0x123456789abcdef0ULL);
    CHECK(cmov64_select(0, 0x123456789abcdef0ULL, 0xdeadbeefcafebabeULL) == 0xdeadbeefcafebabeULL);
    CHECK(asm_ifc_ifnc(5) == 20);
    CHECK(__umulh(0xffffffffffffffffULL, 0xffffffffffffffffULL) == 0xfffffffffffffffeULL);
    CHECK(__umulh(0x100000000ULL, 0x100000000ULL) == 1ULL);
    CHECK(__umulh(0x8000000000000000ULL, 4ULL) == 2ULL);

    if (failed) return 1;
    printf("inline_asm: ok\n");
    return 0;
}
