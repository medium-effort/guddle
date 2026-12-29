// Runs the parts in order, on the GPU or (--cpu) with the same code on the CPU.
#pragma once
#include "sema.cuh"
static constexpr u32 STACK = 32768; // bytes for each GPU thread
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

struct Note { u32 state, tok, of, on; char msg[56]; }; // 0 not finished, 1 true, 2 false, 3 not understood
struct AssertJob { // one thread per static_assert
    Db* D; const u32* which; Note* out;
    HD void operator()(u32 i) const {
        Sema x; x.start(D); const Ent& e = x.en((i32)which[i]); u32 p = e.init; Scope s{ -1, 0, 0, e.ns }; Note& n = out[i];
        const Val v = x.expr(p, s, 1); if (!x.bad && !v.known) x.err(e.name, "this is not a constant");
        n.state = 0; n.on = x.on; if (x.waiting) return; if (x.full) { x.bad = 0; x.err(e.name, "nested too deeply"); }
        n.state = x.bad ? 3 : v.v ? 1 : 2; n.tok = x.bad ? x.bad : e.name; n.of = e.name; if (x.bad) for (int j = 0; j < 55 && x.msg[j]; j++) n.msg[j] = x.msg[j];
    }
};

struct InstJob { // one thread per constant or alias that another thread had no room for
    Db* D; const u32* which;
    HD void operator()(u32 i) const {
        Sema x; x.start(D); Inst& n = D->inst[which[i]]; const Ent& e = x.en(n.ent);
        if (e.kind == E_TYPEDEF) x.typedef_type(n.ent, n.cls, n.args); else x.var_value(Name{ N_ENT, 0, n.ent, n.cls, n.args }, e.name);
        n.on = x.on; if (x.waiting) return; if (x.full) { x.bad = 0; x.err(e.name, "nested too deeply"); } n.errtok = x.bad; n.msg = x.msg; a_store(&n.status, x.bad ? I_ERROR : I_DONE);
    }
};

struct Front {
    u32 waves = 0, show = 12; // most messages to print
    Machine m; Db h{}; Db* d = nullptr; std::string text, file; u32 items = 0;
    bool open(const char* path) {
        FILE* f = fopen(path, "rb"); if (!f) { fprintf(stderr, "cannot open %s\n", path); return false; }
        file = path; char b[65536]; size_t n; while ((n = fread(b, 1, sizeof b, f)) > 0) text.append(b, n); fclose(f);
        h.nsrc = (u32)text.size(); text.append(16, '\0'); h.cap_tok = h.nsrc / 2 + 64; const u32 u = h.nsrc / 16 + 4096;
        h.cap_ent = h.cap_tpar = h.cap_par = u; h.cap_type = 4 * u + 65536; h.cap_list = 16 * u; h.cap_inst = u; u32 s = 1 << 18; while (s < h.cap_type * 2) s *= 2; h.mask = s - 1; h.stack = m.cpu ? 4 * STACK : STACK; h.cap_memo = s / 2 + 100000; // room for every thread to add one more after the table is half full
        char* src = m.alloc<char>(text.size()); m.put(src, text.data(), text.size()); h.src = src;
        h.tok = m.alloc<Tok>(h.cap_tok); h.ent = m.alloc<Ent>(h.cap_ent); h.tpar = m.alloc<TPar>(h.cap_tpar); h.par = m.alloc<Par>(h.cap_par); h.names = m.alloc<u32>(s);
        h.type = m.alloc<Type>(h.cap_type); h.memo = m.alloc<Memo>(h.cap_memo); h.memos = m.alloc<u32>(s); h.sel = m.alloc<u32>(h.cap_type); h.selargs = m.alloc<u32>(h.cap_type); h.types = m.alloc<u32>(s); h.list = m.alloc<u32>(h.cap_list); h.lists = m.alloc<u32>(s); h.inst = m.alloc<Inst>(h.cap_inst); h.insts = m.alloc<u32>(s);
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
    // Checks every static_assert that is not inside a class or template.
    bool asserts(u32& good, u32& wrong, u32& open_) {
        for (u32 k = 1; k < K_BUILTINS; k++) { Type t{}; t.k = k; Type* at = h.type + k; m.put(at, &t, 1); } set(C_TYPE, K_BUILTINS); set(C_LIST, 1); set(C_MEMO, 1); set(C_INST, 1); // the number of a basic type is its kind
        const std::vector<Ent> e = m.read(h.ent, count(C_ENT)); std::vector<u32> w; for (u32 i = 0; i < e.size(); i++) if (e[i].kind == E_ASSERT && e[i].parent < 0) w.push_back(i);
        u32* dw = m.alloc<u32>(w.size() + h.cap_inst); Note* dn = m.alloc<Note>(w.size()); good = wrong = open_ = 0; std::vector<Note> all(w.size()); std::vector<u32> left(w.size()); for (u32 i = 0; i < left.size(); i++) left[i] = i;
        for (waves = 0; !left.empty() && waves < 100; waves++) {
            const u32 ni = count(C_INST); std::vector<u32> q, now_; std::vector<Inst> in(1); if (ni > 1) in = m.read(h.inst, ni); auto ready = [&](u32 on) { return !on || in[on].status != I_NEW; }; // is what it waits for there?
            for (u32 i = 1; i < ni; i++) if (in[i].status == I_NEW && ready(in[i].on)) q.push_back(i);
            if (!q.empty()) { m.put(dw, q.data(), q.size()); m.each((u32)q.size(), InstJob{ d, dw }); if (!ok("internal error")) return false; }
            if (!q.empty()) in = m.read(h.inst, ni); const bool none = q.empty(); q.clear(); std::vector<u32> next; for (u32 i : left) if (ready(all[i].on)) { now_.push_back(i); q.push_back(w[i]); } else next.push_back(i);
            if (q.empty()) { if (none) break; continue; } // `none`: they all wait for each other
            m.put(dw, q.data(), q.size()); m.each((u32)q.size(), AssertJob{ d, dw, dn }); if (!ok("internal error")) return false;
            const std::vector<Note> r = m.read(dn, q.size()); for (u32 i = 0; i < q.size(); i++) { all[now_[i]] = r[i]; if (!r[i].state) next.push_back(now_[i]); } left = next;
        }
        for (u32 i : left) { Note n{}; n.state = 3; n.tok = n.of = e[w[i]].name; strcpy(n.msg, waves < 100 ? "this depends on itself" : "templates nested too deeply"); all[i] = n; }
        for (const Note& n : all) { if (n.state == 1) good++; else { (n.state == 2 ? wrong : open_)++; if (wrong + open_ <= show) { fprintf(stderr, "%s: %s\n", at(n.tok).c_str(), n.state == 2 ? "static_assert failed" : n.msg); if (n.tok != n.of) fprintf(stderr, "    needed by %s\n", at(n.of).c_str()); } } }
        return ok("internal error") && !wrong && !open_;
    }
};
