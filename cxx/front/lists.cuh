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
    // ------------------------------------------------------------ std::pair p(1, 2.5): the template arguments follow from the values
    NI u32 class_from(u32 tm, const Val* a, int n, u32 at) { // tm: the template, as a type
        const u32 cv = cvof(tm), cls = ty(nocv(tm)).own; const i32 e = (i32)ty(nocv(tm)).a; for (int i = 0; i < n; i++) if (a[i].t && ty(a[i].t).dep) return mk(K_DEP); u32 r = 0;
        if (n == 1 && a[0].cat == 5) { Args b(*this); int m = 0; const int pk = packi; packi = a[0].pk; list((u32)a[0].e + 1, tk((u32)a[0].e).match, a[0].s, b, m); packi = pk; if (bad) return 0; for (int i = 0; i < m; i++) if (b[i].t && ty(b[i].t).dep) return mk(K_DEP); const bool copy = m == 1 && b[0].t && ty(nocv(b[0].t)).k == K_CLASS && ty(nocv(b[0].t)).a == (u32)e; if (m && !copy) r = from_ctors(e, cls, a, 1, true, at); if (!r && !stopped() && !bad) r = from_values(e, cls, b, m, at); }
        else r = from_values(e, cls, a, n, at);
        if (stopped()) return err(at, "stopped"); if (bad) return 0; if (!r && n == 1 && a[0].t) { const u32 aty = nocv(a[0].t); if (ty(aty).k == K_ARR || ty(aty).k == K_UARR) { const u32 elem = ty(aty).a; const i32 ecls = (i32)ty(nocv(tm)).a; const u32 np2 = en(ecls).ntp; if (np2 > 0 && np2 <= MAXT) { List32 b(*this, true); for (u32 j = 0; j < np2; j++) { const TPar& T = tp(ecls, j); if (T.pack) b[j] = mk(K_PACK, 0, 0, mklist(b, 0)); else b[j] = elem; } r = mk(K_CLASS, (u32)ecls, 0, mklist(b, np2), cls); } } } return r ? mkcv(r, cv) : err(at, "the template arguments of this class do not follow from the values");
    }
    NI u32 from_values(i32 e, u32 cls, const Val* a, int n, u32 at) {
        if (n == 1 && a[0].t && ty(nocv(a[0].t)).k == K_CLASS && ty(nocv(a[0].t)).a == (u32)e) return nocv(a[0].t);
        Room<Set, 1> s_(*this, true); Set& s = s_[0]; in_scope(s, en(e).scope, mix(h_guide, en(e).h), cls); if (s.n) { Pick k; if (choose_fn(s, 0, a, n, nullptr, k)) { if (k.amb) return err(at, "ambiguous deduction guides"); const u32 r = result(k.e, k.cls, k.args); return r ? nocv(r) : 0; } if (stopped()) return 0; }
        return from_ctors(e, cls, a, n, false, at);
    }
    NI u32 from_ctors(i32 e, u32 cls, const Val* a, int n, bool lists, u32 at) { // every constructor is tried as if it were a function template of its class
        const u32 _saved_ctad_np = ctad_np; ctad_np = en(e).ntp; u32 found = 0; const i32 first = find(en(e).sub, h_ctor); const u32 np = en(e).ntp; if (np > MAXT) { ctad_np = _saved_ctad_np; return 0; }
        for (i32 i = first; i >= 0 || (first < 0 && !n && i == -1); i = i >= 0 ? en(i).next : -2) {
            ctad_skip_size = (i >= 0 && en(i).ntp > 0); List32 l(*this), b(*this, true); u32 m = 0, fl = 0; const u32 sb = bad; const char* sm = msg; bad = 0; bool ok = true;
            if (i >= 0) { const Ent& x = en(i); if (x.kind != E_FUNC || (x.flags & F_DELETED) || (lists && !takes_list(i))) continue; const Keep k = outside(true); if (x.npar) { const u32 o = tk(D->par[x.par0].ts).encl; ok = param_list(o + 1, tk(o).match, Scope{ e, holes(e), cls, en(e).ns }, l, m, fl); } back(k); ok = ok && !bad; }
            const bool pack = ok && m && ty(l[m - 1]).k == K_EXPAND; const u32 fix = m - pack; if (ok && ((u32)n > fix && !pack)) ok = false; if (ok && (u32)n < fix && !D->par[en(i).par0 + n].def) ok = false;
            for (int j = 0; ok && j < n && j < (int)fix; j++) ok = ty(l[j]).dep ? deduce(l[j], a[j], b, false) : rank(a[j], l[j]) >= 0;
            if (ok && pack) { const u32 pat = ty(l[m - 1]).a; Packs w(*this, pat); u32 c = 0; ok = w.n > 0; for (u32 j = fix; ok && j < (u32)n; j++) { List32 z(*this); for (u32 q = 0; q < MAXT; q++) z[q] = w.has(q) ? 0 : b[q]; ok = c < MAXT && deduce(pat, a[j], z, false); if (ok) { w.take(z, c++); for (u32 q = 0; q < MAXT; q++) if (!w.has(q)) b[q] = z[q]; } } for (int j = 0; ok && j < w.n; j++) if (!b[w.at[j]]) b[w.at[j]] = mk(K_PACK, 0, 0, mklist(w.got + j * MAXT, c)); }
            for (u32 j = 0; ok && j < np; j++) if (!b[j]) { const TPar& T = tp(e, j); if (T.pack) { b[j] = mk(K_PACK, 0, 0, mklist(b, 0)); continue; } if (!T.def) { ok = false; break; } const Keep k = outside(true); b[j] = one_arg(T.def, def_end(T.def), Scope{ e, mklist(b, np), cls, en(e).ns }); back(k); ok = b[j] && !bad; }
            u32 c = 0; if (ok) { c = mk(K_CLASS, (u32)e, 0, mklist(b, np), cls); Pick k; if (i >= 0) { if (en(i).ntp > 0) ok = true; else ok = ctor(c, a, n, k, lists, true); } else ok = def_of(c) >= 0; } bad = sb; msg = sm; if (stopped()) { ctad_np = _saved_ctad_np; return 0; } if (!ok || c == found) continue; if (found) { ctad_np = _saved_ctad_np; return err(at, "more than one class fits these values"); } found = c;
        }
        ctad_np = _saved_ctad_np; ctad_skip_size = false; return found;
    }
    NI bool list_ctor(u32 t, const Val& l, Pick& k) { const i32 d = def_of(t); if (d < 0 || tk((u32)l.e).match == (u32)l.e + 1) return false; Room<Set, 1> s_(*this, true); Set& s = s_[0]; s.whole = true; add_head(s, find(en(d).sub, h_ctor), nocv(t)); if (!inherited(s, t, 0)) return false; return choose_fn(s, 0, &l, 1, nullptr, k) && !k.amb; }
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
