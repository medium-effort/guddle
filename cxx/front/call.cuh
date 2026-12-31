    // Part of struct Sema: which function does a call mean? Deduction of template arguments, conversions, overloads.
    static constexpr int MAXA = 32; // most arguments of a call
    using Args = Room<Val, MAXA>;
    struct Pick { i32 e; u32 cls, args, pt; int n; short cost[MAXA + 1]; bool amb; };
    static constexpr int MAXH = 16; struct Set { i32 head[MAXH]; u32 cls[MAXH]; int n; u32 one, inh; bool whole; }; // inh: a bit for constructors that come from a base class
    // // functions of one name; each head starts a chain. one: a bit for each head that stands alone: a friend defined inside a class
    enum : int { NO = -1, PROMOTE = 16, CONVERT = 32, USER = 256, DOTDOT = 4096 };

    // ------------------------------------------------------------ signatures
    HD bool par_pack(const Par& x) const { return isp(x.te - 1, DOTS) || (x.te - 2 > x.ts && isp(x.te - 2, DOTS) && isid(x.te - 1)) || (x.te - 1 >= x.ts && isp(x.ts + 1, DOTS)); }
    NI u32 sig(i32 e, u32 cls, u32 a) { // parameter types as a list, or 0
        if (const Memo* m = recall(e | 0x20000000, cls, a)) return m->t; if (low()) return err(en(e).name, "nested too deeply");
        const Ent& x = en(e); List32 l(*this); u32 n = 0, fl = 0; const Keep k = outside(true);
        if (x.npar) { const u32 o = tk(D->par[x.par0].ts).encl; param_list(o + 1, tk(o).match, scope_of(e, cls, a), l, n, fl); } back(k); if ((x.flags & F_LAMBDA) && x.ntp) for (u32 i = 0, j = 0; i < n && j < ln(a); i++) if (has_auto(l[i])) { if (tp(e, j).pack) return err(x.name, "auto... is not supported yet"); l[i] = put_auto(l[i], li(a, j++)); }
        if (bad) return 0; const u32 r = mklist(l, n); if (!stopped()) remember({ e | 0x20000000, cls, a, r, 0, 0, 0 }); return r;
    }
    NI void push_params(i32 e, u32 list) { // the names of the parameters, for code that uses them
        const Ent& x = en(e); u32 k = 0; const int pk = packi;
        for (u32 i = 0; i < x.npar; i++) {
            const Par& P = D->par[x.par0 + i]; const bool pack = par_pack(P); u32 nm = 0; for (u32 q = P.ts; q < P.te; q++) { const u32 z = isp(q, '<') && isid(q - 1) ? angles(q) : 0; if (z) { q = z - 1; nm = 0; continue; } if (isp(q, '(') && (isp(q + 1, '*') || isp(q + 1, '&') || isp(q + 1, ANDAND) || memptr_at(q + 1))) { u32 r = q + 1; if (memptr_at(r)) { while (!(isp(r, COLONS) && isp(r + 1, '*'))) { const u32 a = isp(r, '<') ? angles(r) : 0; r = a ? a : r + 1; } r += 2; } else r++; while (isk(r, h_const) || isp(r, '*')) r++; nm = isid(r) ? r : 0; break; } if (isid(q)) nm = isp(q - 1, COLONS) ? 0 : q; if (isp(q, '(') && !(isp(q + 1, '*') || isp(q + 1, '&') || isp(q + 1, ANDAND))) q = tk(q).match; }
            if (nm && (is_builtin_type(nm) || (nm == P.ts && !pack))) nm = 0; if (nm && nm + 1 < P.te && !isp(nm + 1, '[') && !isp(nm + 1, ')') && !isp(nm + 1, ',')) nm = 0;
            if (!pack) { local(nm, k < ln(list) ? li(list, k) : 0, LF_PARAM); k++; continue; }
            const u32 rest = x.npar - i - 1, c = ln(list) - k > rest ? ln(list) - k - rest : 0; const u32 at = lnode(L_PACK, 0, nm, locals, c, 0); u32 last = 0;
            for (u32 j = 0; j < c; j++) { const u32 v = local(0, li(list, k++), LF_PARAM); if (last) D->node[last].next = v; else D->node[at].d = v; last = v; }
            D->node[at].b = locals; locals = at; // the pack hides its parts, which are still there to be destroyed
        }
        packi = pk;
    }
    HD bool has_auto(u32 t) const { for (;;) { const Type& x = ty(t); if (t == K_AUTO || t == K_DAUTO) return true; if (x.k != K_CV && x.k != K_PTR && x.k != K_LREF && x.k != K_RREF) return false; t = x.a; } }
    NI u32 result(i32 e, u32 cls, u32 a, bool body = true) { // what the function returns; `auto` is known after its body was read
        const Ent& x = en(e); if (x.flags & (F_CTOR | F_DTOR)) return K_VOID; u32 t; 
        if (const Memo* m = recall(e | RESULT, cls, a)) t = m->t;
        else {
            if (later(e | RESULT, cls, a, x.name)) return 0; if (low()) return err(x.name, "nested too deeply"); const u32 l = x.flags & F_TRAILING ? sig(e, cls, a) : 0; if (bad) return 0;
            const Keep k = outside(false); const Scope s = scope_of(e, cls, a); u32 p = x.type;
            if (x.flags & F_TRAILING) { push_params(e, l); if (cls && !(x.flags & F_FRIEND)) self = mkcv(cls, x.flags & F_CONST ? 1 : 0); t = ptype(p, s); } else if (x.flags & F_LAMBDA) t = K_AUTO; else { t = specs(p, s); if (t) t = declarator_result(p, t, s); if (t && !bad && isp(p, '(')) { const u32 sb = bad; const char* sm = msg; u32 q = p, nm = 0; const u32 ft = declarator(q, t, s, nm); if (ft && !bad && ty(nocv(ft)).k == K_FUNC) t = ty(nocv(ft)).a; else { bad = sb; msg = sm; } } }
            back(k); if (!t || bad) return 0; if (!stopped()) remember({ e | RESULT, cls, a, t, 0, 0, 0 });
        }
        if (!body || !has_auto(t)) return t; const u32 id = mkinst(e, cls, a); const Inst& i = D->inst[id]; const u32 st = a_load(&i.status); a_fence();
        if (st == I_DONE) return i.ret; if (st == I_DEEP) { full = true; return err(x.name, "nested too deeply"); } if (st == I_ERROR) return err(i.errtok, i.msg); waiting = true; on = id; return err(x.name, "waiting");
    }
    NI bool nothrow(i32 e, u32 cls, u32 a) {
        const Ent& x = en(e); if ((x.flags & F_NOEXCEPT) || ((x.flags & F_DTOR) && !x.bits)) return true; if (!x.bits) return false;
        const u32 l = sig(e, cls, a); if (bad) return false; const Keep k = outside(false); push_params(e, l); if (cls) self = mkcv(cls, x.flags & F_CONST ? 1 : 0);
        u32 p = x.bits; const Val v = constant(p, scope_of(e, cls, a), 0); back(k); return !bad && v.v;
    }

    // ------------------------------------------------------------ deduction
    NI bool deduce(u32 P, const Val& v, u32* b, bool fwd) { // one parameter; fwd: T&& may become a reference to an lvalue
        if (!ty(P).dep) return true; const Type x = ty(P); u32 A = v.t; if (x.k == K_DEP) return true;
        if (v.cat == 4) return true; // a set of functions says nothing
        if (v.cat == 5) { const u32 el = list_elem(P); return !el || !ty(el).dep || deduce_values(v, el, b); }
        if (x.k == K_LREF || x.k == K_RREF) { if (fwd && x.k == K_RREF && ty(x.a).k == K_TPARAM && !ty(x.a).list && v.cat == 1) { A = mkref(A, false, 0); return unify(x.a, A, b); } P = x.a; }
        else A = decay(A);
        if ((ty(P).k == K_ARR || ty(P).k == K_UARR) && (ty(A).k == K_ARR || ty(A).k == K_UARR)) A = mkcv(A, cvof(P));
        const u32 q = ty(P).k == K_CV ? ty(P).n : 0; if (q) { P = ty(P).a; A = mkcv(uncv(A), cvof(A) & ~q); } // the parameter may be more const
        List32 keep(*this); for (u32 i = 0; i < MAXT; i++) keep[i] = b[i]; if (unify(P, A, b)) return true;
        const Type p = ty(P), a = ty(A);
        if (p.k == K_PTR && a.k == K_PTR) { for (u32 i = 0; i < MAXT; i++) b[i] = keep[i]; const u32 z = ty(p.a).k == K_CV ? ty(p.a).n : 0; const u32 in = z ? ty(p.a).a : p.a, from = z ? mkcv(uncv(a.a), cvof(a.a) & ~z) : a.a; if (z && unify(in, from, b)) return true; for (u32 i = 0; i < MAXT; i++) b[i] = keep[i]; return up(in, from, b, keep); }
        for (u32 i = 0; i < MAXT; i++) b[i] = keep[i]; return up(P, A, b, keep);
    }
    NI bool up(u32 P, u32 A, u32* b, const u32* keep) { // a base class of the argument may fit
        A = nocv(A); if (ty(A).k != K_CLASS || !(ty(P).k == K_CLASS || (ty(P).k == K_TPARAM && ty(P).list)) || !define(A)) return false; u32 x[8]; const u32 n = bases(A, x);
        for (u32 i = 0; i < n; i++) { if (unify(P, x[i], b)) return true; for (u32 j = 0; j < MAXT; j++) b[j] = keep[j]; if (up(P, x[i], b, keep)) return true; } return false;
    }
    NI u32 infer(i32 e, u32 cls, u32 given, const Val* a, int n) { // all template arguments of function e for this call, or 0
        const Ent& x = en(e); if (x.ntp > MAXT) return 0; List32 b(*this, true), h(*this); const u32 ng = given ? ln(given) : 0; u32 g = 0; bool open = false; // open: explicit arguments for a pack, more may follow
        for (u32 i = 0; i < x.ntp && g < ng; i++) { if (tp(e, i).pack) { List32 c(*this); u32 k = 0; while (g < ng) c[k++] = li(given, g++); b[i] = mk(K_PACK, 0, 0, mklist(c, k)); open = true; } else { b[i] = li(given, g++); const u32 pk = tp_kind(e, i); const u32 k = ty(b[i]).k; if (pk == 0 ? k == K_VALUE || k == K_TMPL : pk == 1 ? k < K_VALUE : k != K_TMPL && k < K_TPARAM) return 0; } } if (g < ng) return 0;
        for (u32 i = 0; i < x.ntp; i++) if (b[i] && tp_kind(e, i) == 1 && ty(b[i]).k == K_VALUE) { b[i] = to_param(e, i, b, cls); if (!b[i]) return 0; }
        for (u32 i = 0; i < x.ntp; i++) h[i] = b[i] ? b[i] : mk(K_TPARAM, i, tp(e, i).pack);
        const u32 P = sig(e, cls, mklist(h, x.ntp)); if (!P) return 0; int k = 0; (void)open;
        for (u32 i = 0; i < ln(P); i++) {
            const u32 t = li(P, i); if (ty(t).k != K_EXPAND) { if (k < n && !deduce(t, a[k], b, true)) return 0; k++; continue; }
            if (i + 1 < ln(P)) continue; // a pack that is not last is not deduced
            const u32 pat = ty(t).a; Packs w(*this, pat); if (!w.n || bad) return 0; u32 c = 0;
            for (; k < n; k++) { List32 z(*this); for (u32 j = 0; j < MAXT; j++) z[j] = w.has(j) ? 0 : b[j]; if (!deduce(pat, a[k], z, true) || c >= MAXT) return 0; w.take(z, c++); for (u32 j = 0; j < MAXT; j++) if (!w.has(j)) b[j] = z[j]; }
            for (int j = 0; j < w.n; j++) if (!b[w.at[j]]) b[w.at[j]] = mk(K_PACK, 0, 0, mklist(w.got + j * MAXT, c));
        }
        for (u32 i = 0; i < x.ntp; i++) {
            const TPar& T = tp(e, i); const u32 pk = tp_kind(e, i); if (b[i]) { if (pk == 1 && ty(b[i]).k == K_VALUE) { b[i] = to_param(e, i, b, cls); if (!b[i]) return 0; } continue; } if (T.pack) { b[i] = mk(K_PACK, 0, 0, mklist(b, 0)); continue; }
            u32 d = T.def; i32 de = e; if (!d) for (i32 o = find(x.scope, x.h); o >= 0; o = en(o).next) if (o != e && en(o).kind == E_FUNC && en(o).ntp == x.ntp && en(o).npar == x.npar && tp(o, i).def) { d = tp(o, i).def; de = o; break; }
            if (!d) return 0; const Keep k2 = outside(true); const u32 v = one_arg(d, def_end(d), Scope{ de, mklist(b, x.ntp), cls, x.ns }); back(k2); if (!v || bad) return 0; b[i] = v; if (pk == 1) { b[i] = to_param(e, i, b, cls); if (!b[i]) return 0; }
        }
        for (u32 i = 0; i < x.ntp; i++) {
            const i32 c = tp_concept(e, i); if (c < 0 || !b[i]) continue;
            if (ty(b[i]).k == K_PACK) { const u32 l = ty(b[i]).list; for (u32 j = 0; j < ln(l); j++) if (!concept_ok(c, li(l, j))) return 0; }
            else if (!concept_ok(c, b[i])) return 0;
        }
        // `enable_if_t<..., int> = 0` and the like: the type of an unnamed value parameter must be valid too
        for (u32 i = 0; i < x.ntp; i++) if (T_is_value(e, i) && ty(b[i]).k == K_VALUE && !to_param(e, i, b, cls)) return 0;
        return mklist(b, x.ntp);
    }
    HD bool T_is_value(i32 e, u32 i) const { return tp_kind(e, i) == 1 && !tp(e, i).pack; }

    // ------------------------------------------------------------ conversions. The result is a cost: smaller is better, NO if impossible.
    NI int base_depth(u32 d, u32 b) { d = nocv(d); b = nocv(b); if (d == b) return 0; if (ty(d).k != K_CLASS || ty(b).k != K_CLASS || !define(d)) return -1; u32 x[8]; const u32 n = bases(d, x); for (u32 i = 0; i < n; i++) { const int k = base_depth(x[i], b); if (k >= 0) return k + 1; } return -1; }
    NI int rank(const Val& v, u32 to, bool user = true) { // user: conversions written by the user are allowed
        if (ty(to).dep || (v.t && ty(v.t).dep)) return 0; const Type T = ty(to);
        if (v.cat == 5) return rank_list(v, to);
        if (user && is_class(v.t) && is_lambda(nocv(v.t)) && as_pointer(v.t, noref(to))) return USER;
        if (v.cat == 4) { u32 f = nocv(noref(to)); if (ty(f).k == K_PTR || ty(f).k == K_MEMPTR) f = ty(f).a; Pick k; return ty(f).k == K_FUNC && by_type(v, f, k) ? 0 : NO; }
        if (T.k == K_LREF || T.k == K_RREF) {
            const u32 x = T.a, q = cvof(x), f = cvof(v.t); const u32 a = ty(v.t).k == K_FUNC ? v.t : uncv(v.t), b = uncv(x); const int d = a == b || (ty(b).k == K_UARR && ty(a).k == K_ARR && ty(a).a == ty(b).a) ? 0 : base_depth(a, b); const bool fn = ty(a).k == K_FUNC;
            if (d >= 0) { // the same class or a base
                const int c = (d ? CONVERT + d : 0) + (q != f ? 1 : 0); if (f & ~q) { return NO; }
                if (T.k == K_LREF) { if (v.cat == 1) return c; return q == 1 ? c + 2 : NO; }
                return v.cat != 1 ? c : fn ? c + 1 : NO;
            }
            if (T.k == K_LREF && q != 1) return user && is_class(v.t) ? conv_fn(v, to, nullptr) : NO;
            const int c = rank(v, b, user); return c < 0 ? NO : c + (T.k == K_LREF ? 2 : 0);
        }
        const u32 b = nocv(to), a = decay(v.t); const Type A = ty(a), B = ty(b); if (b == K_VOID) return a == K_VOID ? 0 : NO; if (a == K_VOID || B.k == K_ARR || B.k == K_UARR || B.k == K_FUNC) return NO; if (a == b) return 0;
        if (B.k == K_CLASS) { const int d = base_depth(a, b); if (d > 0) return CONVERT + d; if (!user) return NO; Pick k; const int c = ctor(b, &v, 1, k, false, false, false) ? USER + k.cost[0] : NO; const int f = A.k == K_CLASS ? conv_fn(v, to, nullptr) : NO; return c < 0 ? f : f < 0 || c < f ? c : f; }
        if (A.k == K_CLASS) return user ? conv_fn(v, to, nullptr) : NO;
        if (is_arith(b)) {
            if (B.k == K_BOOL && (A.k == K_PTR || A.k == K_MEMPTR || a == K_NULLPTR)) return CONVERT + 200; // pointer-to-bool is worse than any pointer conversion (including to void*), but still better than user conversions (USER = 256)
            u32 k = A.k; if (k == K_ENUM) { if (en((i32)A.a).flags & F_SCOPED) return NO; const u32 u = underlying(a); return b == u ? PROMOTE : b == (ty(u).k < K_INT ? K_INT : u) ? PROMOTE + 1 : CONVERT; } if (!is_arith(a)) return NO;
            const u32 pr = k == K_CHAR16 || k == K_WCHAR || (k >= K_BOOL && k < K_INT && k != K_CHAR32) ? K_INT : k == K_CHAR32 ? K_UINT : k == K_FLOAT ? K_DOUBLE : 0; return b == pr ? PROMOTE : CONVERT;
        }
        if (B.k == K_PTR) {
            if (a == K_NULLPTR || (v.known && !v.v && is_int(a) && v.cat == 0 && v.lit)) return CONVERT; if (A.k != K_PTR) return NO; const u32 x = A.a, y = B.a;
            if (cvof(x) & ~cvof(y)) return NO; const int q = cvof(x) != cvof(y); if (nocv(x) == nocv(y)) return q; if (nocv(y) == K_VOID) return CONVERT + 100 + q; if (ty(nocv(x)).k == K_FUNC && ty(nocv(y)).k == K_FUNC) { Type z = ty(nocv(x)); z.n &= ~FF_NOEXCEPT; return mk(z) == nocv(y) ? 1 : NO; }
            if (ty(nocv(x)).k == K_PTR && ty(nocv(y)).k == K_PTR) { Val in{ nocv(x), 0, false, 0 }; const int c = rank(in, nocv(y), false); return c == 1 && (cvof(y) & 1) ? 1 : NO; } // int** to const int* const*
            const int d = base_depth(x, y); return d > 0 ? CONVERT + d + q : NO;
        }
        if (B.k == K_MEMPTR && A.k == K_MEMPTR) { const Type f = ty(A.a), g = ty(B.a); if (A.a != B.a && !(f.k == K_FUNC && g.k == K_FUNC && f.a == g.a && f.list == g.list && (f.n & ~FF_NOEXCEPT) == g.n)) return NO; const int d = base_depth(B.own, A.own); return d < 0 ? NO : CONVERT + d; }
        if (B.k == K_MEMPTR) return a == K_NULLPTR || (v.known && !v.v && v.lit) ? CONVERT : NO; if (B.k == K_NULLPTR) return v.known && !v.v && v.lit ? CONVERT : NO; return NO;
    }
    NI bool narrows(const Val& v, u32 to) { // would { v } lose something as a `to`? Then it is an error
        const u32 a = decay(v.t), b = nocv(to), x = is_enum(a) ? underlying(a) : a; if (ty(b).k == K_BOOL && (ty(a).k == K_PTR || ty(a).k == K_MEMPTR)) return true; if (!is_arith(x) || !is_arith(b) || x == b) return false;
        if (is_float(b)) return is_float(x) ? ty(b).k == K_FLOAT && ty(x).k != K_FLOAT && !v.known : !v.known; if (is_float(x)) return true; if (v.known) return fit(v.v, b) != v.v || (v.v < 0 && is_unsigned(x) != is_unsigned(b)); if (ty(b).k == K_BOOL) return true;
        u32 al; const u32 sa = sizeof_type(x, 0, al), sb = sizeof_type(b, 0, al); return is_unsigned(b) ? !is_unsigned(x) || sb < sa : is_unsigned(x) ? sb <= sa : sb < sa;
    }
    NI int rank_list(const Val& v, u32 to) { // { ... } given to a parameter; v.e is its token
        if (const u32 el = list_elem(to)) return isref(to) && ty(to).k == K_LREF && cvof(ty(to).a) != 1 ? NO : rank_values(v, el); const u32 p = (u32)v.e, e = tk(p).match; u32 t = nocv(noref(to)); if (is_class(t) && takes_ctors(t)) { Pick k; if (list_ctor(t, v, k)) return USER + (ty(to).k == K_LREF ? 2 : 0); if (stopped()) return NO; } if (isref(to) && ty(to).k == K_LREF && cvof(ty(to).a) != 1) return NO; Args a(*this); int n = 0; const bool em = emit; emit = false; const u32 sb = bad; const char* sm = msg; bad = 0; const int pk = packi; packi = v.pk; list(p + 1, e, v.s, a, n); packi = pk; emit = em; const bool ok = !bad; bad = sb; msg = sm; if (!ok) return NO;
        const int l = ty(to).k == K_LREF ? 2 : 0; // T&& fits a new object better than const T&
        if (ty(t).k == K_ARR) { if ((u32)n > ty(t).n) return NO; int w = 0; for (int i = 0; i < n; i++) { const int c = rank(a[i], ty(t).a); if (c < 0 || narrows(a[i], ty(t).a)) return NO; if (c > w) w = c; } return w + l; }
        if (ty(t).k != K_CLASS) { if (n > 1) return NO; const int c = n ? rank(a[0], t) : 0; return c < 0 ? NO : c + l; } if (n == 1 && nocv(a[0].t) == t) return l; Pick k; if (ctor(t, a, n, k, true, false)) return USER + l; return aggregate(t) ? USER + l : NO;
    }
    NI int conv_fn(const Val& v, u32 to, Pick* out, bool expl = false) { // conversion functions of v's class and its bases
        int best = NO; bool amb = false; conv_in(nocv(v.t), v, to, out, best, amb, expl); return best;
    }
    NI void conv_in(u32 c, const Val& v, u32 to, Pick* out, int& best, bool& amb, bool expl) {
        const i32 d = def_of(c); if (d < 0) return;
        for (i32 i = find(en(d).sub, h_conv); i >= 0; i = en(i).next) {
            const Ent& x = en(i); if (x.kind != E_FUNC || ((x.flags & F_EXPLICIT) && !expl) || (cvof(v.t) & ~((x.flags & F_CONST ? 1u : 0u) | (x.flags & F_VOLATILE ? 2u : 0u)))) continue;
            const u32 sb = bad; const char* sm = msg; bad = 0; u32 a = 0; bool ok = true;
            if (x.flags & F_TEMPLATE) { List32 b(*this, true); const u32 P = result(i, c, holes(i)); ok = P && unify(noref(P), uncv(noref(to)), b); for (u32 j = 0; ok && j < x.ntp; j++) { if (!b[j] && tp(i, j).def) { b[j] = one_arg(tp(i, j).def, def_end(tp(i, j).def), Scope{ i, mklist(b, x.ntp), c, x.ns }); } ok = b[j] && !bad; } if (ok) for (u32 j = 0; j < x.ntp; j++) if (T_is_value(i, j) && ty(b[j]).k == K_VALUE && !to_param(i, j, b, c)) { ok = false; break; } if (ok) a = mklist(b, x.ntp); }
            if (ok) { const u32 r = result(i, c, a); if (r && !bad) { const Val z{ noref(r), (u8)(ty(r).k == K_LREF ? 1 : ty(r).k == K_RREF ? 2 : 0), false, 0 }; int k = rank(z, to, false); if (k >= 0) { k += USER + (cvof(v.t) != (x.flags & F_CONST ? 1u : 0u)); if (best < 0 || k < best) { best = k; if (out) { out->e = i; out->cls = c; out->args = a; out->pt = 0; out->n = 0; } } } } }
            bad = sb; msg = sm; if (stopped()) return;
        }
        u32 b[8]; const u32 n = bases(c, b); for (u32 i = 0; i < n; i++) conv_in(b[i], v, to, out, best, amb, expl);
    }

    // ------------------------------------------------------------ overloads
    NI bool cand(i32 e, u32 cls, u32 given, const Val* a, int n, const Val* obj, Pick& k, bool user = true) {
        const Ent& x = en(e); int need = 0; bool pack = false; for (u32 i = 0; i < x.npar; i++) { const Par& P = D->par[x.par0 + i]; if (par_pack(P)) pack = true; else if (!P.def) need++; }
        if (n < need && !defaults_elsewhere(e, n, cls)) return false; if (n > (int)x.npar && !pack && !(x.flags & F_ELLIPSIS)) return false; if (given && !(x.flags & F_TEMPLATE)) return false; if (low()) { err(x.name, "nested too deeply"); return false; }
        const u32 sb = bad; const char* sm = msg; bad = 0; k.e = e; k.cls = cls; k.args = 0; k.n = n; k.amb = false; const bool em = emit; emit = false; const int pk = packi; packi = -1; bool ok = true;
        if (x.flags & F_TEMPLATE) { k.args = infer(e, cls, given, a, n); ok = k.args && !bad; if (ok) { result(e, cls, k.args, false); ok = !bad; } }
        if (ok) { k.pt = sig(e, cls, k.args); ok = k.pt && !bad; }
        if (ok) for (int i = 0; i < n && ok; i++) { k.cost[i] = i < (int)ln(k.pt) ? rank(a[i], li(k.pt, i), user) : DOTDOT; ok = k.cost[i] >= 0 && !bad; }
        k.cost[n] = 0; if (ok && obj && !(x.flags & (F_STATIC | F_CTOR))) { const u32 q = (x.flags & F_CONST ? 1 : 0) | (x.flags & F_VOLATILE ? 2 : 0), o = cvof(obj->t); if (o & ~q) ok = false; else { const u32 dq = q & ~o; k.cost[n] = (dq & 1 ? 1 : 0) + (dq & 2 ? 1 : 0) + ((x.flags & F_LREF) && obj->cat != 1 ? (q == 1 ? 2 : -100) : 0) + ((x.flags & F_RREF) && obj->cat == 1 ? -100 : 0); } if (k.cost[n] < 0) ok = false; }
        emit = em; packi = pk; bad = sb; msg = sm; return ok && !stopped();
    }
    NI bool defaults_elsewhere(i32 e, int n, u32 cls) { // is e also declared with default values?
        const Ent& x = en(e); for (i32 o = find(x.scope, x.h); o >= 0; o = en(o).next) if (o != e && en(o).kind == E_FUNC && en(o).npar == x.npar && en(o).ntp == x.ntp && n < (int)x.npar && D->par[en(o).par0 + n].def) { const u32 sb = bad; const char* sm = msg; bad = 0; const bool same = sig(o, cls, holes(o)) == sig(e, cls, holes(e)) && !bad; if (stopped()) return false; bad = sb; msg = sm; if (same) return true; }
        return false;
    }
    NI u32 bare(u32 l) { List32 a(*this); const u32 n = ln(l); for (u32 i = 0; i < n && i < MAXT; i++) { const u32 t = li(l, i); a[i] = ty(t).k == K_EXPAND ? mk(K_EXPAND, uncv(noref(ty(t).a))) : uncv(noref(t)); } return mklist(a, n); }
    NI int better(const Pick& a, const Pick& b) { // 1: a is better, -1: b, 0: neither, 2: the same function twice
        bool x = false, y = false; for (int i = 0; i <= a.n; i++) { if (a.cost[i] < b.cost[i]) x = true; if (a.cost[i] > b.cost[i]) y = true; } if (x != y) return x ? 1 : -1; if (x) return 0;
        const Ent &p = en(a.e), &q = en(b.e); const bool t = p.flags & F_TEMPLATE, u = q.flags & F_TEMPLATE; if (t != u) return t ? -1 : 1;
        if (!t) { if (a.pt == b.pt) { if (a.cls != b.cls) { if (derives(a.cls, b.cls)) return 1; if (derives(b.cls, a.cls)) return -1; } return 2; } return 0; }
        const u32 sb = bad; bad = 0; const u32 P = sig(a.e, a.cls, holes(a.e)), Q = sig(b.e, b.cls, holes(b.e)); bad = sb; if (!P || !Q) return 0; if (P == Q && p.ntp == q.ntp && p.scope == q.scope) return 2;
        const u32 pb = bare(P), qb = bare(Q); List32 m(*this, true), w(*this, true); const bool ab = unify_list(qb, pb, m), ba = unify_list(pb, qb, w); if (ab != ba) return ab ? 1 : -1; // more specialized
        if (ln(P) == ln(Q)) { int pc = 0, qc = 0; for (u32 i = 0; i < ln(P); i++) { const Type& p = ty(li(P, i)), q = ty(li(Q, i)); if (p.k == K_LREF || p.k == K_RREF) pc += (int)cvof(p.a); if (q.k == K_LREF || q.k == K_RREF) qc += (int)cvof(q.a); } if (pc != qc) return pc > qc ? 1 : -1; } // const T& is more specialized than T& for const arguments
        if (ln(P) && ln(Q)) { const u32 c = ty(li(P, ln(P) - 1)).k, d = ty(li(Q, ln(Q) - 1)).k; if ((c == K_EXPAND) != (d == K_EXPAND)) return c == K_EXPAND ? -1 : 1; } return 0;
    }
    NI bool choose_fn(const Set& s, u32 given, const Val* a, int n, const Val* obj, Pick& best, bool noexpl = false, bool user = true) {
        bool any = false; for (int h = 0; h < s.n; h++) for (i32 i = s.head[h]; i >= 0; i = en(i).next) {
            if (i != s.head[h] && (s.one >> h & 1)) break; if (s.whole && !takes_list(i)) continue; if (s.inh >> h & 1) { const int w = kind_of(i, s.cls[h]); if (w >= 0) continue; } if (en(i).kind != E_FUNC || (en(i).flags & F_FULLSPEC) || ((en(i).flags & F_FRIEND) && en(i).parent >= 0 && !(s.one >> h & 1)) || (noexpl && explicit_(i, s.cls[h]))) continue; Pick k; if (!cand(i, s.cls[h], given, a, n, obj, k, user)) { if (stopped()) return false; continue; }
            if (!any) { best = k; any = true; continue; } const int c = better(k, best); if (c == 1) best = k; else if (c == 0) best.amb = true; else if (c == 2 && en(k.e).body && !en(best.e).body) { const bool am = best.amb; best = k; best.amb = am; }
        }
        return any;
    }
    NI bool explicit_(i32 e, u32 cls) { const Ent& x = en(e); if (x.flags & F_EXPLICIT) return true; (void)cls; return false; } // explicit(condition) is checked by the caller through SFINAE overloads
    NI void add_head(Set& s, i32 e, u32 cls, bool one = false) { if (e < 0) return; for (int i = 0; i < s.n; i++) if (s.head[i] == e && (s.one >> i & 1) == (u32)one && s.cls[i] == cls) return; if (s.n >= MAXH) { full = true; err(1, "this name comes from too many classes or namespaces"); return; } if (one) s.one |= 1u << s.n; s.head[s.n] = e; s.cls[s.n++] = cls; }
    NI void all_of(Set& s, const Name& n, u64 h) { if (n.at) in_scope(s, n.at, h, n.in); else in_scope(s, n.cls ? en(def_of(n.cls)).sub : en(n.e).scope, h, n.cls); } // every function that this name can mean
    NI void in_scope(Set& s, u64 scope, u64 h, u32 cls, int depth = 0) { // functions h in this namespace or class, also those brought in by `using`
        const i32 e = find(scope, h); bool f = false; for (i32 i = e; i >= 0; i = en(i).next) { if (en(i).kind == E_FUNC) f = true; if (en(i).kind == E_USING && depth < 4) { const Scope us{ -1, 0, cls, en(i).ns }; const int pk = packi, c = using_packs(i, us); for (int j = 0; j < (c < 0 ? 1 : c); j++) { if (c >= 0) packi = j; u32 p = en(i).type; const Name n = name(p, us, false); if (n.kind == N_ENT || n.kind == N_TMPL) in_scope(s, en(n.e).scope, h, n.cls, depth + 1); } packi = pk; } } if (f) add_head(s, e, cls);
        if (!cls && depth < 4) for (i32 u = find(scope, H("using namespace")); u >= 0; u = en(u).next) if (en(u).sub) in_scope(s, en(u).sub, h, 0, depth + 1);
    }
    NI void near_(Set& s, u32 t, u64 h, int depth = 0) { // functions in the namespaces that belong to an argument's type
        for (;;) { t = nocv(noref(t)); const u32 k = ty(t).k; if (k == K_PTR || k == K_ARR || k == K_UARR) t = ty(t).a; else break; } const Type x = ty(t); if ((x.k != K_CLASS && x.k != K_ENUM) || depth > 2) return;
        in_scope(s, ns_scope(en((i32)x.a).ns), h, 0); if (x.k == K_CLASS) { if (def_of(t) >= 0) { u32 b[8]; const u32 n = bases(t, b); for (u32 i = 0; i < n; i++) near_(s, b[i], h, depth + 1);
            for (i32 f = find(ns_scope(en((i32)x.a).ns), h); f >= 0; f = en(f).next) if ((en(f).flags & F_FRIEND) && en(f).parent == def_of(t)) add_head(s, f, nocv(t), true); } if (x.list) for (u32 i = 0; i < ln(x.list); i++) if (li(x.list, i)) near_(s, li(x.list, i), h, depth + 1); }
    }
    NI bool by_type(const Val& v, u32 f, Pick& k) { // the function of a set that has exactly this type
        Room<Set, 1> s_(*this, true); Set& s = s_[0]; if (v.cls) { const i32 d = def_of(v.cls); if (d >= 0) in_scope(s, en(d).sub, en(v.e).h, v.cls); } else in_scope(s, en(v.e).scope, en(v.e).h, 0); Args a(*this); const Type F = ty(f); const int n = (int)ln(F.list); if (n > MAXA) return false; for (int i = 0; i < n; i++) { const u32 t = li(F.list, i); a[i] = Val{ noref(t), (u8)(ty(t).k == K_LREF ? 1 : ty(t).k == K_RREF ? 2 : 0), false, 0 }; }
        for (int h = 0; h < s.n; h++) for (i32 i = s.head[h]; i >= 0; i = en(i).next) { if (en(i).kind != E_FUNC || !cand(i, s.cls[h], v.args, a, n, nullptr, k) || k.pt != F.list || (v.cls && !(en(i).flags & F_STATIC) && !(en(i).flags & F_CONST) != !(F.n & FF_CONST))) continue; const u32 r = result(k.e, k.cls, k.args); if (r == F.a) return true; } return false;
    }
    // A constructor of class t for these arguments. list: written with braces; expl: explicit ones allowed too.
    NI bool ctor(u32 t, const Val* a, int n, Pick& k, bool list_, bool expl, bool user = true) { // user: false while a conversion is looked for, so that it does not need another one
        (void)list_; const i32 d = def_of(t); if (d < 0) { err(1, "class without a definition"); return false; } Room<Set, 1> s_(*this, true); Set& s = s_[0]; add_head(s, find(en(d).sub, h_ctor), nocv(t));
        if (n && !inherited(s, t, 0)) return false; return choose_fn(s, 0, a, n, nullptr, k, !expl, user) && !k.amb;
    }
    NI bool inherited(Set& s, u32 t, int depth) { // using Base::Base;
        const i32 d = def_of(t); if (d < 0 || depth > 8) return true;
        for (i32 m = find(en(d).sub, h_inherit); m >= 0; m = en(m).next) {
            u32 b[8], want = 0; const u32 nb = bases(nocv(t), b); const u64 h = tk(en(m).name).h; for (u32 i = 0; i < nb; i++) if (en((i32)ty(b[i]).a).h == h) want = b[i];
            if (!want) { const Name q = lookup(h, Scope{ en(d).ntp ? d : -1, D->selargs[nocv(t)], nocv(t), en(d).ns }, true); want = q.kind == N_TYPE ? nocv(q.t) : 0; } if (bad) return false;
            if (want && def_of(want) >= 0) { const int k0 = s.n; add_head(s, find(en(def_of(want)).sub, h_ctor), want); if (s.n > k0) s.inh |= 1u << k0; if (!inherited(s, want, depth + 1)) return false; }
        }
        return true;
    }
    NI bool own_ctors(u32 t) { const i32 d = def_of(t); return d >= 0 && find(en(d).sub, h_ctor) >= 0; }
    NI bool takes_ctors(u32 t) { const i32 d = def_of(t); return d >= 0 && (find(en(d).sub, h_ctor) >= 0 || find(en(d).sub, h_inherit) >= 0); }
    NI bool aggregate(u32 t) { const i32 d = def_of(t); if (d < 0 || takes_ctors(t) || poly(t) || has_vbases(t)) return false; return true; }
