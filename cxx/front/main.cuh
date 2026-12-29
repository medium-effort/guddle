// Runs the parts in order, on the GPU or (--cpu) with the same code on the CPU.
#pragma once
#include "index.cuh"
#include <algorithm>
#include <chrono>
#include <string>
#include <vector>
#ifdef __CUDACC__
#include <thrust/copy.h>
#include <thrust/device_ptr.h>
#include <thrust/execution_policy.h>
#include <thrust/iterator/counting_iterator.h>
#include <thrust/scan.h>
#define CK(x) do { cudaError_t e_ = (x); if (e_ != cudaSuccess) { fprintf(stderr, "CUDA error at %s:%d: %s\n", __FILE__, __LINE__, cudaGetErrorString(e_)); exit(9); } } while (0)
template <class F> __global__ void k_run(F f, u32 n) { const u32 i = blockIdx.x * blockDim.x + threadIdx.x; if (i < n) f(i); }
#endif

struct Machine { // memory and parallel loops on either processor
    bool cpu;
    template <class T> T* alloc(size_t n, int fill = 0) const {
        void* p = nullptr; const size_t b = n * sizeof(T) + 16;
#ifdef __CUDACC__
        if (!cpu) { CK(cudaMalloc(&p, b)); CK(cudaMemset(p, fill, b)); return (T*)p; }
#endif
        p = malloc(b); if (!p) { fprintf(stderr, "out of memory\n"); exit(9); } memset(p, fill, b); return (T*)p;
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
    template <class F> void each(u32 n, F f) const {
        if (!n) return;
#ifdef __CUDACC__
        if (!cpu) { k_run<<<(n + 31) / 32, 32>>>(f, n); CK(cudaDeviceSynchronize()); return; }
#endif
        for (u32 i = 0; i < n; i++) f(i);
    }
    u32 sum(u32* p, u32 n) const { // each value becomes the sum of those before it; returns the total
#ifdef __CUDACC__
        if (!cpu) { auto q = thrust::device_pointer_cast(p); thrust::exclusive_scan(thrust::device, q, q + n + 1, q); u32 t; get(&t, p + n, 1); return t; }
#endif
        u32 s = 0; for (u32 i = 0; i <= n; i++) { const u32 v = p[i]; p[i] = s; s += v; } return p[n];
    }
    template <class P> u32 pick(u32 n, u32* out, P pred) const { // numbers below n for which pred holds, in order
#ifdef __CUDACC__
        if (!cpu) { auto c = thrust::make_counting_iterator<u32>(0); auto o = thrust::device_pointer_cast(out); return (u32)(thrust::copy_if(thrust::device, c, c + n, o, pred) - o); }
#endif
        u32 k = 0; for (u32 i = 0; i < n; i++) if (pred(i)) out[k++] = i; return k;
    }
};
static double now() { return std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now().time_since_epoch()).count(); }

struct LexJob { Db* D; HD void operator()(u32) const { Lexer x; x.D = D; const u32 b = x.run(); if (b) a_cas(D->cnt + C_ERR, 0, b); } };
struct Range { u32 body; Where w; }; // a namespace whose declarations must be read
struct StartTest { Db* D; const u32* range_of; HD bool operator()(u32 i) const { Index x; x.D = D; return i && range_of[x.tk(i).encl] && x.starts(i); } };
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

