// C++ front end: turns C++ into C, on the GPU. See README.md.
#include "front/main.cuh"
#include "front/to_ir.cuh"
#include "front/pch.cuh"
#if !defined(__CUDACC__)
#include "front/resident.cuh"
#if defined(_WIN32)
#include "front/serve.cuh"
#endif
#endif
#ifndef __CUDA_ARCH__
static int run_front_main(Front& f, int ac, char** av, double entry_ms) {
    std::vector<const char*> a; bool tokens = false, ir = false, ir_bundle = false, cli_profile = false; const char* bundle_path = nullptr; const char* emit_pch_path = nullptr; const char* use_pch_path = nullptr;
    for (int i = 1; i < ac; i++) if (!strcmp(av[i], "--cpu")) f.m.cpu = true; else if (!strcmp(av[i], "--stack") && i + 1 < ac) f.stack = (u32)atoi(av[++i]); else if (!strcmp(av[i], "--order") && i + 1 < ac) f.m.order = atoi(av[++i]); else if (!strcmp(av[i], "--all")) f.show = ~0u; else if (!strcmp(av[i], "--export-all")) f.export_all = true; else if (!strcmp(av[i], "--tokens")) tokens = true; else if (!strcmp(av[i], "--ir")) ir = true; else if (!strcmp(av[i], "--front-profile")) cli_profile = true; else if (!strcmp(av[i], "--ir-bundle") && i + 1 < ac) { ir_bundle = true; bundle_path = av[++i]; } else if (!strcmp(av[i], "--emit-pch") && i + 1 < ac) { emit_pch_path = av[++i]; } else if (!strcmp(av[i], "--use-pch") && i + 1 < ac) { use_pch_path = av[++i]; } else a.push_back(av[i]);
    if (a.empty()) { fprintf(stderr, "front [--cpu] [--all] [--export-all] in.cpp out.c     translates\nfront [--cpu] [--all] in.cpp           only checks the static_asserts\nfront [--cpu] --ir in.cpp             checks direct Node[] -> IrOp lowering (CPU prototype)\nfront [--cpu] --ir-bundle out.bin in.cpp  writes a direct IrOp bundle\nfront [--cpu] --emit-pch out.pch prefix.i  writes a pre-indexed header snapshot\nfront [--cpu] --use-pch in.pch in.i out.c  translates using a pre-indexed header snapshot\n"); return 2; }
    if (emit_pch_path && use_pch_path) { fprintf(stderr, "front: --emit-pch and --use-pch cannot be combined\n"); return 2; }
    if (emit_pch_path && a.size() != 1) { fprintf(stderr, "front: --emit-pch expects one prefix input\n"); return 2; }
    f.prof.init(entry_ms, cli_profile);
    f.prof.mode = emit_pch_path ? "emit-pch" : use_pch_path ? (ir_bundle ? "pch-ir-bundle" : ir ? "pch-ir" : tokens ? "pch-tokens" : a.size() > 1 ? "pch-c" : "pch-assert") : (ir_bundle ? "ir-bundle" : ir ? "ir" : tokens ? "tokens" : a.size() > 1 ? "c" : "assert");
#ifdef __CUDACC__
    if (!f.m.cpu) CK(cudaDeviceSetLimit(cudaLimitStackSize, STACK));
#else
    f.m.cpu = true;
#endif
    if (emit_pch_path) {
        const double pt = f.prof.begin();
        const bool ok = pch_emit(f, emit_pch_path, a[0]);
        f.prof.end(pt, f.prof.pch_emit_ms);
        return ok ? 0 : 1;
    }
    f.prof.source_bytes = f.text.size();
    double t0 = now(), t1 = t0, t2 = t0;
    if (use_pch_path) {
        const double pt = f.prof.begin();
#if !defined(__CUDACC__)
        const bool pch_ok = f.resident_pch
                                ? pch_use_resident(f, *f.resident_pch, use_pch_path, a[0])
                                : pch_use(f, use_pch_path, a[0]);
#else
        const bool pch_ok = pch_use(f, use_pch_path, a[0]);
#endif
        f.prof.end(pt, f.prof.pch_use_ms);
        if (!pch_ok) return 1;
        f.prof.source_bytes = f.text.size();
        f.prof.token_count = f.h.ntok;
        f.prof.entity_count = f.count(C_ENT);
        f.prof.mark_after_pch();
        t1 = t2 = now();
        if (tokens) { printf("%u tokens, checksum %016llx\n", f.h.ntok, (unsigned long long)f.checksum()); return 0; }
    } else {
        double pt = f.prof.begin();
        const bool opened = f.open(a[0]);
        f.prof.end(pt, f.prof.open_ms);
        if (!opened) return 2;
        t0 = now();
        pt = f.prof.begin();
        const bool tokenized = f.tokens();
        f.prof.end(pt, f.prof.tokens_ms);
        if (!tokenized) return 1;
        f.prof.source_bytes = f.text.size();
        f.prof.token_count = f.h.ntok;
        if (tokens) { printf("%u tokens, checksum %016llx\n", f.h.ntok, (unsigned long long)f.checksum()); return 0; }
        t1 = now();
        pt = f.prof.begin();
        const bool declared = f.declarations();
        f.prof.end(pt, f.prof.declarations_ms);
        if (!declared) return 1;
        pt = f.prof.begin();
        f.ready();
        f.prof.end(pt, f.prof.ready_ms);
        f.prof.entity_count = f.count(C_ENT);
        t2 = now();
    }
    const char* where = f.m.cpu ? "CPU" : "GPU";
    if (ir_bundle) {
        std::string c;
        double pt = f.prof.begin();
        const bool compiled = f.compile(c, false);
        f.prof.end(pt, f.prof.compile_ms);
        if (!compiled) return 1;
        f.prof.mark_after_compile();
        HostDbCopy hc; pt = f.prof.begin(); Db* hd = f.host_copy(hc); f.prof.end(pt, f.prof.host_copy_ms);
        toir::ToIr lower; pt = f.prof.begin(); toir::JsonReport rep = lower.lower_all(hd); f.prof.end(pt, f.prof.lower_all_ms);
        if (rep.functions_with_gap || rep.validation_errors) {
            fprintf(stderr, "ir-bundle: %u lowering gap(s), %u validation error(s)\n", rep.functions_with_gap, rep.validation_errors);
            return 1;
        }
        pt = f.prof.begin(); std::string b = toir::ToIr::to_bundle(rep); f.prof.end(pt, f.prof.to_bundle_ms);
        pt = f.prof.begin();
        FILE* o = fopen(bundle_path, "wb");
        if (!o) { f.prof.end(pt, f.prof.write_bundle_ms); fprintf(stderr, "cannot write %s\n", bundle_path); return 2; }
        const size_t wrote = fwrite(b.data(), 1, b.size(), o);
        const int closed = fclose(o);
        f.prof.end(pt, f.prof.write_bundle_ms);
        if (wrote != b.size() || closed != 0) { fprintf(stderr, "cannot write %s\n", bundle_path); return 2; }
        return 0;
    }
    if (ir) {
        std::string c;
        double pt = f.prof.begin();
        const bool compiled = f.compile(c, false);
        f.prof.end(pt, f.prof.compile_ms);
        if (!compiled) return 1;
        f.prof.mark_after_compile();
        HostDbCopy hc; pt = f.prof.begin(); Db* hd = f.host_copy(hc); f.prof.end(pt, f.prof.host_copy_ms);
        toir::ToIr lower; pt = f.prof.begin(); toir::JsonReport rep = lower.lower_all(hd); f.prof.end(pt, f.prof.lower_all_ms);
        pt = f.prof.begin(); std::string report = toir::ToIr::to_json(rep); f.prof.end(pt, f.prof.to_json_ms);
        fwrite(report.data(), 1, report.size(), stdout); fputc('\n', stdout);
        return 0;
    }
    if (a.size() > 1) {
        std::string c;
        double pt = f.prof.begin();
        const bool compiled = f.compile(c);
        f.prof.end(pt, f.prof.compile_ms);
        if (!compiled) return 1;
        f.prof.mark_after_compile();
        const double t3 = now();
        pt = f.prof.begin();
        FILE* o = fopen(a[1], "wb");
        if (!o) { f.prof.end(pt, f.prof.write_c_ms); fprintf(stderr, "cannot write %s\n", a[1]); return 2; }
        const size_t wrote = fwrite(c.data(), 1, c.size(), o);
        const int closed = fclose(o);
        f.prof.end(pt, f.prof.write_c_ms);
        if (wrote != c.size() || closed != 0) { fprintf(stderr, "cannot write %s\n", a[1]); return 2; }
        printf("%s: %u tokens, %u declarations, %u functions and variables, %u waves, %zu bytes of C | read %.1f ms, translated %.1f ms\n", where, f.h.ntok, f.items, f.functions, f.waves, c.size(), t2 - t0, t3 - t2); return 0;
    }
    u32 k[16] = {}; for (const Ent& e : f.m.read(f.h.ent, f.count(C_ENT))) k[e.kind]++;
    printf("%s: %u tokens in %.1f ms, %u declarations in %.2f ms | classes %u specializations %u enums %u typedefs %u functions %u variables %u | %u entities %u template parameters %u parameters\n", where,
        f.h.ntok, t1 - t0, f.items, t2 - t1, k[E_CLASS], k[E_SPEC], k[E_ENUM], k[E_TYPEDEF], k[E_FUNC], k[E_VAR] + k[E_VARSPEC], f.count(C_ENT), f.count(C_TPAR), f.count(C_PAR));
    const double t3 = now(); u32 good, wrong, open_; const double pt = f.prof.begin(); const bool fine = f.asserts(good, wrong, open_);
    const double asserts_ms = now() - t3;
    f.prof.end(pt, f.prof.asserts_ms);
    printf("%u static_asserts hold, %u fail, %u not understood, in %.1f ms | %u types, %u waves\n", good, wrong, open_, asserts_ms, f.count(C_TYPE), f.waves);
    return !fine;
}
int main(int ac, char** av) {
    const double entry_ms = front_profile_clock_ms();
#if defined(_WIN32) && !defined(__CUDACC__)
    if (ac > 1 && !strcmp(av[1], "--front-worker")) {
        return run_front_worker_main(ac, av, entry_ms);
    }
#endif
    Front f{};
    const int rc = run_front_main(f, ac, av, entry_ms);
    f.prof.emit(rc);
    return rc;
}
#endif // !__CUDA_ARCH__
