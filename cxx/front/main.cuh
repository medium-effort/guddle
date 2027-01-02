// Runs the parts in order, on the GPU or (--cpu) with the same code on the CPU.
#pragma once
#include "print.cuh"
#include "profile.cuh"
static constexpr u32 STACK = 32768; // bytes for each GPU thread
static constexpr u32 ROOMS = 4096, ROOM = 65536; // how many threads read expressions and functions at the same time, and what each may use besides its stack
#include <algorithm>
#include <chrono>
#include <new>
#include <string>
#include <typeinfo>
#include <unordered_map>
#include <vector>
#ifndef __CUDA_ARCH__
#include "arena.cuh"
struct ResidentPchCache;
#endif
#ifdef __CUDACC__
#include <thrust/copy.h>
#include <thrust/device_ptr.h>
#include <thrust/execution_policy.h>
#include <thrust/iterator/counting_iterator.h>
#include <thrust/scan.h>
#include <thrust/sort.h>
#define CK(x) do { cudaError_t e_ = (x); if (e_ != cudaSuccess) { fprintf(stderr, "CUDA error in %s, line %d: %s\n", __func__, __LINE__, cudaGetErrorString(e_)); fflush(stderr); _Exit(9); } } while (0)
template <class F> __global__ void k_run(F f, u32 from, u32 n) { const u32 i = from + blockIdx.x * blockDim.x + threadIdx.x; if (i < n) f(i); }
#endif

struct Machine { // memory and parallel loops on either processor
    bool cpu; int order = 0; // order in which the CPU runs the pieces: 1 is backwards, 2 is mixed. No order may change the result, since the GPU has none.
#ifndef __CUDA_ARCH__
    FrontArena* arena = nullptr; // resident worker: persistent chunked scratch, reset per request
#endif
    template <class T> T* alloc(size_t n, int fill = 0) const {
        void* p = nullptr; const size_t b = n * sizeof(T) + 16;
#ifdef __CUDACC__
        if (!cpu) { CK(cudaMalloc(&p, b)); CK(cudaMemset(p, fill, b)); return (T*)p; }
#endif
#ifndef __CUDA_ARCH__
        if (cpu && arena) {
            p = arena->alloc(b, fill == 0);
            if (!p) { fprintf(stderr, "out of memory\n"); fflush(stderr); throw std::bad_alloc(); }
            if (fill) memset(p, fill, b);
            return (T*)p;
        }
#endif
        p = fill ? malloc(b) : calloc(1, b); if (!p) { fprintf(stderr, "out of memory\n"); exit(9); } if (fill) memset(p, fill, b); return (T*)p;
    }
    // Append-only record arrays may skip zeroing in the resident arena when the
    // caller overwrites every field before reading. One-shot/GPU paths keep the
    // original zeroed allocation semantics.
    template <class T> T* alloc_uninit(size_t n) const {
#ifndef __CUDA_ARCH__
        if (cpu && arena) {
            const size_t b = n * sizeof(T) + 16;
            void* p = arena->alloc(b, false);
            if (!p) { fprintf(stderr, "out of memory\n"); fflush(stderr); throw std::bad_alloc(); }
            return (T*)p;
        }
#endif
        return alloc<T>(n, 0);
    }
    template <class T> void put(T* to, const T* from, size_t n) const {
#ifdef __CUDACC__
        if (!cpu) { CK(cudaMemcpy(to, from, n * sizeof(T), cudaMemcpyHostToDevice)); return; }
#endif
        memcpy(to, from, n * sizeof(T));
    }
    template <class T> void get(T* to, const T* from, size_t n) const {
#ifdef __CUDACC__
        if (!cpu) { CK(cudaMemcpy(to, from, n * sizeof(T), cudaMemcpyDeviceToHost)); return; }
#endif
        memcpy(to, from, n * sizeof(T));
    }
    template <class T> std::vector<T> read(const T* from, size_t n) const { std::vector<T> v(n); if (n) get(v.data(), from, n); return v; }
    // most: how many threads may run at the same time.
    // lockfree: the pass uses no Core::intern BUSY waits, so any number of lanes may share a warp.
    template <class F> void each(u32 n, F f, u32 most = ~31u, bool lockfree = false) const {
        if (!n) return;
#ifdef __CUDACC__
        if (!cpu) {
            // sm_61 and older lack Independent Thread Scheduling: passes that may wait on a
            // BUSY slot in Core::intern keep one thread per warp; lock-free passes can fill blocks.
            static int block = 0;
            if (!block) {
                int dev = 0, major = 0;
                cudaGetDevice(&dev);
                cudaDeviceGetAttribute(&major, cudaDevAttrComputeCapabilityMajor, dev);
                block = (major >= 7) ? 32 : 1;
            }
            const int use_block = lockfree ? 128 : block;
            for (u32 at = 0; at < n; at += most) {
                const u32 k = n - at < most ? n - at : most;
                k_run<<<(k + use_block - 1) / use_block, use_block>>>(f, at, at + k);
                const cudaError_t e = cudaDeviceSynchronize();
                if (e != cudaSuccess) { fprintf(stderr, "%s in %s, %u threads\n", cudaGetErrorString(e), typeid(F).name(), k); fflush(stderr); _Exit(9); }
                if (k < most) break;
            }
            return;
        }
#endif
        if (order == 1) { for (u32 i = n; i-- > 0;) f(i); return; }
        if (order == 2) { u32 k = 1; while (k < n) k *= 2; for (u32 i = 0, x = 0; i < k; i++, x = (x * 5 + 7) & (k - 1)) if (x < n) f(x); return; }
        for (u32 i = 0; i < n; i++) f(i);
    }
    u32 sum(u32* p, u32 n) const { // each value becomes the sum of those before it; returns the total
#ifdef __CUDACC__
        if (!cpu) { auto q = thrust::device_pointer_cast(p); thrust::exclusive_scan(thrust::device, q, q + n + 1, q); u32 t; get(&t, p + n, 1); return t; }
#endif
        u32 s = 0; for (u32 i = 0; i <= n; i++) { const u32 v = p[i]; p[i] = s; s += v; } return p[n];
    }
    void sort(u32* key, u32* val, u32 n) const { // by key; what has the same key stays in order
        if (!n) return;
#ifdef __CUDACC__
        if (!cpu) { auto k = thrust::device_pointer_cast(key); thrust::stable_sort_by_key(thrust::device, k, k + n, thrust::device_pointer_cast(val)); return; }
#endif
        std::vector<std::pair<u32, u32>> v(n); for (u32 i = 0; i < n; i++) v[i] = { key[i], val[i] }; std::stable_sort(v.begin(), v.end(), [](const std::pair<u32, u32>& a, const std::pair<u32, u32>& b) { return a.first < b.first; }); for (u32 i = 0; i < n; i++) { key[i] = v[i].first; val[i] = v[i].second; }
    }
    template <class P> u32 pick(u32 n, u32* out, P pred) const { // numbers below n for which pred holds, in order
#ifdef __CUDACC__
        if (!cpu) { auto c = thrust::make_counting_iterator<u32>(0); auto o = thrust::device_pointer_cast(out); return (u32)(thrust::copy_if(thrust::device, c, c + n, o, pred) - o); }
#endif
        u32 k = 0; for (u32 i = 0; i < n; i++) if (pred(i)) out[k++] = i; return k;
    }
};
static double now() { return std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now().time_since_epoch()).count(); }