struct Front {
    Machine m; Db h{}; Db* d = nullptr; std::string text, file; u32 items = 0;
    bool open(const char* path) {
        FILE* f = fopen(path, "rb"); if (!f) { fprintf(stderr, "cannot open %s\n", path); return false; }
        file = path; char b[65536]; size_t n; while ((n = fread(b, 1, sizeof b, f)) > 0) text.append(b, n); fclose(f);
        h.nsrc = (u32)text.size(); text.append(16, '\0'); h.cap_tok = h.nsrc / 2 + 64; const u32 u = h.nsrc / 16 + 4096;
        h.cap_ent = h.cap_tpar = h.cap_par = u; h.cap_type = 4 * u; h.cap_list = 16 * u; h.cap_inst = u; u32 s = 1; while (s < h.cap_type * 2) s *= 2; h.mask = s - 1;
        char* src = m.alloc<char>(text.size()); m.put(src, text.data(), text.size()); h.src = src;
        h.tok = m.alloc<Tok>(h.cap_tok); h.ent = m.alloc<Ent>(h.cap_ent); h.tpar = m.alloc<TPar>(h.cap_tpar); h.par = m.alloc<Par>(h.cap_par); h.names = m.alloc<u32>(s);
        h.type = m.alloc<Type>(h.cap_type); h.types = m.alloc<u32>(s); h.list = m.alloc<u32>(h.cap_list); h.lists = m.alloc<u32>(s); h.inst = m.alloc<Inst>(h.cap_inst); h.insts = m.alloc<u32>(s);
        h.cnt = m.alloc<u32>(C_N); d = m.alloc<Db>(1); m.put(d, &h, 1); return true;
    }
    u32 count(u32 c) const { u32 v; m.get(&v, h.cnt + c, 1); return v; }
    void set(u32 c, u32 v) const { m.put(h.cnt + c, &v, 1); }
    std::string at(u32 tok) const {
        Tok t; m.get(&t, h.tok + tok, 1); int l = 1; for (u32 i = 0; i < t.off; i++) l += text[i] == '\n';
        std::string line = text.substr(t.off, 60); for (char& c : line) if (c == '\n' || c == '\r') c = ' ';
        return file + ":" + std::to_string(l) + ": near `" + line.c_str() + "`";
    }
    bool ok(const char* what) const {
        if (u32 e = count(C_ERR)) { fprintf(stderr, "%s: %s\n", at(e).c_str(), what); return false; }
        if (u32 f = count(C_FULL)) { fprintf(stderr, "table %u is full\n", f - 1); return false; } return true;
    }
    bool tokens() { m.each(1, LexJob{ d }); m.get(&h, d, 1); return ok("this bracket has no partner"); }
    // One wave per nesting level of namespaces; one thread per declaration.
    bool declarations() {
        std::vector<Range> todo{ { 0, { GLOBAL, -1, -1, 0, 0, -1 } } }; u32* range_of = m.alloc<u32>(h.ntok); u32* start = m.alloc<u32>(h.ntok);
        while (!todo.empty()) {
            Range* r = m.alloc<Range>(todo.size()); m.put(r, todo.data(), todo.size()); u32* ro = range_of;
            m.each((u32)todo.size(), [=] HDL (u32 i) { ro[r[i].body] = i + 1; });
            const u32 n = m.pick(h.ntok, start, StartTest{ d, range_of }); items += n;
            u32* cnt = m.alloc<u32>(3 * (size_t)(n + 1)); const u32 e0 = count(C_ENT); IndexJob j{ d, start, range_of, r, n, cnt, true, e0, count(C_TPAR), count(C_PAR) };
            m.each(n, j); if (!ok("this declaration is not supported")) return false;
            const u32 a = m.sum(cnt, n), b = m.sum(cnt + n + 1, n), c = m.sum(cnt + 2 * (n + 1), n);
            j.dry = false; m.each(n, j); set(C_ENT, e0 + a); set(C_TPAR, j.t0 + b); set(C_PAR, j.p0 + c); if (!ok("this declaration is not supported")) return false;
            m.each((u32)todo.size(), [=] HDL (u32 i) { ro[r[i].body] = 0; });
            std::vector<Ent> e = m.read(h.ent + e0, a); std::vector<Range> next;
            for (u32 i = 0; i < a; i++) if (e[i].kind == E_NS) next.push_back({ e[i].body, { e[i].sub, -1, (e[i].flags & F_ANON) ? e[i].ns : (i32)(e0 + i), e[i].flags & F_EXTC, 0, -1 } });
            todo.swap(next);
        }
        return true;
    }
};
