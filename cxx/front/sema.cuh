// What names and types mean: lookup, template arguments, choosing a specialization, constant expressions.
// Templates are kept as tokens. To use one, its tokens are read again with the parameters bound to arguments.
// Anything invalid sets `bad`; code that must survive that (SFINAE) saves and restores it.
#pragma once
#include "index.cuh"

struct Scope { i32 te; u32 ta; u32 cls; i32 ns; }; // where tokens are read: template entity and its arguments, class, namespace
enum NameKind : u32 { N_NONE, N_TYPE, N_VAL, N_NS, N_TMPL, N_ENT, N_DEP };
struct Name { u32 kind, t; i32 e; u32 cls, args; u64 at; u32 in; }; // t: type or value; e: entity; cls: class it was found in; args: bound template arguments
// cat: 0 temporary, 1 lvalue, 2 xvalue, 3 a template parameter standing for itself (t), 4 functions of one name (e, cls, args), 5 { ... } (e: its token, s, pk: where it was read)
struct Val { // lit: written as a number; n: its tree; decl: the type it was declared with, for decltype; loc: the local variable
    u32 t; u8 cat; bool known; i64 v; bool lit; u32 n; i32 e; u32 cls, args; int pk; const Scope* s; u32 decl, loc, fn;
    HD Val with(u32 x) const { Val r = *this; r.n = x; return r; }
};
static constexpr u32 MAXT = 32;                     // most template arguments or parameters at one place

struct Sema : Index {
    const char* msg; int packi; bool waiting, full, two; u32 ctad_np; bool ctad_skip_size; // two: a name was both a type and something else; ctad_np: number of class template params during CTAD; ctad_skip_size: constructor is a template (size param is constructor-level)
    u32 on; struct Seen { u32 p, end; Scope s; int packi; u32 type; Name n; } seen[16]; // on: the instance it waits for
    // While a function is written: emit: build its tree; cst: a constant is needed; throws_: 1 while noexcept(...) looks for calls that may throw, 2 if it found one
    bool emit, cst; u8 throws_; u32 locals, vars, nlocal, temps[64], ntemp, self, nn, nend, swtype, stop, in_enum, selfn, w_cls, vb_skip_local, label_head; i32 w_mem; i64 w_off; bool keep_list; int branch; i32 using_active[8]; u32 using_n; // locals: names that can be seen now; vars: all variables of the function; self: the class of `this`; label_head: labels in the function
    struct Keep { u32 locals, self, stop, swtype; int packi, branch; bool emit, cst; u8 throws_; };
    NI Keep outside(bool c) { const Keep k{ locals, self, stop, swtype, packi, branch, emit, cst, throws_ }; locals = self = stop = 0; packi = -1; branch = 0; emit = false; cst = c; throws_ = 0; return k; } // goes on reading somewhere else, where the names of this function mean nothing
    NI void back(const Keep& k) { locals = k.locals; self = k.self; stop = k.stop; swtype = k.swtype; packi = k.packi; branch = k.branch; emit = k.emit; cst = k.cst; throws_ = k.throws_; }
    // An array that is not on the stack, because a GPU thread has little of it. Each thread has its own room in graphics memory.
    char* room; u32 rtop; static constexpr u32 SPARE = 10240; // bytes that are always left, so that nothing is overwritten when the room is full
    template <class T, u32 N> struct Room {
        Sema& s; u32 at; T* p;
        HD explicit Room(Sema& x, bool zero = false) : s(x), at(x.rtop) { const u32 z = (u32)(sizeof(T) * N + 7) & ~7u; static_assert(sizeof(T) * N <= SPARE, "too large"); if (at + z + SPARE > x.D->room_size) { x.full = true; x.err(1, "nested too deeply"); p = (T*)(x.room + x.D->room_size - SPARE); } else { p = (T*)(x.room + at); x.rtop = at + z; } if (zero) for (u32 i = 0; i < N; i++) p[i] = T{}; }
        HD ~Room() { s.rtop = at; }
        Room(const Room&) = delete; Room& operator=(const Room&) = delete;
        HD operator T*() const { return p; }
    };
    using List32 = Room<u32, MAXT>;
    HD void start(Db* d, u32 i) { init(d, false); room = d->room + (size_t)(i % d->rooms) * d->room_size; rtop = 0; emit = cst = false; throws_ = 0; locals = vars = nlocal = ntemp = self = nn = nend = swtype = in_enum = selfn = w_cls = vb_skip_local = label_head = 0; w_mem = -1; w_off = 0; keep_list = false; branch = 0; msg = nullptr; packi = -1; waiting = full = two = false; ctad_np = 0; ctad_skip_size = false; on = 0; stop = 0; using_n = 0; for (Seen& c : seen) c.p = 0; }
    // GPU threads have a small stack. A thread that has used half of it does not go deeper: it asks for the constant or
    // alias it needs, stops, and is run again after another thread has worked that out. See Front::asserts.
    NI u32 used() const { volatile char c = 0; const char* a = (const char*)this; const char* b = (const char*)&c; (void)c; return (u32)(a > b ? a - b : b - a); }
    HD bool low() { if (!full && used() > D->stack / 4 * 3) full = true; return stopped(); } // full: this thread cannot go on at all
    HD bool stopped() const { return waiting || full; }
    NI bool later(i32 e, u32 cls, u32 args, u32 at) { // true: stop, the answer comes later or not at all
        if (stopped()) { err(at, "stopped"); return true; } if (used() < D->stack / 8 * 3) return false;
        const u32 id = mkinst(e, cls, args); const Inst& i = D->inst[id]; const u32 st = a_load(&i.status); a_fence();
        if (st == I_DEEP) { full = true; err(at, "nested too deeply"); } else if (st == I_ERROR) err(i.errtok, i.msg); else { waiting = true; // also if it was finished just now: the next wave finds the answer
            on = id; err(at, "waiting"); }
        return true;
    }
    HD u32 err(u32 p, const char* m) { if (!bad) { bad = p ? p : 1; msg = m; } return 0; }

    // ------------------------------------------------------------ building types
    NI u32 mkcv(u32 t, u32 q) {
        if (!q || !t) return t; const Type& x = ty(t);
        if (x.k == K_LREF || x.k == K_RREF || x.k == K_FUNC) return t;
        if (x.k == K_CV) return mk(K_CV, x.a, x.n | q);
        if (x.k == K_ARR || x.k == K_UARR) { Type y = x; y.a = mkcv(x.a, q); return mk(y); }
        return mk(K_CV, t, q);
    }
    NI u32 uncv(u32 t) { const Type& x = ty(t); if (x.k == K_CV) return x.a; if (x.k == K_ARR || x.k == K_UARR) { Type y = x; y.a = uncv(x.a); return mk(y); } return t; } // also for arrays of const
    HD u32 nocv(u32 t) const { return ty(t).k == K_CV ? ty(t).a : t; }
    HD u32 cvof(u32 t) const { while (ty(t).k == K_ARR || ty(t).k == K_UARR) t = ty(t).a; return ty(t).k == K_CV ? ty(t).n : 0; }
    HD u32 noref(u32 t) const { return ty(t).k == K_LREF || ty(t).k == K_RREF ? ty(t).a : t; }
    HD bool isref(u32 t) const { return ty(t).k == K_LREF || ty(t).k == K_RREF; }
    NI u32 mkptr(u32 t, u32 p) { return isref(t) ? err(p, "pointer to a reference") : mk(K_PTR, t); }
    NI u32 mkref(u32 t, bool r, u32 p) {
        const Type& x = ty(t); if (x.k == K_LREF) return t; if (x.k == K_RREF) return r ? t : mk(K_LREF, x.a);
        if (nocv(t) == K_VOID) return err(p, "reference to void");
        return mk(r ? K_RREF : K_LREF, t);
    }
    HD bool is_int(u32 t) const { const u32 k = ty(nocv(t)).k; return k >= K_BOOL && k <= K_ULLONG; }
    HD bool is_float(u32 t) const { const u32 k = ty(nocv(t)).k; return k >= K_FLOAT && k <= K_LDOUBLE; }
    HD bool is_arith(u32 t) const { return is_int(t) || is_float(t); }
    HD bool is_unsigned(u32 t) const { switch (ty(nocv(t)).k) { case K_BOOL: case K_UCHAR: case K_CHAR8: case K_WCHAR: case K_CHAR16: case K_CHAR32: case K_USHORT: case K_UINT: case K_ULONG: case K_ULLONG: case K_PTR: return true; } return false; }
    HD bool is_class(u32 t) const { return ty(nocv(t)).k == K_CLASS; }
    HD bool is_enum(u32 t) const { return ty(nocv(t)).k == K_ENUM; }
    HD bool is_scalar(u32 t) const { const u32 k = ty(nocv(t)).k; return is_arith(t) || k == K_PTR || k == K_ENUM || k == K_MEMPTR || k == K_NULLPTR; }
    HD static u32 bits_of(u32 k) { switch (k) { case K_BOOL: case K_CHAR: case K_SCHAR: case K_UCHAR: case K_CHAR8: return 1; case K_WCHAR: case K_CHAR16: case K_SHORT: case K_USHORT: return 2; case K_LLONG: case K_ULLONG: case K_DOUBLE: case K_LDOUBLE: case K_PTR: case K_NULLPTR: return 8; } return 4; }
    HD i64 fit(i64 v, u32 t) const { // the value after conversion to an integer type
        const u32 k = ty(nocv(t)).k; if (k == K_BOOL) return v != 0; if (k == K_ENUM) return v; const u32 b = bits_of(k); if (b == 8 || !is_int(t)) return v;
        const u64 m = ((u64)1 << (b * 8)) - 1; u64 u = (u64)v & m; if (!is_unsigned(t) && (u >> (b * 8 - 1))) u |= ~m; return (i64)u;
    }

