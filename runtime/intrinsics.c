/* MSVC compiler intrinsics whose definitions Microsoft's libraries do not export.
   C++ front-generated code may call them as ordinary functions. */

typedef unsigned long long u64;

/* High 64 bits of the unsigned 64x64-bit product, matching MSVC's __umulh. */
u64 __umulh(u64 a, u64 b) {
    u64 a_lo = a & 0xffffffffULL, a_hi = a >> 32;
    u64 b_lo = b & 0xffffffffULL, b_hi = b >> 32;
    u64 p_lo = a_lo * b_lo;
    u64 p_cross1 = a_lo * b_hi;
    u64 p_cross2 = a_hi * b_lo;
    u64 p_hi = a_hi * b_hi;
    u64 mid = (p_lo >> 32) + (p_cross1 & 0xffffffffULL) + (p_cross2 & 0xffffffffULL);
    return p_hi + (p_cross1 >> 32) + (p_cross2 >> 32) + (mid >> 32);
}

/* Break into the debugger: the same INT3 instruction MSVC emits for __debugbreak. */
void __debugbreak(void) {
    __asm__ __volatile__("int3");
}
