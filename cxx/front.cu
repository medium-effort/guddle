// C++ front end: turns C++ into C, on the GPU. See README.md.
#include "front/main.cuh"
#include "front/to_ir.cuh"
#ifndef __CUDA_ARCH__
int main(int ac, char** av) {
    Front f{}; std::vector<const char*> a; bool tokens = false, ir = false, ir_bundle = false; const char* bundle_path = nullptr;
    for (int i = 1; i < ac; i++) if (!strcmp(av[i], "--cpu")) f.m.cpu = true; else if (!strcmp(av[i], "--stack") && i + 1 < ac) f.stack = (u32)atoi(av[++i]); else if (!strcmp(av[i], "--order") && i + 1 < ac) f.m.order = atoi(av[++i]); else if (!strcmp(av[i], "--all")) f.show = ~0u; else if (!strcmp(av[i], "--export-all")) f.export_all = true; else if (!strcmp(av[i], "--tokens")) tokens = true; else if (!strcmp(av[i], "--ir")) ir = true; else if (!strcmp(av[i], "--ir-bundle") && i + 1 < ac) { ir_bundle = true; bundle_path = av[++i]; } else a.push_back(av[i]);
    if (a.empty()) { fprintf(stderr, "front [--cpu] [--all] [--export-all] in.cpp out.c     translates\nfront [--cpu] [--all] in.cpp           only checks the static_asserts\nfront [--cpu] --ir in.cpp             checks direct Node[] -> IrOp lowering (CPU prototype)\nfront [--cpu] --ir-bundle out.bin in.cpp  writes a direct IrOp bundle\n"); return 2; }
#ifdef __CUDACC__
    if (!f.m.cpu) CK(cudaDeviceSetLimit(cudaLimitStackSize, STACK));
#else
    f.m.cpu = true;
#endif
    if (!f.open(a[0])) return 2;
    const double t0 = now(); if (!f.tokens()) return 1; if (tokens) { printf("%u tokens, checksum %016llx\n", f.h.ntok, (unsigned long long)f.checksum()); return 0; }
    const double t1 = now(); if (!f.declarations()) return 1; f.ready(); const char* where = f.m.cpu ? "CPU" : "GPU";
    const double t2 = now();
    if (ir_bundle) {
        std::string c; if (!f.compile(c)) return 1;
        HostDbCopy hc; Db* hd = f.host_copy(hc);
        toir::ToIr lower; toir::JsonReport rep = lower.lower_all(hd);
        if (rep.functions_with_gap || rep.validation_errors) {
            fprintf(stderr, "ir-bundle: %u lowering gap(s), %u validation error(s)\n", rep.functions_with_gap, rep.validation_errors);
            return 1;
        }
        std::string b = toir::ToIr::to_bundle(rep);
        FILE* o = fopen(bundle_path, "wb"); if (!o) { fprintf(stderr, "cannot write %s\n", bundle_path); return 2; }
        const size_t wrote = fwrite(b.data(), 1, b.size(), o);
        const int closed = fclose(o);
        if (wrote != b.size() || closed != 0) { fprintf(stderr, "cannot write %s\n", bundle_path); return 2; }
        return 0;
    }
    if (ir) {
        std::string c; if (!f.compile(c)) return 1;
        HostDbCopy hc; Db* hd = f.host_copy(hc);
        toir::ToIr lower; std::string report = toir::ToIr::to_json(lower.lower_all(hd));
        fwrite(report.data(), 1, report.size(), stdout); fputc('\n', stdout);
        return 0;
    }
    if (a.size() > 1) {
        std::string c; if (!f.compile(c)) return 1; const double t3 = now(); FILE* o = fopen(a[1], "wb"); if (!o) { fprintf(stderr, "cannot write %s\n", a[1]); return 2; } const size_t wrote = fwrite(c.data(), 1, c.size(), o); const int closed = fclose(o); if (wrote != c.size() || closed != 0) { fprintf(stderr, "cannot write %s\n", a[1]); return 2; }
        printf("%s: %u tokens, %u declarations, %u functions and variables, %u waves, %zu bytes of C | read %.1f ms, translated %.1f ms\n", where, f.h.ntok, f.items, f.functions, f.waves, c.size(), t2 - t0, t3 - t2); return 0;
    }
    u32 k[16] = {}; for (const Ent& e : f.m.read(f.h.ent, f.count(C_ENT))) k[e.kind]++;
    printf("%s: %u tokens in %.1f ms, %u declarations in %.2f ms | classes %u specializations %u enums %u typedefs %u functions %u variables %u | %u entities %u template parameters %u parameters\n", where,
        f.h.ntok, t1 - t0, f.items, t2 - t1, k[E_CLASS], k[E_SPEC], k[E_ENUM], k[E_TYPEDEF], k[E_FUNC], k[E_VAR] + k[E_VARSPEC], f.count(C_ENT), f.count(C_TPAR), f.count(C_PAR));
    const double t3 = now(); u32 good, wrong, open; const bool fine = f.asserts(good, wrong, open);
    printf("%u static_asserts hold, %u fail, %u not understood, in %.1f ms | %u types, %u waves\n", good, wrong, open, now() - t3, f.count(C_TYPE), f.waves);
    return !fine;
}
#endif // !__CUDA_ARCH__