    // ------------------------------------------------------------ entities
    // The class entity that stands for all declarations of a class: the one with a body, or the first.
    NI i32 canon(i32 e) const { i32 r = -1; for (i32 i = find(en(e).scope, en(e).h); i >= 0; i = en(i).next) if (en(i).kind == en(e).kind) { if (en(i).body) return i; if (r < 0 || i < r) r = i; } return r < 0 ? e : r; }
    HD Scope scope_of(i32 e, u32 cls, u32 args) const { if (cls && is_lambda(cls)) return Scope{ en(e).ntp ? e : -1, args, cls, outer(cls).ns }; return Scope{ en(e).ntp ? e : -1, args, cls, out_ns(e) }; }
    NI i32 out_ns(i32 e) const { // int A::B::f() { }: the names in it are looked for in namespace A::B
        i32 ns = en(e).ns; if (en(e).kind != E_OUTDEF || !en(e).name) return ns; u32 q = en(e).name; if (isp(q - 1, '~')) q--; u32 a = q;
        while (isp(a - 1, COLONS)) { u32 z = a - 2; if (isp(z, '>')) { int k = 0; for (;; z--) { if (isp(z, '>')) k++; else if (isp(z, '<') && !--k) { z--; break; } } } if (!isid(z)) break; a = z; }
        for (bool first = true; a < q; a += 2, first = false) { i32 f = -1; for (i32 o = ns;; o = en(o).ns) { for (i32 i = find(ns_scope(o), tk(a).h); i >= 0 && f < 0; i = en(i).next) if (en(i).kind == E_NS) f = i; if (f >= 0 || !first || o < 0) break; } if (f < 0) break; ns = f; }
        return ns;
    }
    NI u32 typedef_type(i32 e, u32 cls, u32 args) {
        if (const Memo* m = recall(e, cls, args)) return m->t; if (later(e, cls, args, en(e).name)) return 0;
        const Ent& x = en(e); Scope s = scope_of(e, cls, args); u32 p = x.type; const Keep k = outside(true); u32 t;
        if (x.flags & F_ALIAS) t = ptype(p, s);
        else { t = specs(p, s); if (t) { if (x.decl) p = x.decl; u32 nm = 0; t = declarator(p, t, s, nm); } }
        back(k); if (!bad && !stopped() && t) remember({ e, cls, args, t, 0, 0, 0 }); return t;
    }
    NI int using_packs(i32 e, const Scope& s) { // `using T::f...;`: how many names that is; -1 without a pack
        const u32 p = en(e).type; u32 q = p; while (!isp(q, ';') && !isp(q, ',') && tk(q).kind != T_EOF) { const u32 a = isp(q, '<') ? angles(q) : 0; q = a ? a : skip(q); } if (!isp(q - 1, DOTS)) return -1; const int c = pack_len(p, q, s); return c < 0 ? 0 : c;
    }
    NI Name classify(i32 e, u32 cls) {
        const Ent& x = en(e); Name n{ N_ENT, 0, e, cls, 0 };
        switch (x.kind) {
        case E_CLASS: { const i32 c = canon(e); n.e = c; if (en(c).flags & F_TEMPLATE) { n.kind = N_TMPL; return n; } n.kind = N_TYPE; n.t = mk(K_CLASS, (u32)c, 0, 0, cls); return n; }
        case E_ENUM: n.kind = N_TYPE; n.t = mk(K_ENUM, (u32)canon(e), 0, 0, cls); return n;
        case E_TYPEDEF: if (x.flags & F_TEMPLATE) { n.kind = N_TMPL; return n; } n.kind = N_TYPE; n.t = typedef_type(e, cls, 0); return n;
        case E_NS: n.kind = N_NS; return n;
        case E_NSALIAS: { u32 p = x.type; Scope s{ -1, 0, 0, x.ns }; return name(p, s); }
        case E_USING: { u32 p = x.type; Scope s{ -1, 0, cls, x.ns }; const int pk = packi, c = using_packs(e, s); if (!c) return { N_NONE, 0, -1, 0, 0 }; if (c > 0) packi = 0; Name r = name(p, s, true); packi = pk; r.at = x.scope; r.in = cls; return r; }
        case E_VAR: case E_FUNC: if (x.flags & F_TEMPLATE) n.kind = N_TMPL; return n;
        case E_CONCEPT: if (x.flags & F_TEMPLATE) { n.kind = N_TMPL; return n; } n.kind = N_ENT; return n;
        }
        return n;
    }
    // Picks from everything declared under one name. A type may share its name with a function (`struct stat`).
    NI Name choose(i32 head, u32 cls, bool type) {
        i32 t = -1, o = -1;
        for (i32 i = head; i >= 0; i = en(i).next) { const u32 k = en(i).kind; if (k == E_SPEC || k == E_VARSPEC || k == E_OUTDEF || k == E_USINGDIR || k == E_ASSERT || (en(i).flags & F_FULLSPEC)) continue; if (k == E_CLASS || k == E_ENUM || k == E_TYPEDEF) { if (t < 0 || k == E_TYPEDEF) t = i; } else if (k == E_FUNC && (en(i).flags & F_FRIEND) && en(i).parent >= 0 && !cls) continue; else if (o < 0 || (en(o).kind == E_USING && k != E_USING) || (k != E_USING && en(i).body && !en(o).body)) o = i; }
        two |= t >= 0 && o >= 0; const i32 e = type ? (t >= 0 ? t : o) : (o >= 0 ? o : t); return e < 0 ? Name{ N_NONE, 0, -1, 0, 0 } : classify(e, cls);
    }
    HD u64 ns_scope(i32 ns) const { return ns < 0 ? GLOBAL : en(ns).sub; }
    NI Name in_ns(u64 scope, u64 h, bool type, int depth = 0) {
        const i32 e = find(scope, h); if (e >= 0) { Name n = choose(e, 0, type); if (n.kind) return n; }
        if (depth < 4) for (i32 u = find(scope, H("using namespace")); u >= 0; u = en(u).next) {
            bool active = false; for (u32 k = 0; k < using_n; k++) if (using_active[k] == u) active = true; if (active) continue;
            u64 to = en(u).sub; if (!to) {
                if (using_n >= 8) continue; u32 p = en(u).type; const Scope s{ -1, 0, 0, en(u).ns }; using_active[using_n++] = u;
                const Name n = name(p, s); using_n--; if (n.kind != N_NS) continue; to = ns_scope(n.e);
            }
            Name n = in_ns(to, h, type, depth + 1); if (n.kind) return n;
        }
        return { N_NONE, 0, -1, 0, 0 };
    }
    NI Name member(u32 t, u64 h, bool type) {
        t = nocv(t); if (ty(t).dep) return { N_DEP, mk(K_DEP), -1, 0, 0 };
        if (ty(t).k == K_ENUM) { const i32 e = find(en(ty(t).a).sub, h); if (e >= 0) return { N_ENT, 0, e, ty(t).own, 0 }; for (i32 i = find(en(ty(t).a).scope, h); i >= 0; i = en(i).next) if (en(i).kind == E_ENUMR && en(i).aux == ty(t).a) return { N_ENT, 0, i, ty(t).own, 0 }; return { N_NONE, 0, -1, 0, 0 }; }
        if (ty(t).k != K_CLASS || !define(t)) return { N_NONE, 0, -1, 0, 0 };
        const i32 d = (i32)D->sel[t] - 1; const i32 e = find(en(d).sub, h); if (e >= 0) { Name n = choose(e, t, type); if (n.kind) return n; }
        if (h == en(d).h) return { N_TYPE, t, (i32)ty(t).a, ty(t).own, 0 }; // the class's own name
        for (i32 m = en(d).child; m >= 0; m = en(m).sib) if (en(m).kind == E_VAR && (en(m).flags & F_ANON) && !en(m).name) { const u32 u = var_type({ N_ENT, 0, m, t, 0 }); if (u && is_class(u)) { const Name r = member(u, h, type); if (r.kind && r.kind != N_TYPE) return r; } } // unnamed union
        u32 b[8]; const u32 n = bases(t, b); for (u32 i = 0; i < n; i++) { Name m = member(b[i], h, type); if (m.kind) return m; }
        return { N_NONE, 0, -1, 0, 0 };
    }
    u32 inbase = 0; // the class in a function whose base classes are read right now
    // Virtual bases are parsed and cached by vbase.cuh (vb_bases_v) so that their flags are kept too.
    NI u32 bases(u32 t, u32* b) { return vb_bases(t, b); }
    // ------------------------------------------------------------ template parameters and arguments
    HD const TPar& tp(i32 e, u32 i) const { return D->tpar[en(e).tp0 + i]; }
    // C++20 constrained template parameters (`template <Concept T>`) are recorded as value parameters whose
    // type token names the concept. Resolve that here, after every declaration has been read.
    NI i32 tp_concept(i32 e, u32 i) const {
        const TPar& P = tp(e, i);
        if (P.kind != 1 || !P.type || !isid(P.type) || is_builtin_type(P.type)) return -1;
        const u64 h = tk(P.type).h;
        for (i32 j = find(en(e).scope, h); j >= 0; j = en(j).next) if (en(j).kind == E_CONCEPT) return j;
        for (i32 ns = out_ns(e); ; ns = en(ns).ns) {
            for (i32 j = find(ns_scope(ns), h); j >= 0; j = en(j).next) if (en(j).kind == E_CONCEPT) return j;
            if (ns < 0) break;
        }
        return -1;
    }
    NI u32 tp_kind(i32 e, u32 i) const { return tp_concept(e, i) >= 0 ? 0 : tp(e, i).kind; }
    NI bool concept_ok_args(i32 c, u32 args) { // check a concept-id with its template arguments
        const Ent& ce = en(c); if (!ce.init) return true;
        if (ce.ntp) { if (!args || ln(args) != ce.ntp) return true; for (u32 i = 0; i < ce.ntp; i++) if (tp(c, i).pack) return true; }
        const u32 sb = bad; const char* sm = msg; bad = 0; const Keep k = outside(true);
        u32 rp = ce.init; const Val v = constant(rp, Scope{ ce.ntp ? c : -1, args, 0, ce.ns }, 1);
        back(k); const bool ok = !bad && v.known ? v.v != 0 : true; const bool stop = stopped(); bad = sb; msg = sm; return stop ? true : ok;
    }
    NI bool concept_ok(i32 c, u32 arg) { // check a single-parameter concept-id; unsupported constraints stay satisfied
        const Ent& ce = en(c); if (!ce.init || ce.ntp > 1) return true;
        if (ce.ntp == 1) { const TPar& cp = tp(c, 0); if (cp.kind != 0 || cp.pack) return true; return concept_ok_args(c, mklist(&arg, 1)); }
        return concept_ok_args(c, 0);
    }
    NI bool param(i32 e, u32 args, u64 h, Name& n) { // is h a template parameter of e?
        if (e < 0 || !args || !h) return false;
        for (u32 i = 0; i < en(e).ntp && i < ln(args); i++) if (tp(e, i).h == h) {
            u32 t = li(args, i); n = { N_TYPE, t, -1, 0, 0 }; if (!t) { n.kind = N_NONE; return true; }
            if (ty(t).k == K_PACK && packi >= 0) { if ((u32)packi >= ln(ty(t).list)) { n.kind = N_NONE; return true; } n.t = t = li(ty(t).list, packi); }
            if (ty(t).k == K_VALUE) n.kind = N_VAL; else if (ty(t).k == K_TMPL) { n.kind = N_TMPL; n.e = (i32)ty(t).a; n.cls = ty(t).own; } else if (ty(t).k == K_TPARAM || ty(t).k == K_DEP) { const u32 k = tp_kind(e, i); n.kind = k == 0 ? N_TYPE : k == 1 ? N_VAL : N_TMPL; }
            return true;
        }
        return false;
    }
    NI Name lookup_elab(u64 h, const Scope& s) { // elaborated class-key tag lookup: prefer tag entities over typedefs of the same name
        Name n{ N_NONE, 0, -1, 0, 0 }; if (param(s.te, s.ta, h, n)) return n;
        for (u32 c = s.cls; c; c = ty(c).own) {
            if (!D->sel[c]) continue; const i32 d = (i32)D->sel[c] - 1; i32 best = -1;
            for (i32 i = find(en(d).sub, h); i >= 0; i = en(i).next) {
                const u32 k = en(i).kind; if (k != E_CLASS && k != E_ENUM) continue;
                if (en(i).body) { best = i; break; } if (best < 0) best = i;
            }
            if (best >= 0) return classify(best, c);
        }
        for (i32 ns = s.ns;;) {
            const u64 scope = ns_scope(ns); i32 best = -1;
            for (i32 i = find(scope, h); i >= 0; i = en(i).next) {
                const u32 k = en(i).kind; if (k != E_CLASS && k != E_ENUM) continue;
                if (en(i).body) { best = i; break; } if (best < 0) best = i;
            }
            if (best >= 0) return classify(best, 0);
            if (ns < 0) break; ns = en(ns).ns;
        }
        return n;
    }
    NI Name lookup(u64 h, const Scope& s, bool type) {
        Name n{ N_NONE, 0, -1, 0, 0 }; if (param(s.te, s.ta, h, n)) return n;
        i32 ns = s.ns;
        for (u32 c = s.cls; c; c = ty(c).own) {
            if (is_lambda(c)) { if (is_local(c) && c != inbase) { n = member(c, h, type); if (n.kind) return n; } return captured(c, h, n) ? n : lookup(h, outer(c), type); } n = member(c, h, type); if (n.kind) return n; if (!D->sel[c]) return n;
            if (param((i32)D->sel[c] - 1, D->selargs[c], h, n)) return n;
        }
        for (;; ns = en(ns).ns) { n = in_ns(ns_scope(ns), h, type); if (n.kind) return n; if (ns < 0) break; }
        for (u32 l = locals; l; l = nd(l).b) if (nd(l).op == L_NS) { n = in_ns(ns_scope((i32)nd(l).c), h, type); if (n.kind) return n; } return n; // using namespace, inside this function
    }
    HD u32 expanded(u32 i, u32 q) const { // end of the list item at i if it has a `...` of its own, else 0. The packs in it are not those of the `...` around it
        bool d = false; while (i < q && !isp(i, ',') && !isp(i, '>') && !isp(i, ')') && !isp(i, '}')) { d |= isp(i, DOTS); const u32 a = isp(i, '<') && isid(i - 1) ? angles(i) : 0; i = a ? a : skip(i); } return d ? i : 0;
    }
    // Length of the packs used in tokens [p, q): -1 if there is none, -2 if a pack is not filled in yet.
    NI int pack_len(u32 p, u32 q, const Scope& s) {
        const int pk = packi; packi = -1; int r = -1; const u32 p0 = p;
        for (; p < q; p++) if (const u32 z = p > p0 && (isp(p - 1, ',') || isp(p - 1, '<') || isp(p - 1, '(') || isp(p - 1, '{')) ? expanded(p, q) : 0) p = z - 1; else if (isid(p) && !isp(p - 1, COLONS) && !isp(p - 1, '.')) {
            if (isk(p, h_sizeof) && isp(p + 1, DOTS)) { p += 4; continue; }
            if (const u32 l = locals ? find_local(tk(p).h) : 0) { if (nd(l).op == L_PACK) r = (int)nd(l).c; continue; }
            Name n; bool f = param(s.te, s.ta, tk(p).h, n); for (u32 c = s.cls; !f && c; c = ty(c).own) { if (is_lambda(c)) { const Scope o = outer(c); f = param(o.te, o.ta, tk(p).h, n); c = o.cls; if (!c || f) break; if (is_lambda(c)) continue; } f = D->sel[c] && param((i32)D->sel[c] - 1, D->selargs[c], tk(p).h, n); }
            if (!f || !n.t) continue; if (ty(n.t).k == K_PACK) r = (int)ln(ty(n.t).list); else if (ty(n.t).k == K_TPARAM && ty(n.t).n) { r = -2; break; }
        }
        packi = pk; return r;
    }
    HD u32 arg_end(u32 q, u32 end) const { for (; q < end && !isp(q, ',');) { const u32 a = isp(q, '<') && isid(q - 1) && !(locals && a_variable(q - 1)) ? angles(q) : 0; q = a ? a : skip(q); } return q; }
    HD bool a_variable(u32 q) const { const u32 l = find_local(tk(q).h); return l && (nd(l).op == L_VAR || nd(l).op == L_PACK) && !isp(q - 1, '.') && !isp(q - 1, ARROW) && !isp(q - 1, COLONS); }
    NI u32 one_arg(u32 p, u32 e, const Scope& s) {
        const u32 sb = bad; const char* sm = msg; bad = 0; u32 q = p;
        if (isid(p) || isp(p, COLONS)) { // a template used as an argument
            Name n = name(q, s, true); if (!bad && q == e && n.kind == N_TMPL) { bad = sb; msg = sm; return n.t ? n.t : mk(K_TMPL, (u32)n.e, 0, 0, n.cls); }
            bad = 0; q = p;
        }
        u32 t = ptype(q, s); if (!bad && t && q == e) { bad = sb; msg = sm; return t; }
        const u32 tb = bad; const char* tm = msg; bad = 0; q = p; const u32 ps = stop; stop = e; Val v = constant(q, s, 1); stop = ps;
        if (!bad && q == e) { bad = sb; msg = sm; if (v.t && ty(v.t).dep) return v.cat == 3 ? v.t : mk(K_DEP); if (v.known) return mkval(nocv(noref(v.t)), v.v); if (v.fn && ty(v.t).k == K_FUNC) return mkval(mk(K_PTR, v.t), (i64)mix(mix((u64)v.fn, v.cls), v.args)); return err(p, "template argument is not a constant"); }
        if (tb) { bad = tb; msg = tm; } else err(p, "template argument not understood"); return 0;
    }
    NI u32 args(u32& p, const Scope& s) { // p at '<'; the arguments as written
        const u32 end = angles(p); if (!end) return err(p, "template arguments not understood"); List32 a(*this); u32 n = 0; const int pk = packi;
        for (p++; p + 1 < end && !bad;) {
            const u32 e = arg_end(p, end - 1);
            if (isp(e - 1, DOTS)) {
                const int c = pack_len(p, e - 1, s);
                if (c == -2) { if (n < MAXT) { u32 t = one_arg(p, e - 1, s); a[n++] = t ? mk(K_EXPAND, t) : 0; } }
                else for (int i = 0; i < c && !bad; i++) { packi = i; if (n >= MAXT) { err(p, "too many template arguments"); break; } a[n++] = one_arg(p, e - 1, s); }
                packi = pk;
            } else { if (n >= MAXT) return err(p, "too many template arguments"); a[n++] = one_arg(p, e, s); }
            p = e + (isp(e, ',') ? 1 : 0);
        }
        p = end; return bad ? 0 : mklist(a, n);
    }
    // Fits written arguments to the parameters of e: collects packs, fills in defaults, converts values.
    NI u32 bind(i32 e, u32 given, u32 cls, u32 at) {
        const Ent& x = en(e); List32 a(*this); u32 g = 0; const u32 ng = given ? ln(given) : 0; if (x.ntp > MAXT) return err(at, "too many template parameters");
        for (u32 i = 0; i < x.ntp; i++) a[i] = 0;
        for (u32 i = 0; i < x.ntp; i++) {
            const TPar& P = tp(e, i);
            if (P.pack) { List32 b(*this); u32 n = 0; while (g < ng && n < MAXT) b[n++] = li(given, g++); a[i] = n == 1 && ty(b[0]).k == K_EXPAND && ty(ty(b[0]).a).k == K_TPARAM ? ty(b[0]).a : mk(K_PACK, 0, 0, mklist(b, n)); continue; }
            if (g < ng) { a[i] = li(given, g); if (ty(a[i]).k == K_EXPAND) a[i] = mk(K_DEP); else g++; }
            else {
                i32 d = e; if (!P.def) for (d = find(x.scope, x.h); d >= 0; d = en(d).next) if (en(d).kind == x.kind && en(d).ntp == x.ntp && tp(d, i).def) break;
                if (d < 0) return err(at, "too few template arguments");
                Scope s{ d, mklist(a, x.ntp), cls, x.ns }; const u32 b0 = tp(d, i).def; const Keep k = outside(true); a[i] = one_arg(b0, def_end(b0), s); back(k); if (!a[i]) return 0;
            }
            const u32 k = tp_kind(e, i);
            if (k == 1 && a[i] && ty(a[i]).k == K_VALUE) { // a value takes the type of its parameter
                a[i] = to_param(e, i, a, cls); if (!a[i]) return 0;
            } else if (k == 0 && ty(a[i]).k == K_VALUE) return err(at, "value where a type is expected");
            else if (k == 1 && ty(a[i]).k < K_VALUE) return err(at, "type where a value is expected");
        }
        if (g < ng) return err(at, "too many template arguments");
        return mklist(a, x.ntp);
    }
    NI u32 to_param(i32 e, u32 i, const u32* a, u32 cls) { // value a[i], converted to the type of parameter i
        if (!a[i] || ty(a[i]).k != K_VALUE) return a[i]; Scope s{ e, mklist(a, en(e).ntp), cls, en(e).ns }; u32 q = tp(e, i).type, nm = 0; const Keep k = outside(true); u32 t = specs(q, s); if (t) t = declarator(q, t, s, nm); back(k);
        if (!t) return 0; t = nocv(t); return t == K_AUTO || ty(t).dep ? a[i] : mkval(t, fit(ty(a[i]).val, t));
    }
    HD u32 def_end(u32 q) const { // end of a default argument: the ',' or '>' after it
        for (;; ) { if (isp(q, ',') || isp(q, '>') || tk(q).kind == T_EOF) return q; const u32 a = isp(q, '<') && isid(q - 1) ? angles(q) : 0; q = a ? a : skip(q); }
    }
    NI u32 holes(i32 e) { List32 a(*this); const u32 n = en(e).ntp < MAXT ? en(e).ntp : MAXT; for (u32 i = 0; i < n; i++) a[i] = mk(K_TPARAM, i, tp(e, i).pack); return mklist(a, n); } // parameters standing for themselves

