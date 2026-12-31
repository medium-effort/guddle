/* MSVC's __fastfail intrinsic, which its STL calls when a safety check fails: Windows ends the program at once. */
void __fastfail(unsigned int code) {
    __asm__ __volatile__(".byte 0xcd, 0x29" : : "c"(code)); /* int 0x29 */
    for (;;) { }
}