struct LexJob { // one thread per piece of text
    Db* D; const u32 *which, *start; const LexState* in; LexState* out; u32* cnt; bool write;
    HD void operator()(u32 i) const { Lexer x; x.D = D; const u32 p = write ? i : which[i]; LexState o; const u32 n = x.piece(in[p], start[p + 1], o, cnt[p], write); if (!write) { cnt[p] = n; out[p] = o; } }
};
HD int bracket(const Tok& t) { return t.kind != T_P ? 0 : t.h == '(' || t.h == '{' || t.h == '[' ? 1 : t.h == ')' || t.h == '}' || t.h == ']' ? -1 : 0; }
struct DepthOf { Db* D; u32* depth; HD void operator()(u32 i) const { depth[i] = (u32)bracket(D->tok[i]); } };
struct IsBracket { Db* D; int b; HD bool operator()(u32 i) const { return bracket(D->tok[i]) == b; } };
struct KeyOf { const u32 *depth, *at; u32* key; u32 less; HD void operator()(u32 i) const { key[i] = depth[at[i]] - less; } };
struct PairUp { Db* D; const u32 *open, *shut; HD void operator()(u32 i) const { D->tok[open[i]].match = shut[i]; D->tok[shut[i]].match = open[i]; } };
struct Around { // the bracket around token i: the last one before it that is one level less deep. key, open: all of them, sorted by depth
    Db* D; const u32 *depth, *key, *open; u32 n;
    HD void operator()(u32 i) const { Tok& t = D->tok[i]; u32 d = depth[i] - (bracket(t) < 0); if (!d) return; d--; u32 a = 0, b = n; while (a < b) { const u32 m = (a + b) / 2; if (key[m] < d || (key[m] == d && open[m] < i)) a = m + 1; else b = m; } t.encl = open[a - 1]; }
};
struct Range { u32 body; Where w; }; // a namespace whose declarations must be read
struct StartTest { Db* D; const u32* range_of; u32 min; HD bool operator()(u32 i) const { Index x; x.D = D; return i >= min && range_of[x.tk(i).encl] && x.starts(i); } };
struct IndexJob { // reads one declaration
    Db* D; const u32* start; const u32* range_of; const Range* range; u32 n; u32* cnt; bool dry; u32 e0, t0, p0;
    HD void operator()(u32 i) const {
        Index x; x.init(D, dry); const u32 m = n + 1;
        if (!dry) { x.ne = e0 + cnt[i]; x.nt = t0 + cnt[m + i]; x.np = p0 + cnt[2 * m + i]; }
        const u32 e = x.tk(start[i]).encl, end = i + 1 < n && x.tk(start[i + 1]).encl == e ? start[i + 1] : e ? x.tk(e).match : D->ntok;
        Where w = range[range_of[e] - 1].w; u32 p = x.item(start[i], w);
        while (x.isp(p, ';')) p++;
        if (p != end) x.fail(p); // all threads together must read everything exactly once
        if (dry) { cnt[i] = x.ne; cnt[m + i] = x.nt; cnt[2 * m + i] = x.np; }
        if (x.bad) a_cas(D->cnt + C_ERR, 0, x.bad);
    }
};

struct LambdaTest { Db* D; u32 min; HD bool operator()(u32 i) const { Index x; x.D = D; return i >= min && (x.lambda_at(i) || x.local_at(i)); } };
struct LambdaJob { Db* D; const u32* at; u32 n; u32* cnt; bool dry; u32 e0, t0, p0; HD void operator()(u32 i) const {
    Index x; x.init(D, dry); const u32 m = n + 1; if (!dry) { x.ne = e0 + cnt[i]; x.nt = t0 + cnt[m + i]; x.np = p0 + cnt[2 * m + i]; }
    if (x.isp(at[i], '[')) x.lambda(at[i]); else x.local(at[i]); if (dry) { cnt[i] = x.ne; cnt[m + i] = x.nt; cnt[2 * m + i] = x.np; } if (x.bad) a_cas(D->cnt + C_ERR, 0, x.bad);
} };

struct Note { u32 state, tok, of, on; char msg[56]; }; // 0 not finished, 1 true, 2 false, 3 not understood
struct AssertJob { // one thread per static_assert
    Db* D; const u32* which; Note* out;
    HD void operator()(u32 i) const {
        Sema x; x.start(D, i); const Ent& e = x.en((i32)which[i]); u32 p = e.init; Scope s{ -1, 0, 0, e.ns }; Note& n = out[i];
        const Val v = x.constant(p, s, 1); if (!x.bad && !v.known) x.err(e.name, "this is not a constant");
        n.state = 0; n.on = x.on; if (x.waiting) return; if (x.full) { x.bad = 0; x.err(e.name, "nested too deeply"); }
        n.state = x.bad ? 3 : v.v ? 1 : 2; n.tok = x.bad ? x.bad : e.name; n.of = e.name; if (x.bad) for (int j = 0; j < 55 && x.msg[j]; j++) n.msg[j] = x.msg[j];
    }
};

struct InstJob { // one thread per function to write, and per constant or alias that another thread had no room for
    Db* D; const u32* which;
    HD void operator()(u32 i) const {
        Sema x; x.start(D, i); Inst& n = D->inst[which[i]]; const Ent& e = x.en(n.ent & ~(EMIT | RESULT | PICK)); const bool special = n.args >= Sema::SPECIAL;
        if (n.ent & RESULT) x.result(n.ent & ~RESULT, n.cls, n.args, false); else if (n.ent & PICK) { u32 a = 0; x.specialize(n.ent & ~PICK, n.args, n.cls, a); } else if (n.ent & EMIT) x.run_var(n); else if (special || e.kind == E_FUNC) x.run_fn(n); else if (e.kind == E_TYPEDEF) x.typedef_type(n.ent, n.cls, n.args); else if (e.kind == E_CLASS) { u32 b[8]; x.bases(n.cls, b); } else x.var_value(Name{ N_ENT, 0, n.ent, n.cls, n.args }, e.name);
        n.on = x.on; if (x.waiting) return; if (x.full) { if (n.errtok < 20) { n.errtok++; n.on = 0; return; } x.bad = 0; x.err(e.name, "nested too deeply"); } // tries again: what it has worked out is remembered, so it does not go as deep the next time
        n.errtok = x.bad > 1 ? x.bad : e.name; n.msg = x.msg; a_store(&n.status, x.full ? I_DEEP : x.bad ? I_ERROR : I_DONE);
    }
};
struct ErrJob { Db* D; const u32* which; Note* out; HD void operator()(u32 i) const { const Inst& n = D->inst[which[i]]; Note& o = out[i]; o.state = 3; o.tok = n.errtok; o.of = D->ent[n.ent & ~(EMIT | RESULT | PICK)].name; for (int j = 0; j < 55 && n.msg && n.msg[j]; j++) o.msg[j] = n.msg[j]; } };
struct PrintJob { // one thread per piece of the output
    Db* D; Out O; const u32 *kind, *which; u32* at; Note* err; // at: the length while counting, then the place
    HD void operator()(u32 i) const {
        Print x; x.start(D, i); x.O = O; x.pos = O.text ? at[i] : 0; x.piece(kind[i], which[i]); if (O.text) return; at[i] = x.pos; if (!x.bad) return;
        Note& n = err[i]; n.state = 3; n.tok = n.of = x.bad; if (kind[i] == P_PROTO || kind[i] == P_BODY) n.of = x.en(D->inst[which[i]].ent & ~EMIT).name; if (n.tok <= 1) n.tok = n.of; for (int j = 0; j < 55 && x.msg[j]; j++) n.msg[j] = x.msg[j];
    }
};
struct NeedJob { Db* D; Out O; const u32* which; HD void operator()(u32 i) const { Print x; x.start(D, i); x.O = O; x.pos = 0; x.expand(which[i]); } };
struct DepthJob { Db* D; Out O; const u32* which; u32* changed; HD void operator()(u32 i) const { Print x; x.start(D, i); x.O = O; x.pos = 0; if (x.deeper(which[i])) a_store(changed, 1); } };
struct Equal { const u32* p; u32 v; HD bool operator()(u32 i) const { return p[i] == v; } };
struct NotZero { const u32* p; HD bool operator()(u32 i) const { return p[i] != 0; } };

#ifndef __CUDA_ARCH__
struct HostDbCopy { // host mirror of the GPU database for the host-only Direct IR lowering pass
    Db db{};
    std::vector<void*> blocks;
    ~HostDbCopy() { for (void* p : blocks) free(p); }
};
#endif

struct DeclSeg { u32 start, count; u8 lambda; };