    // Does pattern P fit type A? Fills b with what each parameter stands for.
    NI u32 spread(u32 l) { // arguments as they were written: packs are not one argument but many
        const u32 n = ln(l); u32 i = 0; while (i < n && ty(li(l, i)).k != K_PACK) i++; if (i == n) return l; List32 a(*this); u32 k = 0;
        for (i = 0; i < n; i++) { const Type x = ty(li(l, i)); const u32 m = x.k == K_PACK ? ln(x.list) : 1; for (u32 j = 0; j < m; j++) { if (k >= MAXT) { err(1, "too many template arguments"); return l; } a[k++] = x.k == K_PACK ? li(x.list, j) : li(l, i); } } return mklist(a, k);
    }
    NI bool unify(u32 P, u32 A, u32* b) {
        if (P == A && !ty(P).dep) return true; if (!P || !A) return false; const Type x = ty(P), y = ty(A);
        if (!x.dep) return false;
        switch (x.k) {
        case K_DEP: return true;
        case K_TPARAM:
            if (x.list) { if ((y.k != K_CLASS && y.k != K_TPARAM) || !y.list) return false; const u32 t = y.k == K_TPARAM ? mk(K_TPARAM, y.a) : mk(K_TMPL, y.a, 0, 0, y.own); // the parameter of another pattern, when two are compared
                if (b[x.a] && b[x.a] != t) return false; b[x.a] = t; return unify_list(x.list, spread(y.list), b); }
            if (b[x.a]) return b[x.a] == A || (ty(b[x.a]).k == K_VALUE && y.k == K_VALUE && ty(b[x.a]).val == y.val); b[x.a] = A; return true;
        case K_CV: { const u32 q = cvof(A); if ((q & x.n) != x.n) return false; const u32 r = q & ~x.n; return unify(x.a, mkcv(uncv(A), r), b); }
        case K_PTR: case K_LREF: case K_RREF: case K_UARR: return y.k == x.k && unify(x.a, y.a, b);
        case K_ARR: { if (x.own) { if (ctad_skip_size) { /* constructor-level template param: accept any size */ } else if (!unify(x.own, mkval(K_ULLONG, y.n), b)) return false; } else if (x.n != y.n) return false; return y.k == K_ARR && unify(x.a, y.a, b); } // own: the parameter in T[N]
        case K_MEMPTR: return y.k == K_MEMPTR && unify(x.a, y.a, b) && unify(x.own, y.own, b);
        case K_FUNC: return y.k == K_FUNC && x.n == y.n && unify(x.a, y.a, b) && unify_list(x.list, y.list, b);
        case K_CLASS: return y.k == K_CLASS && x.a == y.a && (x.own == y.own || unify(x.own, y.own, b)) && (x.list == y.list || unify_list(x.list, y.list, b));
        case K_PACK: return y.k == K_PACK && unify_list(x.list, y.list, b);
        }
        return false;
    }
    NI bool unify_list(u32 P, u32 A, u32* b) {
        const u32 n = P ? ln(P) : 0, m = A ? ln(A) : 0; u32 i = 0;
        for (; i < n; i++) {
            const u32 p = li(P, i);
            if (ty(p).k == K_EXPAND || (ty(p).k == K_TPARAM && ty(p).n)) {
                if (ty(p).k == K_TPARAM) { if (i >= m || b[p ? ty(p).a : 0]) return i < m && b[ty(p).a] == li(A, i); b[ty(p).a] = li(A, i); continue; } // a whole pack against a whole pack
                const u32 pat = ty(p).a; Packs w(*this, pat); u32 c = 0; if (!w.n) return true; // all packs of a pattern grow together
                for (; i < m; i++) { List32 t(*this); for (u32 j = 0; j < MAXT; j++) t[j] = w.has(j) ? 0 : b[j]; if (!unify(pat, li(A, i), t) || c >= MAXT) return false; w.take(t, c++); for (u32 j = 0; j < MAXT; j++) if (!w.has(j)) b[j] = t[j]; }
                for (int j = 0; j < w.n; j++) { const u32 pk = mk(K_PACK, 0, 0, mklist(w.got + j * MAXT, c)); if (b[w.at[j]] && b[w.at[j]] != pk) return false; b[w.at[j]] = pk; } return !bad;
            }
            if (i >= m || !unify(p, li(A, i), b)) return false;
        }
        return i >= m;
    }
    static constexpr int MAXP = 4; struct Packs { u64 own; int n, at[MAXP]; Room<u32, MAXP * MAXT> got; // the packs in a pattern before `...`, and what each gets
        NI Packs(Sema& s, u32 pat) : own(0), n(0), got(s) { s.pack_of(pat, own); for (u32 j = 0; j < MAXT; j++) if (has(j)) { if (n == MAXP) { s.err(1, "too many parameter packs in one pattern"); break; } at[n++] = (int)j; } }
        HD bool has(u32 j) const { return own >> j & 1; } HD void take(const u32* t, u32 c) { for (int j = 0; j < n; j++) got[j * MAXT + c] = t[at[j]]; }
    };
    NI void pack_of(u32 t, u64& own) const { const Type& x = ty(t); if (x.k == K_EXPAND) return; if (x.k == K_TPARAM && x.n) { own |= 1ull << x.a; return; } if (!x.dep || x.k == K_DEP) return; if (x.k != K_CLASS && x.k != K_ENUM && x.a) pack_of(x.a, own); if (x.list) for (u32 i = 0; i < ln(x.list); i++) { const Type& y = ty(li(x.list, i)); if (x.k == K_CLASS && y.k == K_TPARAM && y.n && i < en((i32)x.a).ntp && tp((i32)x.a, i).pack) continue; /* given as a whole */ pack_of(li(x.list, i), own); } if (x.own) pack_of(x.own, own); }
    HD u32 spec_args(i32 e) const { return en(e).kind == E_SPEC ? en(e).decl : en(e).aux; }

