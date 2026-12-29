    // ------------------------------------------------------------ std::initializer_list and typeid (part of Sema)
    // Many small steps in a row, as a balanced tree: a long list must not become a deep one.
    struct Steps { u32 part[24]; };
    HD void step_in(Steps& x, u32 code) { if (!code) return; u32 i = 0; for (; i < 23 && x.part[i]; i++) { code = comma(x.part[i], code); x.part[i] = 0; } x.part[i] = code; }
    HD u32 steps(Steps& x) { u32 r = 0; for (int i = 23; i >= 0; i--) if (x.part[i]) r = comma(r, x.part[i]); return r; }

    HD u32 list_elem(u32 t) const { if (!t) return 0; const Type x = ty(nocv(noref(t))); return x.k == K_CLASS && x.list && en((i32)x.a).h == H("initializer_list") && en((i32)x.a).parent < 0 ? li(x.list, 0) : 0; } // T of initializer_list<T>, or 0
    NI u32 list_of(u32 t, u32 at) { // std::initializer_list<t>
        const i32 s = find(GLOBAL, H("std")); const Name n = s >= 0 ? in_ns(en(s).sub, H("initializer_list"), true) : Name{ N_NONE, 0, -1, 0, 0 }; if (n.kind != N_TMPL) return err(at, "#include <initializer_list> is missing"); return mk(K_CLASS, (u32)n.e, 0, mklist(&t, 1));
    }
    template <class F> HD void each_value(const Val& l, F f) { // the values in { }, one at a time, with packs written out
        u32 p = (u32)l.e + 1; const u32 e = tk((u32)l.e).match, ps = stop; const int pk = packi; stop = 0;
        while (p < e && !bad) {
            const u32 q = arg_end(p, e); const bool x = isp(q - 1, DOTS); packi = l.pk; const int c = x ? pack_len(p, q - 1, *l.s) : 1; if (c < 0) { err(p, "this list is not supported here"); break; }
            for (int i = 0; i < c && !bad; i++) { packi = x ? i : l.pk; u32 r = p; stop = x ? q - 1 : q; const Val v = isp(r, '{') ? listval(r, l.s) : expr(r, *l.s, 1); if (!bad && r != stop) err(r, "',' expected"); if (!bad) f(v); }
            p = q + (isp(q, ',') ? 1 : 0);
        }
        stop = ps; packi = pk;
    }
    NI u32 list_type(const Val& l, u32 at) { // auto x = { ... }
        u32 r = 0; const bool em = emit; emit = false; each_value(l, [&](const Val& v) { const u32 d = v.cat == 5 || !v.t ? 0 : decay(v.t); if (!d || (r && r != d)) err(at, "the values in { } need the same type"); r = d; }); emit = em; if (!bad && !r) return err(at, "auto needs a value"); return bad ? 0 : list_of(r, at);
    }
    NI int rank_values(const Val& l, u32 el) { // the cost of the worst value
        int w = 0; const bool em = emit; emit = false; const u32 sb = bad; const char* sm = msg; bad = 0; each_value(l, [&](const Val& v) { const int c = w < 0 ? NO : rank(v, el); w = c < 0 ? NO : c > w ? c : w; }); emit = em; if (stopped()) return NO; const bool ok = !bad; bad = sb; msg = sm; return ok ? w : NO;
    }
    NI bool deduce_values(const Val& l, u32 el, u32* b) { bool ok = true; each_value(l, [&](const Val& v) { if (ok && v.cat != 5) ok = deduce(el, v, b, false); }); return ok && !bad; }
    HD bool takes_list(i32 e) const { const Ent& x = en(e); if (!x.npar) return false; const Par& P = D->par[x.par0]; for (u32 q = P.ts; q < P.te; q++) if (isk(q, H("initializer_list"))) return true; return false; }
    // Constructors that take the whole list go before all others.
    NI bool list_ctor(u32 t, const Val& l, Pick& k) { const i32 d = def_of(t); if (d < 0 || tk((u32)l.e).match == (u32)l.e + 1) return false; Set s{}; s.whole = true; add_head(s, find(en(d).sub, h_ctor), nocv(t)); if (!inherited(s, t, 0)) return false; return choose_fn(s, 0, &l, 1, nullptr, k) && !k.amb; }
    NI u32 build_values(u32 to, u32 t, u32 el, const Val& l, u32 at) { // the values go into an array; the object is two pointers
        const u32 E = nocv(el); u32 n = 0; { const bool em = emit; emit = false; each_value(l, [&](const Val&) { n++; }); emit = em; } if (bad || !emit) return 0; const bool stay = keep_list; keep_list = false; u32 code = 0, first = num(mk(K_PTR, mkcv(E, 1)), 0), last = first;
        if (n) {
            const u32 A = mk(K_ARR, E, n); u32 o; if (stay) { o = hidden(A, trivial(E, F_DTOR) ? 0 : LF_DTOR); nd(o).b = locals; locals = o; } else o = temp(A);
            Steps st{}; u32 i = 0; each_value(l, [&](const Val& v) { step_in(st, build(item_at(use(o), E, i++), E, &v, 1, 3, at)); }); code = steps(st); if (!stay) code = built(o, code); first = addr(item_at(use(o), E, 0), E); last = addr(item_at(use(o), E, n), E);
        }
        const i32 m = next_field(en(def_of(t)).child), m2 = m < 0 ? -1 : next_field(en(m).sib); if (bad || m2 < 0) return err(at, "this initializer_list is not supported"); const u32 pt = mk(K_PTR, mkcv(E, 1));
        return comma(comma(code, assign(node(X_FIELD, pt, to, (u32)m), first)), assign(node(X_FIELD, pt, to, (u32)m2), last));
    }
    NI Name int_seq(u32& p, const Scope& s) { // __make_integer_seq<S, T, N> is S<T, 0, 1, ..., N - 1>; p at '<'
        const u32 at = p, a = args(p, s); Name r{ N_DEP, mk(K_DEP), -1, 0, 0 }; if (bad) { r.kind = N_NONE; return r; } if (ln(a) != 3) { err(at, "wrong number of template arguments"); r.kind = N_NONE; return r; }
        const Type S = ty(li(a, 0)), N = ty(li(a, 2)); if (S.dep || ty(li(a, 1)).dep || N.dep || S.k != K_TMPL || N.k != K_VALUE) return r; Room<u32, 1000> v(*this); if (N.val < 0 || N.val > 1000) { err(at, "a sequence of more than 1000 numbers is not supported"); r.kind = N_NONE; return r; }
        for (u32 i = 0; i < (u32)N.val; i++) v[i] = mkval(nocv(li(a, 1)), i); const u32 two_[2] = { li(a, 1), mk(K_PACK, 0, 0, mklist(v, (u32)N.val)) }; r.kind = N_TYPE; r.t = mk(K_CLASS, S.a, 0, mklist(two_, 2), S.own); return r;
    }

    NI Val typeid_(u32& p, const Scope& s) { // p at typeid
        const u32 at = p, e = tk(p + 1).match; u32 q = p + 2; p = e + 1; const bool em = emit, cs = cst; const u32 ps = stop; stop = 0; emit = cst = false; const u32 sb = bad; const char* sm = msg; bad = 0; u32 t = ptype(q, s);
        if (bad || q != e || !t) { if (stopped()) { emit = em; cst = cs; stop = ps; return none(); } bad = 0; q = at + 2; const Val v = expr(q, s, 0); if (!bad && v.t && !ty(v.t).dep && is_class(v.t) && v.cat == 1 && poly(v.t)) err(at, "typeid of an object with virtual functions is not supported yet"); t = v.t; } if (!bad) { bad = sb; msg = sm; } emit = em; cst = cs; stop = ps; if (bad) return none();
        const Name n = in_ns(GLOBAL, H("type_info"), true); if (n.kind != N_TYPE) { err(at, "#include <typeinfo> is missing"); return none(); } if (!t || ty(t).dep) return unknown(); t = nocv(noref(t)); const u32 r = mkcv(n.t, 1); return made(r, 1, node(X_DEREF, r, node(X_TYPEID, mk(K_PTR, r), t)));
    }
