// ext_callconv_fnptr: calling conventions in function-pointer declarators
typedef void *(__cdecl *T_cdecl)(unsigned int);
typedef void *(__stdcall *T_stdcall)(unsigned int);
typedef void *(__fastcall *T_fastcall)(unsigned int);
typedef void *(__vectorcall *T_vectorcall)(unsigned int);

void foo() {
    void *(__cdecl *p_cdecl)(unsigned int) = nullptr;
    void *(__stdcall *p_stdcall)(unsigned int) = nullptr;
    void *(__fastcall *p_fastcall)(unsigned int) = nullptr;
    void *(__vectorcall *p_vectorcall)(unsigned int) = nullptr;

    static void *(__cdecl *s_cdecl)(unsigned int) = nullptr;
    (void)s_cdecl;

    struct S {
        void *(__cdecl *m_cdecl)(int);
        void *(__stdcall *m_stdcall)(int);
    } s;
    (void)s;

    void *(__cdecl **pp)(int) = nullptr;
    (void)pp;
    (void)p_cdecl; (void)p_stdcall; (void)p_fastcall; (void)p_vectorcall;
    (void)sizeof(T_cdecl); (void)sizeof(T_stdcall); (void)sizeof(T_fastcall); (void)sizeof(T_vectorcall);
}

int main() {
    foo();
    return 0;
}