    // Of the specializations of template e that fit `args`, the most specialized one, or e itself. `out`: its own arguments.
    NI i32 specialize(i32 e, u32 args_, u32 cls, u32& out) {
        i32 best = -1; u32 bestp = 0; out = args_; const u32 kind = en(e).kind == E_CLASS ? E_SPEC : E_VARSPEC; const i32 key = e | PICK | EMIT; i32 any = find(en(e).scope, en(e).h); while (any >= 0 && (en(any).kind != kind || !spec_args(any))) any = en(any).next; if (any < 0) return e;
        if (const Memo* m = recall(key, cls, args_)) { out = m->cat; return (i32)m->t; } if (later(e | PICK, cls, args_, en(e).name)) return e; const Keep k = outside(true);
        for (i32 i = find(en(e).scope, en(e).h); i >= 0; i = en(i).next) {
            if (en(i).kind != kind || !spec_args(i)) continue;
            const u32 sb = bad; const char* sm = msg; bad = 0; const Ent& x = en(i); u32 p = spec_args(i); Scope s{ x.ntp ? i : -1, x.ntp ? holes(i) : 0, cls, x.ns };
            u32 P = args(p, s); if (P) P = bind(e, P, cls, spec_args(i)); bool ok = P && !bad; List32 b(*this, true); u32 a = 0;
            if (ok && !x.ntp) ok = P == args_;
            else if (ok) {
                ok = unify_list(P, args_, b); for (u32 j = 0; j < x.ntp && ok; j++) if (!b[j]) { if (tp(i, j).pack) b[j] = mk(K_PACK, 0, 0, mklist(b, 0)); else ok = false; }
                for (u32 j = 0; j < x.ntp && ok; j++) if (tp_kind(i, j) == 1) { b[j] = to_param(i, j, b, cls); ok = b[j] != 0; }
                if (ok) { a = mklist(b, x.ntp); s.ta = a; p = spec_args(i); u32 Q = args(p, s); if (Q) Q = bind(e, Q, cls, p); ok = Q == args_ && !bad; } // fill in and compare: this is where SFINAE happens
            }
            if (ok && x.req) { const u32 cb = bad; const char* cm = msg; bad = 0; u32 rq = x.req; const Val v = constant(rq, Scope{ x.ntp ? i : -1, a, cls, x.ns }, 1); ok = !bad && v.known ? v.v != 0 : true; bad = cb; msg = cm; if (stopped()) return e; }
            if (ok) for (u32 j = 0; j < x.ntp && !bad; j++) {
                const i32 c = tp_concept(i, j); if (c < 0 || !b[j]) continue;
                if (ty(b[j]).k == K_PACK) { const u32 l = ty(b[j]).list; for (u32 q = 0; q < ln(l); q++) if (!concept_ok(c, li(l, q))) { ok = false; break; } }
                else if (!concept_ok(c, b[j])) ok = false;
            }
            bad = sb; msg = sm; if (!ok) continue;
            if (best >= 0 && P == bestp) { if (!x.body || en(best).body) continue; } // declared more than once: the one with a body counts, in whatever order the threads added them
            else if (best >= 0) { List32 c(*this, true); if (en(best).ntp == 0) continue; if (x.ntp && !unify_list(bestp, P, c)) continue; }
            best = i; bestp = P; out = a;
        }
        back(k); if (best < 0) best = e; if (!stopped()) remember({ key, cls, args_, (u32)best, out, 0, 0 }); return best;
    }
    NI bool define(u32 t) { // finds the definition of a class type; false if there is none
        if (D->sel[t]) return true; const Type x = ty(t); if (x.k != K_CLASS || x.dep) return false;
        if (low()) { err(0, "templates nested too deeply"); return false; }
        u32 a = 0; i32 d = (i32)x.a; if (en(d).flags & F_TEMPLATE) d = specialize(d, x.list, x.own, a);
        if (stopped()) return false; if (!en(d).body) return false; D->selargs[t] = a; a_store(D->sel + t, (u32)d + 1); return true;
    }

