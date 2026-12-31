/* MSVC STL's __fastfail intrinsic target. Programs never normally call it; a link must succeed. */
void __fastfail(unsigned int code) {
    (void)code;
    for (;;) { }
}
