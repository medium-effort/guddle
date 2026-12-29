// C++ front end: turns C++ into C, on the GPU. See README.md.
#include "front/main.cuh"
int main(int ac, char** av) {
    Front f{}; std::vector<const char*> a;
    for (int i = 1; i < ac; i++) if (!strcmp(av[i], "--cpu")) f.m.cpu = true; else if (!strcmp(av[i], "--all")) f.show = ~0u; else a.push_back(av[i]);
    if (a.empty()) { fprintf(stderr, "front [--cpu] [--all] in.cpp\n"); return 2; }
#ifdef __CUDACC__
    if (!f.m.cpu) CK(cudaDeviceSetLimit(cudaLimitStackSize, STACK));
#else
    f.m.cpu = true;
#endif
    if (!f.open(a[0])) return 2;
    const double t0 = now(); if (!f.tokens()) return 1;
    const double t1 = now(); if (!f.declarations()) return 1;
    const double t2 = now(); u32 k[16] = {}; for (const Ent& e : f.m.read(f.h.ent, f.count(C_ENT))) k[e.kind]++;
    printf("%s: %u tokens in %.1f ms, %u declarations in %.2f ms | classes %u specializations %u enums %u typedefs %u functions %u variables %u | %u entities %u template parameters %u parameters\n", f.m.cpu ? "CPU" : "GPU",
        f.h.ntok, t1 - t0, f.items, t2 - t1, k[E_CLASS], k[E_SPEC], k[E_ENUM], k[E_TYPEDEF], k[E_FUNC], k[E_VAR] + k[E_VARSPEC], f.count(C_ENT), f.count(C_TPAR), f.count(C_PAR));
    const double t3 = now(); u32 good, wrong, open; const bool fine = f.asserts(good, wrong, open);
    printf("%u static_asserts hold, %u fail, %u not understood, in %.1f ms | %u types, %u waves\n", good, wrong, open, now() - t3, f.count(C_TYPE), f.waves);
    return !fine;
}