    // ------------------------------------------------------------ names
    NI Name apply(Name n, u32& p, const Scope& s) { // p at '<'
        const u32 at = p; u32 a = args(p, s); if (bad) return { N_NONE, 0, -1, 0, 0 };
        if (n.t && n.e < 0) { Type d = ty(n.t); if (d.k == K_TPARAM) { d.list = a; return { N_TYPE, mk(d), -1, 0, 0 }; } return { N_DEP, mk(K_DEP), -1, 0, 0 }; }
        if (en(n.e).kind == E_FUNC) { n.kind = N_ENT; n.args = a; return n; }
        a = bind(n.e, a, n.cls, at); if (!a) return { N_NONE, 0, -1, 0, 0 };
        if (en(n.e).kind == E_CLASS) { n.t = mk(K_CLASS, (u32)n.e, 0, a, n.cls); n.kind = N_TYPE; return n; }
        if (en(n.e).kind == E_TYPEDEF) { if (low()) { err(at, "templates nested too deeply"); return { N_NONE, 0, -1, 0, 0 }; } n.t = typedef_type(n.e, n.cls, a); n.kind = n.t ? N_TYPE : N_NONE; return n; }
        n.kind = N_ENT; n.args = a; return n;
    }
    // The same name is often read again: as a template, then as a type, then in an expression. Without this memory
    // the work would multiply with every level of A<B<C<...>>>.
    NI Name name(u32& p, const Scope& s, bool type = false) {
        Seen& c = seen[(p * 7 + s.ta + s.cls * 3 + (u32)packi) & 15];
        if (c.p == p && c.s.te == s.te && c.s.ta == s.ta && c.s.cls == s.cls && c.s.ns == s.ns && c.packi == packi && (c.type == 2 || c.type == (u32)type)) { p = c.end; return c.n; }
        const u32 at = p, b = bad; const bool two0 = two; two = false; const Name n = read_name(p, s, type); const u32 which = two ? (u32)type : 2; two |= two0; if (!b && !bad && !stopped() && n.kind) c = { at, p, s, packi, which, n }; return n;
    }
    NI Name read_name(u32& p, const Scope& s, bool type) {
        Name cur{ N_NONE, 0, -1, 0, 0 }; bool first = true; const u32 at = p;
        if (isk(p, h_typename)) { p++; type = true; }
        if (isp(p, COLONS)) { cur = { N_NS, 0, -1, 0, 0 }; p++; first = false; }
        for (;;) {
            Name n{ N_NONE, 0, -1, 0, 0 };
            if (isk(p, h_template)) p++;
            if (first && isk(p, H("__make_integer_seq")) && isp(p + 1, '<')) { p++; n = int_seq(p, s); if (bad) return { N_NONE, 0, -1, 0, 0 }; }
            else if (first && isk(p, h_decltype)) { n = { N_TYPE, decl_type(p, s), -1, 0, 0 }; if (!n.t) return n; }
            else {
                if (!isid(p)) { err(p, "name expected"); return n; }
                u64 h = tk(p).h; const u32 a = isp(p + 1, '<') && h != h_operator ? angles(p + 1) : 0; const bool more = isp(p + 1, COLONS) || (a && isp(a, COLONS)); if (h == h_operator && !first) h = oper_name(p); else p++; // A::operator++
                if (first && locals) if (const u32 l = find_local(h)) { if (nd(l).op == L_USE) { n = classify((i32)nd(l).c, nd(l).d); } else if (nd(l).op != L_TYPE) { err(p - 1, "this name is a variable"); return n; } else n = { N_TYPE, nd(l).t, -1, 0, 0 }; }
                if (n.kind) {} else
                n = first ? lookup(h, s, type || more) : cur.kind == N_NS ? in_ns(ns_scope(cur.e), h, type || more) : cur.kind == N_TYPE ? member(cur.t, h, type || more) : cur.kind == N_DEP ? cur : n;
                if (bad) return { N_NONE, 0, -1, 0, 0 };
                if (n.kind == N_DEP) { if (a && isp(p, '<')) { args(p, s); if (bad) return n; } }
                else if (isp(p, '<') && a) {
                    if (n.kind == N_TYPE && n.e >= 0 && en(n.e).kind == E_CLASS && (en(n.e).flags & F_TEMPLATE)) { n.kind = N_TMPL; n.t = 0; n.cls = ty(nocv(n.t ? n.t : 1)).own; } // the class's own name with other arguments
                    if (n.kind == N_TMPL) n = apply(n, p, s); if (bad) return { N_NONE, 0, -1, 0, 0 };
                }
            }
            if (!n.kind) { err(p - 1, "this name is not declared"); p = at; return n; }
            if (isp(p, COLONS) && (isid(p + 1) || isp(p + 1, '~')) && n.kind != N_ENT && n.kind != N_VAL) { p++; cur = n; first = false; continue; }
            return n;
        }
    }
    NI u32 decl_type(u32& p, const Scope& s) { // decltype(...)
        const u32 q = p + 2, e = tk(p + 1).match; p = e + 1; if (isk(q, h_auto)) return K_DAUTO;
        u32 r = q; const u32 sb = bad; const char* sm = msg; bad = 0; Name n = isid(q) || isp(q, COLONS) ? name(r, s) : Name{ N_NONE, 0, -1, 0, 0 };
        if (!bad && r == e && n.kind == N_ENT && en(n.e).kind == E_VAR) { bad = sb; msg = sm; return var_type(n); }
        bad = sb; msg = sm; r = q; const bool em = emit, cs = cst; const u32 ps = stop; emit = cst = false; stop = 0; Val v = expr(r, s, 0); emit = em; cst = cs; stop = ps; if (bad || r != e) return err(q, "decltype not understood"); if (v.decl) return v.decl; if (ty(v.t).dep) return mk(K_DEP);
        return v.cat == 1 ? mkref(v.t, false, q) : v.cat == 2 ? mkref(v.t, true, q) : v.t;
    }