struct Front {
    FrontProfile prof;
    u32 waves = 0, show = 12, stack = 0; // show: most messages to print; stack: for tests, how much of the stack may be used
    bool export_all = false; // library/TU mode: also emit out-of-line class member definitions and static member variables
    bool record_decl_waves = false; std::vector<DeclSeg> decl_segs;
    Machine m; Db h{}; Db* d = nullptr; std::string text, file; u32 items = 0;
    u32 pch_prefix_len = 0, pch_stop_bits = 0; LexState lex_end{};
#if !defined(__CUDA_ARCH__) && !defined(__CUDACC__)
    ResidentPchCache* resident_pch = nullptr;
#endif
    static u32 stop_markers(const std::string& s) {
        u32 bits = 0;
        if (s.find("_Xlength_error(") != std::string::npos) bits |= 1u;
        if (s.find("_Xout_of_range(") != std::string::npos) bits |= 2u;
        if (s.find("_Xinvalid_argument(") != std::string::npos) bits |= 4u;
        if (s.find("_Xruntime_error(") != std::string::npos) bits |= 8u;
        if (s.find("_Xoverflow_error(") != std::string::npos) bits |= 16u;
        if (s.find("_Xbad_alloc(") != std::string::npos) bits |= 32u;
        if (s.find(" _Raise_handler;") != std::string::npos) bits |= 64u;
        if (s.find("_Xbad_function_call(") != std::string::npos) bits |= 128u;
        return bits;
    }
    static void blank_raise_handler(std::string& s) {
        const std::string decl = "extern  _Prhand _Raise_handler;";
        for (size_t pos = s.find(decl); pos != std::string::npos; pos = s.find(decl, pos + 1)) for (size_t k = 0; k < decl.size(); k++) s[pos + k] = ' ';
    }
    static void append_source_tail(std::string& s, u32 bits) {
        s += "\ntemplate <class... T> struct __gpu2exe_caps {}; template <class H> struct __gpu2exe_caps<H> { H h; }; template <class H, class N, class... T> struct __gpu2exe_caps<H, N, T...> { H h; __gpu2exe_caps<N, T...> t; };\n"; // what lambdas capture
        // Functions of Microsoft's C++ library that would throw an exception. Exceptions are not supported yet: these print the message and stop the program.
        std::string stops;
        if (bits & 1u) stops += "static void _Xlength_error(const char* m) { ::__gpu2exe_stop(m); }\n";
        if (bits & 2u) stops += "static void _Xout_of_range(const char* m) { ::__gpu2exe_stop(m); }\n";
        if (bits & 4u) stops += "static void _Xinvalid_argument(const char* m) { ::__gpu2exe_stop(m); }\n";
        if (bits & 8u) stops += "static void _Xruntime_error(const char* m) { ::__gpu2exe_stop(m); }\n";
        if (bits & 16u) stops += "static void _Xoverflow_error(const char* m) { ::__gpu2exe_stop(m); }\n";
        if (bits & 32u) stops += "static void _Xbad_alloc() { ::__gpu2exe_stop(\"bad allocation\"); }\n";
        if (bits & 64u) stops += "static _Prhand _Raise_handler = nullptr;\n";
        if (bits & 128u) stops += "static void _Xbad_function_call() { ::__gpu2exe_stop(\"bad function call\"); }\n";
        if (!stops.empty()) s += "extern \"C\" int _write(int, const void*, unsigned int); extern \"C\" void abort(); static inline void __gpu2exe_stop(const char* m) { unsigned int n = 0; while (m[n]) n++; _write(2, m, n); _write(2, \"\\n\", 1); ::abort(); }\nnamespace std { " + stops + "}\n";
    }
    void allocate_db(u32 nsrc) {
        h.nsrc = nsrc; if (text.size() == nsrc) text.append(16, '\0'); const u32 u = h.nsrc / 16 + 4096;
        h.cap_ent = h.cap_tpar = h.cap_par = u; h.cap_type = 4 * u + 65536; h.cap_list = 16 * u; h.cap_inst = u; u32 s = 1 << 18; while (s < h.cap_type * 2) s *= 2; h.mask = s - 1; h.stack = stack ? stack : m.cpu ? 4 * STACK : STACK; h.cap_memo = s / 2 + 100000; // room for every thread to add one more after the table is half full
        char* src = m.alloc<char>(text.size()); m.put(src, text.data(), text.size()); h.src = src;
        // Append-only record arrays are fully written before read; hash tables,
        // counters, room scratch and selection arrays stay zero-initialized.
        h.ent = m.alloc_uninit<Ent>(h.cap_ent); h.tpar = m.alloc_uninit<TPar>(h.cap_tpar); h.par = m.alloc_uninit<Par>(h.cap_par); h.names = m.alloc<u32>(s);
        h.type = m.alloc_uninit<Type>(h.cap_type); h.memo = m.alloc_uninit<Memo>(h.cap_memo); h.memos = m.alloc<u32>(s); h.sel = m.alloc<u32>(h.cap_type); h.selargs = m.alloc<u32>(h.cap_type); h.types = m.alloc<u32>(s); h.list = m.alloc_uninit<u32>(h.cap_list); h.lists = m.alloc<u32>(s); h.inst = m.alloc_uninit<Inst>(h.cap_inst); h.cap_node = m.cpu ? 1u << 24 : 1u << 23; h.node = m.alloc_uninit<Node>(h.cap_node); h.insts = m.alloc<u32>(s);
        memset(h.type, 0, sizeof(Type)); memset(h.memo, 0, sizeof(Memo)); memset(h.list, 0, sizeof(u32)); memset(h.inst, 0, sizeof(Inst)); memset(h.node, 0, sizeof(Node));
        h.rooms = m.cpu ? 1 : ROOMS; h.room_size = m.cpu ? 4 * ROOM : ROOM; h.room = m.alloc<char>((size_t)h.rooms * h.room_size);
        h.cnt = m.alloc<u32>(C_N); d = m.alloc<Db>(1); m.put(d, &h, 1);
    }
    bool read_into_text(const char* path) {
        FILE* f = fopen(path, "rb"); if (!f) { fprintf(stderr, "cannot open %s\n", path); return false; }
        file = path; char b[65536]; size_t n; while ((n = fread(b, 1, sizeof b, f)) > 0) text.append(b, n); fclose(f); return true;
    }
    bool open(const char* path) {
        text.clear(); if (!read_into_text(path)) return false;
        pch_stop_bits = stop_markers(text);
        append_source_tail(text, pch_stop_bits);
        blank_raise_handler(text);
        allocate_db((u32)text.size());
        return true;
    }
    bool open_prefix(const char* path) {
        text.clear(); if (!read_into_text(path)) return false;
        pch_stop_bits = stop_markers(text);
        blank_raise_handler(text);
        if (text.empty() || text.back() != '\n') { fprintf(stderr, "PCH prefix must end at a complete line\n"); return false; }
        pch_prefix_len = (u32)text.size();
        allocate_db(pch_prefix_len);
        return true;
    }
    u32 count(u32 c) const { u32 v; m.get(&v, h.cnt + c, 1); return v; }
    void set(u32 c, u32 v) const { m.put(h.cnt + c, &v, 1); }
    std::string at(u32 tok) const { // file:line of a token. `#line 12 "a.h"` from the preprocessor says where the text comes from
        Tok t; m.get(&t, h.tok + tok, 1); int l = 1; std::string f = file;
        for (size_t i = 0; i < t.off;) {
            size_t e = text.find('\n', i); if (e == std::string::npos || e >= t.off) break; l++;
            if (!text.compare(i, 6, "#line ")) { l = atoi(text.c_str() + i + 6); const size_t q = text.find('"', i), z = text.rfind('"', e); if (q < z && z > i) { f.clear(); for (size_t k = q + 1; k < z; k++) { f += text[k]; if (text[k] == '\\' && text[k + 1] == '\\') k++; } } }
            i = e + 1;
        }
        std::string line = text.substr(t.off, 60); line = line.substr(0, line.find_first_of("\r\n")); return f + ":" + std::to_string(l) + ": near `" + line + "`";
    }
    bool ok(const char* what) const {
        if (u32 e = count(C_ERR)) { fprintf(stderr, "%s: %s\n", at(e).c_str(), what); return false; }
        if (u32 f = count(C_FULL)) { fprintf(stderr, "table %u is full\n", f - 1); return false; } return true;
    }
    // The text is cut at ends of lines, and each piece is read by its own thread. If something goes on after the end of its piece,
    // such as a long string, the pieces after it are read again from the right place.
    bool tokens() {
        const u32 PIECE = 256; std::vector<u32> start{ 0 }; for (u32 p = PIECE; p < h.nsrc; p += PIECE) { if (start.back() >= p) continue; const size_t e = text.find('\n', p - 1); if (e == std::string::npos || e + 1 >= h.nsrc) break; start.push_back((u32)e + 1); }
        const u32 n = (u32)start.size(); start.push_back(h.nsrc);
        if (m.cpu) { // Carry the lexer state from piece to piece in one pass; a parallel pass would advance a persistent #pragma pack state one piece per wave.
            Lexer x; x.D = d; auto norm = [&](LexState& s, u32 i) { if (s.pos < start[i]) s.pos = start[i]; if (s.end != s.pos) s.end = ~0u; };
            LexState st{ start[0], ~0u, 0, 0, 0, 0, 0, 0, 0 }; u32 total = 0;
            for (u32 i = 0; i < n; i++) { norm(st, i); LexState o; total += x.piece(st, start[i + 1], o, 0, false); st = o; }
            const u32 k = total + 1; h.ntok = k; h.cap_tok = k + 1; h.tok = m.alloc_uninit<Tok>(h.cap_tok); m.put(d, &h, 1);
            Tok z{}; z.kind = T_EOF; m.put(h.tok, &z, 1); z.off = h.nsrc; m.put(h.tok + k, &z, 1);
            st = LexState{ start[0], ~0u, 0, 0, 0, 0, 0, 0, 0 }; u32 at = 1;
            for (u32 i = 0; i < n; i++) { norm(st, i); LexState o; at += x.piece(st, start[i + 1], o, at, true); st = o; }
            lex_end = st;
            return brackets();
        }
        std::vector<LexState> in(n), out; std::vector<u32> todo(n), cnt; for (u32 i = 0; i < n; i++) { in[i] = { start[i], ~0u, 0, 0, 0, 0, 0, 0, 0 }; todo[i] = i; }
        u32 *ds = m.alloc<u32>(n + 1), *dw = m.alloc<u32>(n), *dc = m.alloc<u32>(n); LexState *di = m.alloc<LexState>(n), *dout = m.alloc<LexState>(n); m.put(ds, start.data(), n + 1);
        while (!todo.empty()) {
            m.put(di, in.data(), n); m.put(dw, todo.data(), todo.size()); m.each((u32)todo.size(), LexJob{ d, dw, ds, di, dout, dc, false }, ~31u, true); out = m.read(dout, n); cnt = m.read(dc, n); todo.clear();
            for (u32 i = 1; i < n; i++) {
                LexState w = out[i - 1]; if (w.pos < start[i]) w.pos = start[i]; if (w.end != w.pos) w.end = ~0u;
                if (w.pos == in[i].pos && w.end == in[i].end && w.al == in[i].al && w.attr == in[i].attr && w.alv == in[i].alv && w.pack == in[i].pack && w.pd == in[i].pd && w.dl == in[i].dl && w.pst == in[i].pst) continue;
                in[i] = w; if (w.pos >= start[i + 1]) { out[i] = w; cnt[i] = 0; } else todo.push_back(i);
            }
            m.put(dout, out.data(), n); m.put(dc, cnt.data(), n);
        }
        u32 k = 1; for (u32 i = 0; i < n; i++) { const u32 c = cnt[i]; cnt[i] = k; k += c; } m.put(dc, cnt.data(), n); m.put(di, in.data(), n); // token 0 is unused, so 0 can mean "none"
        h.ntok = k; h.cap_tok = k + 1; h.tok = m.alloc_uninit<Tok>(h.cap_tok); m.put(d, &h, 1); Tok z{}; z.kind = T_EOF; m.put(h.tok, &z, 1); z.off = h.nsrc; m.put(h.tok + k, &z, 1); m.each(n, LexJob{ d, dw, ds, di, dout, dc, true }, ~31u, true);
        return brackets();
    }
    bool brackets() {
        const u32 n = h.ntok; u32 *depth = m.alloc<u32>(n + 1), *open = m.alloc<u32>(n), *shut = m.alloc<u32>(n); m.each(n, DepthOf{ d, depth }, ~31u, true); const u32 left = m.sum(depth, n), no = m.pick(n, open, IsBracket{ d, 1 }), ns = m.pick(n, shut, IsBracket{ d, -1 });
        u32 *ko = m.alloc<u32>(no), *ks = m.alloc<u32>(ns); m.each(no, KeyOf{ depth, open, ko, 0 }, ~31u, true); m.each(ns, KeyOf{ depth, shut, ks, 1 }, ~31u, true); m.sort(ko, open, no); m.sort(ks, shut, ns);
        const u32 most = ns ? m.read(ks + ns - 1, 1)[0] : 0; // more than 2^31: a ')' without a '('
        if (left || most >> 31) { std::vector<u32> st; const std::vector<Tok> t = m.read(h.tok, n); for (u32 i = 0; i < n; i++) { const int b = bracket(t[i]); if (b > 0) st.push_back(i); else if (b < 0) { if (st.empty()) { set(C_ERR, i); break; } st.pop_back(); } } if (!count(C_ERR)) set(C_ERR, st.back()); return ok("this bracket has no partner"); }
        m.each(no, PairUp{ d, open, shut }, ~31u, true); m.each(n, Around{ d, depth, ko, open, no }, ~31u, true); return true;
    }
    u64 checksum() const { u64 c = FNV0; for (const Tok& t : m.read(h.tok, h.ntok + 1)) for (u64 v : { t.h, (u64)t.off << 32 | t.len, (u64)t.match << 32 | t.encl, (u64)t.kind << 8 | t.adj, (u64)t.pack << 16 | (u64)t.align << 24 | (u64)t.attr << 32 }) c = mix(c, v); return c; } // of all tokens, to compare the GPU with the CPU
    // One wave per nesting level of namespaces; one thread per declaration.
    bool declarations(u32 min_tok = 1) {
        if (record_decl_waves) decl_segs.clear();
        std::vector<Range> todo{ { 0, { GLOBAL, -1, -1, 0, 0, -1 } } }; u32* range_of = m.alloc<u32>(h.ntok); u32* start = m.alloc<u32>(h.ntok);
        while (!todo.empty()) {
            Range* r = m.alloc<Range>(todo.size()); m.put(r, todo.data(), todo.size()); u32* ro = range_of;
            m.each((u32)todo.size(), [=] HDL (u32 i) { ro[r[i].body] = i + 1; });
            const u32 n = m.pick(h.ntok, start, StartTest{ d, range_of, min_tok }); items += n;
            u32* cnt = m.alloc<u32>(3 * (size_t)(n + 1)); const u32 e0 = count(C_ENT); IndexJob j{ d, start, range_of, r, n, cnt, true, e0, count(C_TPAR), count(C_PAR) };
            m.each(n, j); if (!ok("this declaration is not supported")) return false;
            const u32 a = m.sum(cnt, n), b = m.sum(cnt + n + 1, n), c = m.sum(cnt + 2 * (n + 1), n);
            j.dry = false; m.each(n, j); set(C_ENT, e0 + a); set(C_TPAR, j.t0 + b); set(C_PAR, j.p0 + c); if (!ok("this declaration is not supported")) return false;
            if (record_decl_waves) decl_segs.push_back({ e0, a, 0 });
            m.each((u32)todo.size(), [=] HDL (u32 i) { ro[r[i].body] = 0; });
            std::vector<Ent> e = m.read(h.ent + e0, a); std::vector<Range> next;
            for (u32 i = 0; i < a; i++) if (e[i].kind == E_NS && e[i].body) { const bool transparent = !e[i].name && ((e[i].flags & F_ANON) || e[i].transparent); next.push_back({ e[i].body, { e[i].sub, -1, transparent ? e[i].ns : (i32)(e0 + i), e[i].flags & (F_ANON | F_EXTC), 0, -1 } }); }
            todo.swap(next);
        }
        // Lambdas stand inside functions, which were skipped above.
        const u32 n = m.pick(h.ntok, start, LambdaTest{ d, min_tok }); if (!n) { if (record_decl_waves) decl_segs.push_back({ count(C_ENT), 0, 1 }); return true; }
        const u32 le0 = count(C_ENT);
        u32* cnt = m.alloc<u32>(3 * (size_t)(n + 1)); LambdaJob j{ d, start, n, cnt, true, le0, count(C_TPAR), count(C_PAR) };
        m.each(n, j); if (!ok("this lambda is not supported")) return false; const u32 a = m.sum(cnt, n), b = m.sum(cnt + n + 1, n), c = m.sum(cnt + 2 * (n + 1), n);
        j.dry = false; m.each(n, j); set(C_ENT, j.e0 + a); set(C_TPAR, j.t0 + b); set(C_PAR, j.p0 + c); if (!ok("this lambda is not supported")) return false;
        if (record_decl_waves) decl_segs.push_back({ j.e0, a, 1 });
        return true;
    }
    void ready() { for (u32 k = 1; k < K_BUILTINS; k++) { Type t{}; t.k = k; Type* at = h.type + k; m.put(at, &t, 1); } set(C_TYPE, K_BUILTINS); set(C_LIST, 1); set(C_MEMO, 1); set(C_INST, 1); set(C_NODE, 1); } // the number of a basic type is its kind
    // Works out everything in the table of instances and the static_asserts w. What has to wait for something else runs again in a later wave.
    bool solve(const std::vector<u32>& w, std::vector<Note>& all, u32 most) {
        u32* dw = m.alloc<u32>(w.size() + h.cap_inst); Note* dn = m.alloc<Note>(w.size()); all.assign(w.size(), Note{}); std::vector<u32> left(w.size()); for (u32 i = 0; i < left.size(); i++) left[i] = i;
        for (waves = 0; waves < most; waves++) {
            const u32 ni = count(C_INST); std::vector<u32> q, now_; std::vector<Inst> in(1); if (ni > 1) in = m.read(h.inst, ni); auto ready = [&](u32 on) { return !on || on >= ni || in[on].status != I_NEW; }; // is what it waits for there?
            for (u32 i = 1; i < ni; i++) if (in[i].status == I_NEW && ready(in[i].on)) q.push_back(i);
            if (!q.empty()) { m.put(dw, q.data(), q.size()); m.each((u32)q.size(), InstJob{ d, dw }, h.rooms); if (!ok("internal error")) return false; in = m.read(h.inst, ni); }
            const bool none = q.empty(); q.clear(); std::vector<u32> next; for (u32 i : left) if (ready(all[i].on)) { now_.push_back(i); q.push_back(w[i]); } else next.push_back(i);
            if (q.empty()) { if (none) break; continue; } // `none`: nothing left, or they all wait for each other
            m.put(dw, q.data(), q.size()); m.each((u32)q.size(), AssertJob{ d, dw, dn }, h.rooms); if (!ok("internal error")) return false;
            const std::vector<Note> r = m.read(dn, q.size()); for (u32 i = 0; i < q.size(); i++) { all[now_[i]] = r[i]; if (!r[i].state) next.push_back(now_[i]); } left = next;
        }
        return true;
    }
    void tell(const Note& n, const char* msg) const { fprintf(stderr, "%s: %s\n", at(n.tok).c_str(), msg); if (n.tok != n.of && n.of) fprintf(stderr, "    needed by %s\n", at(n.of).c_str()); }
    // Checks every static_assert that is not inside a class or template.
    bool asserts(u32& good, u32& wrong, u32& open_, bool only_wrong = false) {
        const std::vector<Ent> e = m.read(h.ent, count(C_ENT)); std::vector<u32> w; for (u32 i = 0; i < e.size(); i++) if (e[i].kind == E_ASSERT && e[i].parent < 0) w.push_back(i);
        good = wrong = open_ = 0; std::vector<Note> all; if (!solve(w, all, 1000)) return false;
        for (u32 i = 0; i < w.size(); i++) if (!all[i].state) { all[i].state = 3; all[i].tok = all[i].of = e[w[i]].name; strcpy(all[i].msg, waves < 100 ? "this depends on itself" : "templates nested too deeply"); }
        for (const Note& n : all) { if (n.state == 1) good++; else { (n.state == 2 ? wrong : open_)++; if (wrong + open_ <= show && (!only_wrong || n.state == 2)) tell(n, n.state == 2 ? "static_assert failed" : n.msg); } }
        if (only_wrong && open_) for (const Note& n : all) if (n.state != 1 && n.state != 2) { fprintf(stderr, "warning: %u static_assert%s could not be checked, first:\n", open_, open_ > 1 ? "s" : ""); tell(n, n.msg); break; }
        return ok("internal error") && !wrong && (only_wrong || !open_);
    }
    // Writes the program as C.
    // C code for what Microsoft's compiler has built in. Only what the program uses is added.
    static void helpers(std::string& out, const std::string& text) {
        auto add = [&](const std::string& result, const std::string& name, const std::string& rest) { if (text.find(name + "(") != std::string::npos || text.find(name + ")") != std::string::npos) out += "static " + result + " " + name + rest + "\n"; };
        const char* bits[4][2] = { { "8", "char" }, { "16", "short" }, { "", "long" }, { "64", "long long" } };
        for (auto& b : bits) { const std::string n = b[0], t = b[1], p = "(volatile " + t + "* p";
            add(t, "_InterlockedIncrement" + n, p + ") { return __sync_add_and_fetch(p, 1); }"); add(t, "_InterlockedDecrement" + n, p + ") { return __sync_add_and_fetch(p, -1); }"); add(t, "_InterlockedExchangeAdd" + n, p + ", " + t + " v) { return __sync_fetch_and_add(p, v); }");
            add(t, "_InterlockedExchange" + n, p + ", " + t + " v) { return __sync_lock_test_and_set(p, v); }"); add(t, "_InterlockedCompareExchange" + n, p + ", " + t + " v, " + t + " old) { return __sync_val_compare_and_swap(p, old, v); }");
            for (const char* o : { "And", "Or", "Xor" }) add(t, "_Interlocked" + std::string(o) + n, p + ", " + t + " v) { return __sync_fetch_and_" + (o[0] == 'A' ? "and" : o[0] == 'O' ? "or" : "xor") + "(p, v); }");
            const std::string w = n.empty() ? "32" : n, u = n.empty() ? "int" : t; add(u, "__iso_volatile_load" + w, "(const volatile " + u + "* p) { return *p; }"); add("void", "__iso_volatile_store" + w, "(volatile " + u + "* p, " + u + " v) { *p = v; }");
        }
        add("void*", "_InterlockedExchangePointer", "(void* volatile* p, void* v) { return __sync_lock_test_and_set(p, v); }"); add("void*", "_InterlockedCompareExchangePointer", "(void* volatile* p, void* v, void* old) { return __sync_val_compare_and_swap(p, old, v); }"); add("void", "_ReadWriteBarrier", "(void) { __asm__ __volatile__(\"\" : : : \"memory\"); }");
        for (const char* n : { "", "64" }) { const std::string t = *n ? "unsigned long long" : "unsigned long", top = *n ? "63" : "31"; add("unsigned char", std::string("_BitScanForward") + n, "(unsigned long* at, " + t + " m) { unsigned long i = 0; if (!m) return 0; while (!(m >> i & 1)) i++; *at = i; return 1; }"); add("unsigned char", std::string("_BitScanReverse") + n, "(unsigned long* at, " + t + " m) { unsigned long i = " + top + "; if (!m) return 0; while (!(m >> i & 1)) i--; *at = i; return 1; }"); }
        add("unsigned short", "_byteswap_ushort", "(unsigned short v) { return (unsigned short)(v >> 8 | v << 8); }"); add("unsigned long", "_byteswap_ulong", "(unsigned long v) { return v >> 24 | (v >> 8 & 0xFF00) | (v << 8 & 0xFF0000) | v << 24; }"); add("unsigned long long", "_byteswap_uint64", "(unsigned long long v) { unsigned long long r = 0; int i; for (i = 0; i < 8; i++) { r = r << 8 | (v & 255); v >>= 8; } return r; }");
        add("unsigned long long", "gx_wcslen", "(const unsigned short* s) { unsigned long long n = 0; while (s[n]) n++; return n; }"); add("const unsigned short*", "gx_wmemchr", "(const unsigned short* s, unsigned short c, unsigned long long n) { for (; n; n--, s++) if (*s == c) return s; return 0; }"); add("int", "gx_wmemcmp", "(const unsigned short* a, const unsigned short* b, unsigned long long n) { for (; n; n--, a++, b++) if (*a != *b) return *a < *b ? -1 : 1; return 0; }");
        const char* fl[6][2] = { { "gx_inf", "0x7FF0000000000000" }, { "gx_nan", "0x7FF8000000000000" }, { "gx_nans", "0x7FF0000000000001" }, { "gx_inff", "0x7F800000" }, { "gx_nanf", "0x7FC00000" }, { "gx_nansf", "0x7F800001" } };
        for (int i = 0; i < 6; i++) add(i < 3 ? "double" : "float", fl[i][0], std::string("(void) { union { ") + (i < 3 ? "unsigned long long u; double" : "unsigned int u; float") + " f; } x; x.u = " + fl[i][1] + (i < 3 ? "ULL" : "U") + "; return x.f; }");
    }
    bool compile(std::string& out, bool materialize_c = true) {
        const std::vector<Ent> e = m.read(h.ent, count(C_ENT)); std::vector<Inst> seed(1); u32 mn = 0;
        struct FileMark { size_t pos; std::string name; };
        std::vector<FileMark> marks;
        for (size_t i = 0; i < text.size();) {
            size_t z = text.find('\n', i); if (z == std::string::npos) z = text.size();
            if (text.compare(i, 6, "#line ") == 0) {
                const size_t q = text.find('"', i), r = text.rfind('"', z);
                if (q != std::string::npos && r != std::string::npos && r < z && q < r) marks.push_back({ i, text.substr(q + 1, r - q - 1) });
            }
            i = z + 1;
        }
        const std::string main_file = marks.empty() ? std::string() : (marks[0].pos == 0 ? marks[0].name : file);
        std::vector<Tok> host_tok;
        if (!m.cpu && !marks.empty()) host_tok = m.read(h.tok, (size_t)h.ntok + 1);
        auto tok_file = [&](u32 tok) -> const std::string* {
            if (marks.empty()) return nullptr;
            if (m.cpu) {
                if (tok > h.ntok) return nullptr;
            } else {
                if (tok >= host_tok.size()) return nullptr;
            }
            const size_t off = m.cpu ? h.tok[tok].off : host_tok[tok].off;
            auto it = std::upper_bound(marks.begin(), marks.end(), off, [](size_t off, const FileMark& a) { return off < a.pos; });
            if (it == marks.begin()) return nullptr;
            --it; return &it->name;
        };
        auto in_main_file = [&](u32 tok) -> bool {
            const std::string* fn = tok_file(tok);
            return !fn || *fn == main_file;
        };
        auto dir_norm = [](const std::string& s) {
            std::string r;
            for (char ch : s) {
                char x = (ch == '\\' || ch == '/') ? '/' : (char)(ch >= 'A' && ch <= 'Z' ? ch - 'A' + 'a' : ch);
                if (x == '/' && !r.empty() && r.back() == '/') continue;
                r.push_back(x);
            }
            const size_t p = r.find_last_of('/');
            return p == std::string::npos ? std::string() : r.substr(0, p);
        };
        auto ends_dir = [](const std::string& a, const std::string& b) {
            if (a.size() < b.size() || a.compare(a.size() - b.size(), b.size(), b) != 0) return false;
            return a.size() == b.size() || a[a.size() - b.size() - 1] == '/';
        };
        auto same_dir = [&](const std::string& name) -> bool {
            const std::string a = dir_norm(name), b = dir_norm(main_file);
            if (a.empty() || b.empty()) return false;
            return ends_dir(a, b) || ends_dir(b, a);
        };
        std::vector<u32> host_main_ent(e.size(), 0);
        for (u32 i = 0; i < e.size(); i++) {
            const Ent& x = e[i]; if ((x.kind != E_CLASS && x.kind != E_FUNC) || !x.body || x.body >= h.ntok) continue;
            if (in_main_file(x.body)) host_main_ent[i] = 1;
            else { const std::string* fn = tok_file(x.body); if (fn && same_dir(*fn)) host_main_ent[i] = 1; }
        }
        auto entry_name = [](u64 hh) {
            return hh == h_main || hh == H("wmain") || hh == H("WinMain") ||
                   hh == H("wWinMain") || hh == H("DllMain");
        };
        for (u32 i = 0; i < e.size(); i++) { // where to start: main, entry points, and whatever else must be right
            const Ent& x = e[i];
            const bool entry = x.parent < 0 && x.kind == E_FUNC && x.body && x.scope == GLOBAL &&
                               !(x.flags & (F_TEMPLATE | F_FULLSPEC | F_LAMBDA)) &&
                               x.body < h.ntok && x.name < h.ntok && in_main_file(x.body) &&
                               entry_name(x.h);
            if (!entry && (x.parent >= 0 || (x.flags & (F_TEMPLATE | F_INLINE | F_CONSTEXPR | F_FULLSPEC)))) continue;
            Inst n{};
            if (x.flags & F_LAMBDA) continue; if (x.body >= h.ntok || x.name >= h.ntok) continue;
            if (x.kind == E_FUNC && x.body && (entry || !(x.flags & F_STATIC))) { if (!in_main_file(x.body)) continue; n.ent = (i32)i; }
            else if (x.kind == E_VAR && !((x.flags & F_EXTERN) && !x.init)) { if (!in_main_file(x.name)) continue; n.ent = (i32)i | EMIT; }
            else continue;
            if (x.h == h_main && x.scope == GLOBAL && x.kind == E_FUNC) mn = (u32)seed.size();
            seed.push_back(n);
        }
        const bool lib = !mn; // library/TU mode: emit all externally visible definitions without main
        if (lib && export_all) { // also emit out-of-line member definitions and static member variables defined in this TU
#ifndef __CUDA_ARCH__
            HostDbCopy hc;
            Db* hd = host_copy(hc);
            const u32 old_type = hd->cnt[C_TYPE];
#else
            Db* hd = d;
#endif
            Core cx; cx.D = hd;
            auto outer_is_name = [&](u32 name, u64 h) -> bool {
                u32 q = name; if (cx.isp(q - 1, '~')) q--; if (!cx.isp(q - 1, COLONS)) return false; q -= 2;
                if (cx.isp(q, '>')) { int k = 0; for (;; q--) { if (cx.isp(q, '>')) k++; else if (cx.isp(q, '<') && !--k) { q--; break; } } }
                return cx.isid(q) && cx.tk(q).h == h;
            };
            std::unordered_map<i32, u32> ctype;
            auto get_ctype = [&](auto&& self, i32 c) -> u32 {
                auto it = ctype.find(c); if (it != ctype.end()) return it->second;
                i32 cc = c; for (i32 k = cx.find(cx.en(c).scope, cx.en(c).h); k >= 0; k = cx.en(k).next) if (cx.en(k).kind == E_CLASS && cx.en(k).body) { cc = k; break; }
                u32 own = cx.en(cc).parent >= 0 ? self(self, cx.en(cc).parent) : 0;
                u32 t = cx.mk(K_CLASS, (u32)cc, 0, 0, own); ctype[cc] = t; return t;
            };
            std::vector<u8> seeded(e.size(), 0); for (u32 k = 1; k < seed.size(); k++) if (seed[k].ent >= 0 && (u32)seed[k].ent < e.size()) seeded[(u32)seed[k].ent] = 1;
            for (u32 ci = 0; ci < e.size(); ci++) {
                const Ent& cl = e[ci]; if (cl.kind != E_CLASS || !cl.body || (cl.flags & (F_TEMPLATE | F_LAMBDA))) continue;
                for (i32 mi = cl.child; mi >= 0; mi = cx.en(mi).sib) {
                    const Ent& mem = cx.en(mi); if (seeded[(u32)mi]) continue;
                    const bool isfn = mem.kind == E_FUNC && !(mem.flags & F_TEMPLATE);
                    const bool isvar = mem.kind == E_VAR && (mem.flags & F_STATIC);
                    if (!isfn && !isvar) continue;
                    bool has = false;
                    // C++17 inline static class members have no separate E_OUTDEF in this front end.
                    // They are intentionally skipped by default. However, godot-cpp uses
                    // `inline static EngineClassRegistration<T> _gde_engine_class_registration_helper;`
                    // (wrapped.hpp) whose constructor registers binding callbacks; these MUST be
                    // seeded even without an E_OUTDEF, otherwise direct-IR drops the static
                    // initializers and module init fails with "Object created without binding callbacks".
                    if (isvar && (mem.flags & F_INLINE) && mem.name && mem.name < cx.D->ntok) {
                        const Tok& t = cx.tk(mem.name);
                        const char* src = cx.D->src + t.off;
                        if (t.len == 37 && std::memcmp(src, "_gde_engine_class_registration_helper", 37) == 0) has = true;
                    }
                    if (!has && !(isvar && (mem.flags & F_INLINE))) for (u32 oi = 0; oi < e.size() && !has; oi++) {
                        const Ent& o = e[oi]; if (o.kind != E_OUTDEF || o.npar != mem.npar) continue;
                        if (isfn ? !o.body : (u32)o.body) continue;
                        if (!in_main_file(isfn ? o.body : o.name)) continue;
                        if (isfn && ((o.flags ^ mem.flags) & (F_CONST | F_DTOR | F_LREF | F_RREF))) continue;
                        if (!outer_is_name(o.name, cl.h)) continue;
                        has = true;
                    }
                    if (!has && isvar && (mem.flags & F_INLINE) && mem.name && mem.name < cx.D->ntok) {
                        const Tok& t = cx.tk(mem.name);
                        const char* src = cx.D->src + t.off;
                        if (t.len > 0 && t.len < 64) { char buf[80]; memcpy(buf, src, t.len); buf[t.len] = 0; fprintf(stderr, "skip: inline static %s (no E_OUTDEF)\n", buf); }
                    }
                    if (!has) continue;
                    Inst n{}; n.ent = isfn ? mi : (mi | EMIT); n.cls = get_ctype(get_ctype, (i32)ci);
                    if (isvar && (mem.flags & F_INLINE) && mem.name && mem.name < cx.D->ntok) {
                        const Tok& t = cx.tk(mem.name);
                        const char* src = cx.D->src + t.off;
                        if (t.len == 37 && std::memcmp(src, "_gde_engine_class_registration_helper", 37) == 0) n.params = 3;
                    }
                    seeded[(u32)mi] = 1; seed.push_back(n);
                }
            }
#ifndef __CUDA_ARCH__
            if (!m.cpu && hd->cnt[C_TYPE] != old_type) { // classes interned on the host copy must exist in the GPU tables too
                m.put(h.type, hd->type, hd->cnt[C_TYPE]);
                m.put(h.types, hd->types, h.mask + 1);
                m.put(h.cnt, hd->cnt, C_N);
            }
#endif
        }
        const u32 ns = (u32)seed.size();
        { Inst* p = m.alloc<Inst>(ns); m.put(p, seed.data(), ns); Db* D = d; m.each(ns - 1, [=] HDL (u32 i) { Core x; x.D = D; const Inst& n = p[i + 1]; x.mkinst(n.ent, n.cls, n.args); }); }
        u32 good, wrong, open_; if (!asserts(good, wrong, open_, true)) return false;
        const u32 ni = count(C_INST); std::vector<Inst> in = m.read(h.inst, ni); u32* idx = m.alloc<u32>(h.cap_type + ni); u32* kinds = m.alloc<u32>(2 * ni + 16); u32* ats = m.alloc<u32>(2 * ni + 16); Out O{}; O.ref = m.alloc<u32>(h.cap_inst); O.used = m.alloc<u32>(h.cap_type); O.info = m.alloc<u32>(h.cap_type); O.tag = m.alloc<u32>(h.cap_type); O.depth = m.alloc<u32>(h.cap_type); O.main_ent = m.alloc<u32>(e.size()); if (!e.empty()) m.put(O.main_ent, host_main_ent.data(), e.size());
        std::vector<u32> todo, used(ni, 0); for (u32 i = 1; i < ni; i++) if (!in[i].args) for (u32 k = 1; k < ns; k++) if (seed[k].ent == in[i].ent && seed[k].cls == in[i].cls) { const bool var = in[i].ent & EMIT; if (in[i].status != I_DONE || k == mn || (lib && (!var || (in[i].params < 3 && in[i].params != 0))) || (var && in[i].params == 3 && (in[i].root || in[i].fini))) todo.push_back(i); break; }
        while (!todo.empty()) { // follow what is used, starting from these
            std::vector<u32> broken; for (u32 i : todo) { used[i] = 1; if (in[i].status != I_DONE) broken.push_back(i); } if (!broken.empty()) return report(broken, in);
            std::vector<u32> k, w; for (u32 i : todo) { k.push_back(P_PROTO); w.push_back(i); k.push_back(P_BODY); w.push_back(i); }
            Note* err = m.alloc<Note>(w.size()); m.put(kinds, k.data(), k.size()); m.put(idx, w.data(), w.size()); m.each((u32)w.size(), PrintJob{ d, O, kinds, idx, ats, err }, h.rooms); if (!ok("internal error") || !notes(err, w.size())) return false;
            const std::vector<u32> ref = m.read(O.ref, ni); todo.clear(); for (u32 i = 1; i < ni; i++) if (ref[i] && !used[i]) todo.push_back(i);
        }
        for (u32 i = 1; i < ni; i++) {
            const Inst& I = in[i];
            if (!used[i] || I.args < Sema::SPECIAL || (I.args & 15) != Sema::SP_VTABLE || !I.cls) continue;
            u32 t = I.cls;
            for (;;) {
                Type tv{}; m.get(&tv, h.type + t, 1);
                if (tv.k == K_CV) { t = tv.a; continue; }
                if (tv.k != K_CLASS) break;
                u32 sel = 0; m.get(&sel, h.sel + t, 1);
                if (sel && sel - 1 < host_main_ent.size()) host_main_ent[sel - 1] = 1;
                break;
            }
        }
        if (!e.empty()) m.put(O.main_ent, host_main_ent.data(), e.size());
        const u32 nt0 = count(C_TYPE); for (;;) { const u32 n = m.pick(count(C_TYPE), idx, Equal{ O.used, 1 }); if (!n) break; m.each(n, NeedJob{ d, O, idx }, h.rooms); if (!ok("internal error")) return false; } (void)nt0;
        const u32 nt = count(C_TYPE); std::vector<u32> k, w; auto add = [&](u32 kind, const std::vector<u32>& v) { for (u32 x : v) { k.push_back(kind); w.push_back(x); } };
        { const u32 n = m.pick(nt, idx, NotZero{ O.tag }); add(P_TAG, m.read(idx, n)); } const u32 n = m.pick(nt, idx, Equal{ O.used, 2 }); u32* ch = m.alloc<u32>(1);
        for (u32 i = 0;; i++) { u32 z = 0; m.put(ch, &z, 1); m.each(n, DepthJob{ d, O, idx, ch }, h.rooms); m.get(&z, ch, 1); if (!z) break; if (i > 200) { fprintf(stderr, "%s: a class that contains itself\n", file.c_str()); return false; } }
        { std::vector<u32> t = m.read(idx, n); const std::vector<u32> dep = m.read(O.depth, nt); std::stable_sort(t.begin(), t.end(), [&](u32 a, u32 b) { return dep[a] < dep[b]; }); add(P_TYPE, t); } { const u32 z = m.pick(nt, idx, NotZero{ O.info }); add(P_INFO, m.read(idx, z)); }
        std::vector<u32> fn, vars; for (u32 i = 1; i < ni; i++) if (used[i]) { fn.push_back(i); if ((in[i].ent & EMIT) && in[i].args < Sema::SPECIAL) vars.push_back(i); } add(P_PROTO, fn); const u32 bodies = (u32)w.size(); add(P_BODY, fn); const u32 starts = (u32)w.size();
        std::stable_sort(vars.begin(), vars.end(), [&](u32 a, u32 b) { return e[in[a].ent & ~EMIT].name < e[in[b].ent & ~EMIT].name; }); add(P_START, vars); const u32 np = (u32)w.size();
        u32 *dk = m.alloc<u32>(np), *dw = m.alloc<u32>(np), *da = m.alloc<u32>(np + 1); Note* err = m.alloc<Note>(np); m.put(dk, k.data(), np); m.put(dw, w.data(), np); m.each(np, PrintJob{ d, O, dk, dw, da, err }, h.rooms); if (!ok("internal error") || !notes(err, np)) return false;
        if (!materialize_c) {
            out.clear();
            pieces = np; functions = (u32)fn.size();
            return true;
        }
        const u32 total = m.sum(da, np); O.text = m.alloc<char>(total); m.each(np, PrintJob{ d, O, dk, dw, da, err }, h.rooms); if (!ok("internal error")) return false; const std::vector<char> t = m.read(O.text, total); const std::vector<u32> a = m.read(da, np + 1);
        bool has_start = false; for (u32 id : vars) if (in[id].params == 3 && (in[id].root || in[id].fini)) has_start = true;
        out = "extern void* malloc(unsigned long long); extern void free(void*); extern void* memcpy(void*, const void*, unsigned long long); extern void* memset(void*, int, unsigned long long); extern unsigned long long strlen(const char*); extern int memcmp(const void*, const void*, unsigned long long); extern void* memchr(const void*, int, unsigned long long); extern int atexit(void (*)(void));\n";
        out += "extern void* __gpu2exe_ti_vft __asm__(\"??_7type_info@@6B@\");\n";
        out += "struct __gpu2exe_rtti_td { void* vft; void* spare; char name[512]; };\n";
        out += "struct __gpu2exe_rtti_bcd { unsigned int td, ncb, mdisp, pdisp, vdisp, attrs, chd; };\n";
        out += "struct __gpu2exe_rtti_chd { unsigned int a, b, n, bca; };\n";
        out += "struct __gpu2exe_rtti_col { unsigned int a, b, c, td, chd, self; };\n";
        out += "static void start_(void);\n"; if (!mn && has_start) out += "static void (*const __gpu2exe_ctor)(void) __attribute__((used, section(\".CRT$XCU\"))) = start_;\n"; out += "static int __vb_cbusy_, __vb_dbusy_; static void* vb_(void* p, int o, int i) { return (char*)p + ((int*)*(void***)((char*)p + o))[i]; }\n"; helpers(out, std::string(t.data(), t.size()));
        out.append(t.data(), a[bodies]); out.append(t.data() + a[bodies], a[starts] - a[bodies]); out += "static void start_(void) {\n"; out.append(t.data() + a[starts], total - a[starts]); out += "}\n"; pieces = np; functions = (u32)fn.size(); return true;
    }
    u32 pieces = 0, functions = 0;
    bool notes(const Note* err, size_t n) const { u32 bad = 0; for (const Note& x : m.read(err, n)) if (x.state && ++bad <= show) tell(x, x.msg); return !bad; }
    bool report(const std::vector<u32>& broken, const std::vector<Inst>& in) const {
        u32* w = m.alloc<u32>(broken.size()); Note* o = m.alloc<Note>(broken.size()); m.put(w, broken.data(), broken.size()); m.each((u32)broken.size(), ErrJob{ d, w, o }); std::vector<Note> r = m.read(o, broken.size());
        for (u32 i = 0; i < r.size() && i < show; i++) { if (in[broken[i]].status == I_NEW) { r[i].tok = r[i].of; strcpy(r[i].msg, "this depends on itself, or templates nested too deeply"); } tell(r[i], r[i].msg); } return false;
    }
#ifndef __CUDA_ARCH__
    Db* host_copy(HostDbCopy& out) const {
        if (m.cpu) return d;
        out.db = h;
        const u32 s = h.mask + 1;
        const std::vector<u32> cnts = m.read(h.cnt, C_N);
        auto reserve = [&](size_t bytes) -> void* {
            void* p = malloc(bytes ? bytes : 1);
            if (!p) { fprintf(stderr, "out of memory copying the front end database\n"); exit(9); }
            out.blocks.push_back(p);
            return p;
        };
        auto copy_buf = [&](const auto* src, size_t n) {
            using T = typename std::remove_cv<typename std::remove_pointer<decltype(src)>::type>::type;
            T* dst = (T*)reserve(n * sizeof(T));
            if (n) m.get(dst, src, n);
            return dst;
        };
        out.db.src = copy_buf(h.src, text.size());
        out.db.tok = copy_buf(h.tok, (size_t)h.ntok + 1);
        out.db.ent = (Ent*)reserve((size_t)h.cap_ent * sizeof(Ent));
        if (cnts[C_ENT]) m.get(out.db.ent, h.ent, cnts[C_ENT]);
        out.db.tpar = (TPar*)reserve((size_t)h.cap_tpar * sizeof(TPar));
        if (cnts[C_TPAR]) m.get(out.db.tpar, h.tpar, cnts[C_TPAR]);
        out.db.par = (Par*)reserve((size_t)h.cap_par * sizeof(Par));
        if (cnts[C_PAR]) m.get(out.db.par, h.par, cnts[C_PAR]);
        out.db.names = copy_buf(h.names, s);
        out.db.type = (Type*)reserve((size_t)h.cap_type * sizeof(Type));
        if (cnts[C_TYPE]) m.get(out.db.type, h.type, cnts[C_TYPE]);
        out.db.types = copy_buf(h.types, s);
        out.db.list = (u32*)reserve((size_t)h.cap_list * sizeof(u32));
        if (cnts[C_LIST]) m.get(out.db.list, h.list, cnts[C_LIST]);
        out.db.lists = copy_buf(h.lists, s);
        out.db.inst = (Inst*)reserve((size_t)h.cap_inst * sizeof(Inst));
        if (cnts[C_INST]) m.get(out.db.inst, h.inst, cnts[C_INST]);
        out.db.insts = copy_buf(h.insts, s);
        out.db.sel = (u32*)reserve((size_t)h.cap_type * sizeof(u32));
        if (cnts[C_TYPE]) m.get(out.db.sel, h.sel, cnts[C_TYPE]);
        out.db.selargs = (u32*)reserve((size_t)h.cap_type * sizeof(u32));
        if (cnts[C_TYPE]) m.get(out.db.selargs, h.selargs, cnts[C_TYPE]);
        out.db.memo = (Memo*)reserve((size_t)h.cap_memo * sizeof(Memo));
        if (cnts[C_MEMO]) m.get(out.db.memo, h.memo, cnts[C_MEMO]);
        out.db.memos = copy_buf(h.memos, s);
        out.db.node = (Node*)reserve((size_t)h.cap_node * sizeof(Node));
        if (cnts[C_NODE]) m.get(out.db.node, h.node, cnts[C_NODE]);
        out.db.cnt = (u32*)reserve((size_t)C_N * sizeof(u32));
        memcpy(out.db.cnt, cnts.data(), (size_t)C_N * sizeof(u32));
        out.db.rooms = 1;
        out.db.room_size = 4 * ROOM;
        out.db.room = (char*)reserve(out.db.room_size);
        memset(out.db.room, 0, out.db.room_size);
        return &out.db;
    }
#endif
};