    // ------------------------------------------------------------ types
    NI u32 specs(u32& p, const Scope& s) { // the part of a type before * and &
        u32 cv = 0, b = 0, t = 0; int lg = 0; bool un = false, si = false, sh = false, i = false;
        for (;; p++) {
            if (isk(p, h_alignas) && isp(p + 1, '(')) { p = tk(p + 1).match; continue; }
            if (!isid(p) && !(isp(p, COLONS) && isid(p + 1) && !(b || t || un || si || lg || sh || i))) break; const u64 h = tk(p).h;
            if (h == h_const) cv |= 1; else if (h == h_volatile) cv |= 2;
            else if (is_spec(p)) { if (isk(p, h_explicit) && isp(p + 1, '(')) p = tk(p + 1).match; }
            else if (h == h_unsigned) un = true; else if (h == h_signed) si = true; else if (h == h_long) lg++; else if (h == h_short) sh = true; else if (h == h_int) i = true; else if (h == h___int64) { lg = 2; }
            else if (h == h_char) b = K_CHAR; else if (h == h_bool) b = K_BOOL; else if (h == h_void) b = K_VOID; else if (h == h_float) b = K_FLOAT; else if (h == h_double) b = K_DOUBLE; else if (h == h_auto) b = K_AUTO;
            else if (h == h_wchar_t) b = K_WCHAR; else if (h == h_char8_t) b = K_CHAR8; else if (h == h_char16_t) b = K_CHAR16; else if (h == h_char32_t) b = K_CHAR32;
            else if (h == h___int8) b = K_CHAR; else if (h == h___int16) b = K_SHORT; else if (h == h___int32) b = K_INT;
            else if (b || t || un || si || lg || sh || i) break;
            else if (h == h_class || h == h_struct || h == h_union || h == h_enum) {
                const i32 ld = local_def(p); if (ld >= 0) { t = local_type(p, s, ld); if (!t) return 0; continue; }
                p++; if (isk(p, h_class) || isk(p, h_struct)) p++;
                while (isk(p, h_alignas) && isp(p + 1, '(')) p = tk(p + 1).match + 1;
                if (isp(p, '{')) { Name n = lookup(mix(0xA0A0, p), s, true); if (n.kind != N_TYPE) return err(p, "unnamed type not found"); t = n.t; p = tk(p).match; continue; }
                Name n = isid(p) && !isp(p + 1, COLONS) ? lookup_elab(tk(p).h, s) : Name{ N_NONE, 0, -1, 0, 0 };
                if (n.kind == N_TYPE) p++; else n = name(p, s, true);
                if (n.kind != N_TYPE) return err(p, "type not found"); t = n.t;
                if (isp(p, ':') || isp(p, '{') || isk(p, h_final)) { while (!isp(p, '{')) p++; p = tk(p).match + 1; } p--;
            }
            else if (h == h___underlying_type) { u32 q = p + 2; t = ptype(q, s); if (!t) return 0; p = tk(p + 1).match; if (!ty(t).dep) { t = underlying(t); if (!t) return err(q, "not an enum"); } else t = mk(K_DEP); }
            else if (h == h_operator || h == h_sizeof || h == h_this || h == h_true || h == h_false || h == h_nullptr || h == h___nullptr || h == h_noexcept || h == h_alignof || h == h_static_cast || h == h_new) return err(p, "type expected");
            else { u32 q = p; Name n = name(q, s, true); if (bad) return 0; if (n.kind == N_TMPL && n.e >= 0 && en(n.e).kind == E_CLASS && (isid(q) || isp(q, '(') || isp(q, '{'))) { n.kind = N_TYPE; n.t = mk(K_TMPL, (u32)n.e, 0, 0, n.cls); } // its arguments follow from the value, see class_from
                if (n.kind != N_TYPE && n.kind != N_DEP) return err(p, "this is not a type"); t = n.t; if (!t) return err(p, "this is not a type"); p = q - 1; if (ty(t).k == K_DEP && n.kind == N_DEP) t = mk(K_DEP); }
        }
        if (b == K_CHAR) t = un ? K_UCHAR : si ? K_SCHAR : K_CHAR; else if (b == K_DOUBLE && lg) t = K_LDOUBLE; else if (b) t = b;
        else if (!t) { if (!(un || si || lg || sh || i)) return err(p, "type expected"); t = sh ? (un ? K_USHORT : K_SHORT) : lg > 1 ? (un ? K_ULLONG : K_LLONG) : lg ? (un ? K_ULONG : K_LONG) : un ? K_UINT : K_INT; }
        return mkcv(t, cv);
    }
    HD bool memptr_at(u32 p) const { // C::* or C<A>::*
        if (!isid(p) && !isp(p, COLONS)) return false; for (;;) { if (isp(p, COLONS)) { p++; if (isp(p, '*')) return true; continue; } if (!isid(p)) return false; p++; if (isp(p, '<')) { const u32 a = angles(p); if (!a) return false; p = a; } if (!isp(p, COLONS)) return false; }
    }
    NI u32 declarator_result(u32& p, u32 t, const Scope& s) { // the * and & after a type
        for (; t; ) {
            if (isp(p, '*')) { t = mkptr(t, p); p++; } else if (isp(p, '&')) { t = mkref(t, false, p); p++; } else if (isp(p, ANDAND)) { t = mkref(t, true, p); p++; }
            else if (isk(p, h_const)) { t = mkcv(t, 1); p++; } else if (isk(p, h_volatile)) { t = mkcv(t, 2); p++; }
            else if (memptr_at(p)) { u32 q = p; Name n{ N_NONE, 0, -1, 0, 0 }; u32 r = p; while (!(isp(r, COLONS) && isp(r + 1, '*'))) { const u32 a = isp(r, '<') ? angles(r) : 0; r = a ? a : r + 1; } n = name(q, s, true); if (bad || (n.kind != N_TYPE && n.kind != N_DEP) || q != r) return err(p, "class expected"); Type m{}; m.k = K_MEMPTR; m.a = t; m.own = nocv(n.t); t = mk(m); p = r + 2; }
            else break;
        }
        return t;
    }
    NI u32 declarator(u32& p, u32 t, const Scope& s, u32& nm) { // the part of a type around the name
        t = declarator_result(p, t, s); if (!t) return 0;
        u32 inner = 0;
        if (isp(p, '(') && (isp(p + 1, '*') || isp(p + 1, '&') || isp(p + 1, ANDAND) || memptr_at(p + 1) || isk(p + 1, h___cdecl) || isk(p + 1, h___stdcall) || isk(p + 1, h___fastcall) || isk(p + 1, h___vectorcall) || (isid(p + 1) && isp(p + 2, ')') && isp(p + 3, '(') && nm != 0xFFFFFFFFu && !is_builtin_type(p + 1) && in_name(p + 1, s)))) { inner = p + 1; if (isk(inner, h___cdecl) || isk(inner, h___stdcall) || isk(inner, h___fastcall) || isk(inner, h___vectorcall)) inner++; p = tk(p).match + 1; }
        else if (isp(p, DOTS) && nm != 0xFFFFFFFFu) { p++; if (isid(p) && !isp(p + 1, COLONS)) { nm = p; p++; } }
        else if (isid(p) && !isk(p, h_noexcept) && !isk(p, h_operator)) { nm = p; p++; if (isp(p, '<') && (isp(angles(p), '=') || isp(angles(p), '{') || isp(angles(p), ';'))) p = angles(p); }
        t = suffix(p, t, s); if (!t) return 0;
        if (inner) { u32 q = inner; t = declarator(q, t, s, nm); }
        return t;
    }
    HD bool in_name(u32 p, const Scope&) const { return isp(p - 2, COLONS) || true; }
    NI bool param_list(u32 p, u32 e, const Scope& s, u32* a, u32& n, u32& fl) { // the types of the parameters between ( and ), e: the ')'
        const int pk = packi; const u32 lo = locals; if (isk(p, h_void) && p + 1 == e) return true;
        for (; p < e && !bad;) {
            if (isp(p, DOTS)) { fl |= FF_ELLIPSIS; break; }
            u32 q = arg_end(p, e), z = p; for (; z < q && !isp(z, DOTS) && !isp(z, '='); z = skip(z)) if (isp(z, '<') && angles(z)) z = angles(z) - 1; int c = isp(z, DOTS) ? pack_len(p, z, s) : -1; if (c == -1 && isp(z, DOTS)) fl |= FF_ELLIPSIS;
            for (int i = 0; i < (c >= 0 ? c : 1) && !bad; i++) { if (c >= 0) packi = i; u32 r = p, nm = 0, x = specs(r, s); if (x) x = declarator(r, x, s, nm); if (!x) break; if (n >= MAXT) { err(p, "too many parameters"); break; } a[n++] = c == -2 ? mk(K_EXPAND, param_type(x)) : param_type(x); }
            packi = pk; p = q + (isp(q, ',') ? 1 : 0);
        }
        packi = pk; locals = lo; return !bad;
    }
    NI u32 suffix(u32& p, u32 t, const Scope& s) { // [N] and (parameters)
        if (isp(p, '[')) {
            const u32 e = tk(p).match; u32 q = p + 1; p = e + 1; Val v{ K_INT, 0, true, 0 }; if (q < e) { const u32 ps = stop; stop = 0; v = constant(q, s, 0); stop = ps; if (bad) return 0; } t = suffix(p, t, s); if (!t) return 0;
            if (nocv(t) == K_VOID || isref(t) || ty(t).k == K_FUNC || ty(t).k == K_UARR) return err(e, "array of this type"); if (q > e) return 0; if (isp(e - 1, '[')) return mk(K_UARR, t);
            if (ty(v.t).dep) { if (v.cat != 3) return mk(K_DEP); Type d{}; d.k = K_ARR; d.a = t; d.own = v.t; return mk(d); } if (!v.known || v.v <= 0) return err(e, "array length must be a positive constant"); return mk(K_ARR, t, (u32)v.v);
        }
        if (isp(p, '(')) {
            const u32 e = tk(p).match; List32 a(*this); u32 n = 0, fl = 0; if (!param_list(p + 1, e, s, a, n, fl)) return 0; p = e + 1;
            for (;; p++) { if (isk(p, h_const)) fl |= FF_CONST; else if (isk(p, h_volatile)) fl |= FF_VOLATILE; else if (isp(p, '&')) fl |= FF_LREF; else if (isp(p, ANDAND)) fl |= FF_RREF; else if (isk(p, h_noexcept)) { if (isp(p + 1, '(')) { u32 q = p + 2; Val v = constant(q, s, 0); if (bad) return 0; if (v.v) fl |= FF_NOEXCEPT; p = tk(p + 1).match; } else fl |= FF_NOEXCEPT; } else break; }
            if (ty(t).k == K_FUNC || ty(t).k == K_ARR) return err(e, "function returning an array or a function");
            return mk(K_FUNC, t, fl, mklist(a, n));
        }
        return t;
    }
    HD u32 param_type(u32 t) { const Type& x = ty(t); if (x.k == K_ARR || x.k == K_UARR) return mk(K_PTR, x.a); if (x.k == K_FUNC) return mk(K_PTR, t); return nocv(t); }
    NI u32 ptype(u32& p, const Scope& s) { // a type without a name, as in a template argument or a cast
        if (low()) { return err(p, "nested too deeply"); }
        u32 t = specs(p, s), nm = 0xFFFFFFFFu; const u32 q = p; if (t) t = declarator(p, t, s, nm); if (t && nm != 0xFFFFFFFFu) t = err(q, "unexpected name in a type"); return t;
    }
    NI u32 underlying(u32 t) { t = nocv(t); if (ty(t).k != K_ENUM) return 0; const Ent& e = en((i32)ty(t).a); if (!e.init) return K_INT; u32 p = e.init; Scope s{ -1, 0, ty(t).own, e.ns }; return nocv(ptype(p, s)); }
    HD bool in_parens(u32 init) const { return init && isp(init, '(') && !isp(init - 1, '='); } // T x(1);
    NI u32 counted(u32 t, u32 init, const Scope& s) { // T x[] = ...: the array gets as many items as it is given
        if (ty(nocv(t)).k != K_UARR) return t; const u32 el = ty(nocv(t)).a; u32 q = init; const bool br = isp(q, '{'); if (br && !(tk(q + 1).kind == T_STR && ty(nocv(el)).k <= K_CHAR32 && !is_ptr(el))) return mk(K_ARR, el, count_items(q, el, s)); q += br;
        const Val v = expr(q, s, 1); return !bad && v.t && is_arr(v.t) ? mk(K_ARR, el, ty(nocv(v.t)).n) : t;
    }
    HD bool arg_dep(u32 l) const { for (u32 i = 0; i < ln(l); i++) { const u32 t = li(l, i); if (t && ty(t).dep) return true; } return false; }
    NI u32 var_type(const Name& n) {
        const Ent& x = en(n.e); if (x.kind == E_ENUMR) return mk(K_ENUM, x.aux, 0, 0, n.cls); if (x.flags & F_LAMBDA) return (u32)la(n.cls, LA_CAPS);
        if ((x.flags & F_TEMPLATE) && n.args && arg_dep(n.args)) return mk(K_DEP);
        u32 a = n.args; i32 e = n.e; if (n.args && (x.flags & F_TEMPLATE)) e = specialize(n.e, n.args, n.cls, a);
        Scope s = scope_of(e, n.cls, a); u32 p = en(e).type, nm = 0; const Keep k = outside(true); u32 t = specs(p, s); if (t) { if (en(e).decl) p = en(e).decl; t = in_parens(en(e).init) ? declarator_result(p, t, s) : declarator(p, t, s, nm); } if (has_auto(t) && en(e).init) { u32 q = en(e).init; const bool br = isp(q, '{'); const Val v = expr(br ? ++q : q, s, 1); t = auto_type(t, v, en(e).name); } if (t && en(e).init) t = counted(t, en(e).init, s); if (t && ty(nocv(t)).k == K_TMPL) { Args a(*this); int m = 0; const u32 in = en(e).init; if (in && isp(in, '(') && !isp(in - 1, '=')) list(in + 1, tk(in).match, &s, a, m); else if (in) { u32 q = in; a[0] = isp(q, '{') ? listval(q, &s) : expr(q, s, 1); m = 1; } t = bad ? 0 : class_from(t, a, m, en(e).name); } back(k);
        if (t && (en(e).flags & F_CONSTEXPR)) t = mkcv(t, 1); return t;
    }
    NI Val var_value(const Name& n, u32 at) {
        const Ent& x = en(n.e);
        if ((x.flags & F_TEMPLATE) && n.args && arg_dep(n.args)) return { mk(K_DEP), 0, false, 0 };
        if (const Memo* m = recall(n.e, n.cls, n.args)) return { m->t, (u8)m->cat, m->known != 0, m->v }; if (later(n.e, n.cls, n.args, at)) return { 0, 0, false, 0 };
        Val v{ var_type(n), 1, false, 0 }; if (!v.t) return v; if (ty(v.t).dep) return v;
        if (low()) { err(at, "nested too deeply"); return v; }
        const Keep k = outside(true); const u32 ie = in_enum; in_enum = x.kind == E_ENUMR ? x.aux + 1 : 0;
        if (x.kind == E_ENUMR) { v.cat = 0; v.known = true; v.v = x.npar; if (x.init) { Scope s{ -1, 0, n.cls, (i32)x.aux }; u32 p = x.init; Val i = expr(p, s, 1); v.known = i.known; v.v += i.v; } }
        else if (cvof(v.t) & 1) {
            u32 a = n.args; i32 e = n.e; if (n.args && (x.flags & F_TEMPLATE)) e = specialize(n.e, n.args, n.cls, a);
            u32 p = en(e).init; Scope s = scope_of(e, n.cls, a);
            if (p && is_scalar(v.t)) { const bool br = isp(p, '{'); if (br) p++; if (br && isp(p, '}')) v.known = true; else { Val i = expr(p, s, 1); if (!bad) { if (i.t && ty(i.t).dep) v.t = mk(K_DEP); v.known = i.known; v.v = fit(i.v, v.t); } } }
        }
        back(k); in_enum = ie; if (!bad && !stopped()) remember({ n.e, n.cls, n.args, v.t, v.cat, v.known, v.v }); return v;
    }
#define GPU2EXE_WIN_ABI_SEMA
#include "win_abi.cuh"
#undef GPU2EXE_WIN_ABI_SEMA
#include "facts.cuh"
#include "call.cuh"
#include "expr.cuh"
#include "stmt.cuh"
#include "lambda.cuh"
#include "lists.cuh"
#include "vbase.cuh"
};
