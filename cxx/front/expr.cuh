    // Part of struct Sema: expressions. Each gives its type, its value if it is a constant, and (when `emit`) its tree.
    // `stop`: the token where the expression must end (needed for `>` in template arguments).
    HD Val val(u32 t, i64 v, bool known = true) const { return { t, 0, known, v }; }
    HD Val none() const { return { 0, 0, false, 0 }; }
    HD Val unknown() const { return { mk(K_DEP), 0, false, 0 }; }
    HD Val made(u32 t, u8 cat, u32 n) const { Val v{ t, cat, false, 0 }; v.n = n; return v; }

    // ------------------------------------------------------------ the tree
    NI u32 lnode(u32 op, u32 t = 0, u32 a = 0, u32 b = 0, u32 c = 0, u32 d = 0) {
        if (nn == nend) { nn = a_add(D->cnt + C_NODE, 32); nend = nn + 32; if (nend > D->cap_node) { full_(); nn = nend = 0; return 0; } }
        D->node[nn] = Node{ op, t, a, b, c, d, 0, 0 }; return nn++;
    }
    HD void full_() { Core::full(C_NODE); full = true; }
    HD u32 node(u32 op, u32 t = 0, u32 a = 0, u32 b = 0, u32 c = 0, u32 d = 0) { return emit ? lnode(op, t, a, b, c, d) : 0; }
    HD Node& nd(u32 n) const { return D->node[n]; }
    HD u32 num(u32 t, i64 v) { return node(X_INT, t, (u32)(u64)v, (u32)((u64)v >> 32)); }
    HD u32 comma(u32 a, u32 b) { return !a ? b : !b ? a : node(X_COMMA, nd(b).t, a, b); }
    HD u32 then(u32 code, u32 obj, u32 t) { return !code || !obj ? obj : node(X_DEREF, t, comma(code, addr(obj, t))); } // object obj, after running code
    HD u32 assign(u32 to, u32 v) { return node(X_ASSIGN, emit ? nd(to).t : 0, to, v, '='); }
    NI u32 local(u32 name, u32 t, u32 flags) { // a new variable of the function
        const u32 v = lnode(L_VAR, t, name, locals, flags, nlocal++); nd(v).e = vars; vars = v; locals = v; if (isref(t)) nd(v).c |= LF_BYPTR; else if ((flags & LF_PARAM) && t && by_ptr(t)) nd(v).c |= LF_BYPTR | LF_DTOR; return v;
    }
    NI u32 hidden(u32 t, u32 flags = 0) { const u32 v = lnode(L_VAR, t, 0, 0, flags, nlocal++); nd(v).e = vars; vars = v; return v; } // a variable without a name
    HD u32 use(u32 v) { return node(X_LOCAL, nd(v).t, v); }
    NI u32 temp(u32 t) { const u32 v = hidden(t); if (emit && !trivial(t, F_DTOR)) { if (ntemp >= 64) { err(1, "too many temporaries"); return v; } if (branch) nd(v).c |= LF_MAYBE; temps[ntemp++] = v; } return v; } // lives until the end of the full expression
    NI u32 place(u32 n, u32 to) { if (!emit) return 0; if (nd(n).op != X_INIT) return assign(to, n); nd(nd(n).b).a = to; return nd(n).a; } // builds a class value in its final place
    NI u32 built(u32 v, u32 code) { return nd(v).c & LF_MAYBE ? comma(code, node(X_ASSIGN, K_BOOL, node(X_LOCAL, K_BOOL, v, 1), num(K_BOOL, 1), '=')) : code; }
    NI bool pure_(u32 n) { // may this expression be written twice?
        if (!n) return true; if (low()) return false; const Node x = nd(n); switch (x.op) { case X_LOCAL: case X_SELF: case X_GLOBAL: case X_FN: case X_INT: case X_STR: case X_HOLE: return true; case X_DEREF: case X_ADDR: case X_CAST: case X_FIELD: case X_BASE: return pure_(x.a); case X_BIN: return pure_(x.a) && pure_(x.b); default: return false; }
    }
    NI u32 once(u32& n, u32 t) { if (!n || pure_(n)) return 0; const u32 p = mk(K_PTR, t), w = hidden(p), c = assign(use(w), addr(n, t)); n = node(X_DEREF, t, use(w)); return c; } // object n is used twice: its address is kept
    NI u32 as_lvalue(const Val& v) { // the tree of something whose address can be taken
        if (!emit) return 0; u32 n = v.n; if (!n && v.cat == 1 && v.known) return node(X_GLOBAL, v.t, mkinst(v.e | EMIT, v.cls, v.args)); if (!n) return err(1, "no address"); const Node x = nd(n);
        if (x.op == X_INIT) { const u32 w = temp(v.t); const u32 code = built(w, place(n, use(w))); return then(code, use(w), v.t); }
        if ((x.op == X_ASSIGN || (x.op == X_UN && x.c != '*')) && v.cat == 1) { u32 l = x.a; const u32 pre = once(l, v.t); if (pre) { Node y = x; y.a = l; n = node(y.op, y.t, y.a, y.b, y.c); } return node(X_DEREF, v.t, comma(comma(pre, n), node(X_ADDR, mk(K_PTR, v.t), l))); }
        if (v.cat == 0) { const u32 w = temp(v.t); return then(assign(use(w), n), use(w), v.t); } return n;
    }
    NI u32 value(const Val& v) { if (!emit) return 0; if (v.known && !is_class(v.t)) return num(nocv(v.t), v.v); if (!v.n) return err(1, "this value is not supported here yet"); return v.n; }
    HD u32 addr(u32 n, u32 t) { if (!emit) return 0; return nd(n).op == X_DEREF ? nd(n).a : node(X_ADDR, mk(K_PTR, t), n); }
    HD bool by_ptr(u32 t) { return is_class(t) && !(trivial(t, 0) && trivial(t, F_DTOR)); } // passed through an address
    HD u32 rt(u32 which, u32 t, u32 a, u32 b = 0, u32 c = 0) { if (!emit) return 0; if (b) { nd(a).next = b; if (c) nd(b).next = c; } return node(X_CALL, t, 0, a, which + 1); } // C library: 0 malloc, 1 free, 2 memcpy
    NI u32 arg(u32 n) { return emit ? node(X_CAST, 0, n) : 0; } // its own node, because `next` links arguments

    NI u32 to_base(u32 n, u32 from, u32 to) { // object n of class `from` as its base `to`
        from = nocv(from); to = nocv(to); if (from == to || !emit) return n; u32 b[8]; const u32 k = bases(from, b);
        for (u32 i = 0; i < k; i++) if (b[i] == to || derives(b[i], to)) {
            if (base_virt(from, i)) {
                if (b[i] == to || nocv(b[i]) == to) return vb_vbase_node(n, from, to);
                const u32 entry = vb_vbase_entry(from, b[i]);
                const u32 vn = node(X_VBASE, b[i], n, entry, (u32)vb_vbptr_offset(from, 1));
                return to_base(vn, b[i], to);
            }
            return to_base(node(X_BASE, b[i], n, i, is_empty(b[i])), b[i], to);
        }
        return err(1, "not a base class");
    }
    // Address p of the base `b` of an object of class d: the address of the whole object. maybe: p may be null
    NI u32 to_derived(u32 p, u32 b, u32 d, bool maybe) {
        d = mkcv(d, cvof(b)); const u32 pd = mk(K_PTR, d); if (!emit || base_at_start(d, b)) return node(X_CAST, pd, p); const u32 cp = mk(K_PTR, K_CHAR), some = node(X_CAST, pd, num(K_ULLONG, 4096)); const u32 off = node(X_BIN, K_LLONG, node(X_CAST, cp, addr(to_base(node(X_DEREF, d, some), d, b), b)), node(X_CAST, cp, some), '-');
        if (!maybe) return node(X_CAST, pd, node(X_BIN, cp, node(X_CAST, cp, p), off, '-')); const u32 w = hidden(mk(K_PTR, b)); return comma(assign(use(w), p), node(X_COND, pd, use(w), node(X_CAST, pd, node(X_BIN, cp, node(X_CAST, cp, use(w)), off, '-')), num(pd, 0)));
    }
    NI bool base_at_start(u32 from, u32 to) { from = nocv(from); to = nocv(to); while (from != to) { u32 b[8]; const u32 k = bases(from, b); u32 i = 0; for (; i < k; i++) if (b[i] == to || derives(b[i], to)) break; if (i == k || base_virt(from, i) || !base_first(from, i)) return false; from = b[i]; } return true; }

    // ------------------------------------------------------------ conversions
    NI Val cvt(const Val& v, u32 to, u32 at, bool expl = false) { // to a type that is not a reference
        if (bad) return none(); if (ty(to).dep || (v.t && ty(v.t).dep)) return unknown(); const u32 b = nocv(to); const u32 kb = ty(b).k;
        if (v.cat == 4 && kb == K_MEMPTR) { Pick k; if (!by_type(v, ty(b).a, k)) { err(at, "no function of this name fits the type"); return none(); } return cvt(member_ptr(k, at), b, at); }
        if (v.cat == 4) { Pick k; u32 f = ty(b).k == K_PTR ? nocv(ty(b).a) : 0; if (!f || ty(f).k != K_FUNC || !by_type(v, f, k)) { err(at, "no function of this name fits the type"); return none(); } return made(b, 0, fn_node(k)); }
        if (is_class(v.t) && kb == K_PTR) if (const u32 f = as_pointer(v.t, b)) return made(b, 0, comma(v.n && nd(v.n).op != X_INIT ? v.n : 0, node(X_FN, b, f)));
        if (v.cat == 5) { if (!is_class(b) && kb != K_ARR) { Args a(*this); int n = 0; const int pk = packi; packi = v.pk; list((u32)v.e + 1, tk((u32)v.e).match, v.s, a, n); packi = pk; if (bad || n > 1) { err(at, "too many values"); return none(); } return n ? cvt(a[0], b, at) : val(b, 0); } const u32 h = node(X_HOLE, b); const u32 c = build(h, b, &v, 1, 2, at); return made(b, 0, node(X_INIT, b, c, h)); }
        if (kb == K_CLASS) {
            if (nocv(v.t) == b && v.cat == 0) return v; if (nocv(v.t) != b && !derives(v.t, b) && is_class(v.t)) { Pick k; if (!ctor(b, &v, 1, k, false, expl, expl) && !stopped() && conv_fn(v, to, &k) >= 0) return cvt(call_fn(k, &v, nullptr, 0, at, false), to, at); }
            const u32 h = node(X_HOLE, b); const u32 c = build(h, b, &v, 1, expl ? 1 : 3, at); return made(b, 0, node(X_INIT, b, c, h));
        }
        if (is_class(v.t)) { Pick k; if (conv_fn(v, to, &k, expl) < 0) { err(at, "this class cannot be converted to that type"); return none(); } return cvt(call_fn(k, &v, nullptr, 0, at, false), to, at); }
        if (kb == K_VOID) { const u32 n = is_class(v.t) && v.n && nd(v.n).op == X_INIT ? as_lvalue(v) : value(v); return made(K_VOID, 0, node(X_CAST, K_VOID, n)); }
        if (!expl && rank(v, b, false) < 0) { err(at, "this value cannot be converted to that type"); return none(); }
        if (kb == K_MEMPTR) { // null, or a pointer to a member of a base class
            const u32 m = nocv(v.t); const bool srcm = ty(m).k == K_MEMPTR; int d = rank(v, b, false); bool rev = false;
            if (d < 0 && expl && srcm) { // explicit cast from a derived class member pointer back to a base class one
                const Type M = ty(m), B = ty(b), f = ty(M.a), g = ty(B.a); if (derives(M.own, B.own) && (M.a == B.a || (f.k == K_FUNC && g.k == K_FUNC && f.a == g.a && f.list == g.list && (f.n & ~FF_NOEXCEPT) == g.n))) { d = CONVERT; rev = true; }
            }
            if (d < 0) { err(at, "this value cannot be converted to that type"); return none(); } if (!srcm) return val(b, 0); if (m == b) return v.known ? val(b, v.v) : made(b, 0, value(v));
            const i64 o = rev ? 0 : ty(m).own == ty(b).own ? 0 : base_off(ty(b).own, ty(m).own, at); if (bad) return none(); if (v.known) return val(b, v.v ? v.v + o : 0); if (o) { err(at, "this conversion of a pointer to a member is not supported yet"); return none(); } return made(b, 0, node(X_CAST, b, value(v)));
        }
        if (ty(nocv(v.t)).k == K_MEMPTR && kb == K_BOOL) { Val r = val(K_BOOL, v.v != 0, v.known); if (!v.known) r.n = node(X_BIN, K_BOOL, value(v), num(K_INT, 0), P2('!', '=')); return r; }
        const u32 a = decay(v.t); Val r = val(b, 0, false); if (v.known && (is_int(b) || kb == K_ENUM || kb == K_PTR || kb == K_NULLPTR) && !is_float(a)) { r.known = true; r.v = kb == K_ENUM ? fit(v.v, underlying(b)) : fit(v.v, b); return r; }
        if (!emit) return r; const u32 ka = ty(a).k;
        if (kb == K_PTR && ka == K_PTR && a != b) { const u32 x = ty(a).a, y = ty(b).a; if (derives(x, y) && !base_at_start(x, y)) { const u32 w = hidden(a); r.n = comma(assign(use(w), value(v)), node(X_COND, b, use(w), node(X_ADDR, b, to_base(node(X_DEREF, x, use(w)), x, y)), num(b, 0))); return r; } if (expl && derives(y, x) && !base_at_start(y, x)) { r.n = to_derived(value(v), x, y, true); return r; } }
        const u32 n = is_ptr(v.t) && ty(nocv(v.t)).k == K_FUNC ? node(X_ADDR, a, v.n) : value(v); r.n = a == b && ty(nocv(v.t)).k == ty(b).k && ty(nocv(v.t)).k != K_PTR ? n : node(X_CAST, b, n); if (v.cat && nocv(v.t) == b && is_scalar(b)) r.n = node(X_CAST, b, n); return r;
    }
    NI u32 bind(const Val& v, u32 to, u32 at, u32* keep = nullptr) { // gives the object that reference type `to` refers to. keep: a temporary lives as long as the reference
        const u32 x = ty(to).a; if (bad) return 0;
        if (v.cat == 4) { Pick k; u32 f = nocv(x); if (ty(f).k == K_PTR) f = nocv(ty(f).a); if (!by_type(v, f, k)) return err(at, "no function of this name fits the type"); if (ty(nocv(x)).k == K_PTR) { const u32 w = temp(nocv(x)); return then(assign(use(w), fn_node(k)), use(w), nocv(x)); } return node(X_DEREF, x, fn_node(k)); }
        if (rank(v, to) < 0) return err(at, "this cannot be bound to that reference");
        if (v.cat != 5) { const u32 a = uncv(v.t), b = uncv(x); const bool rel = a == b || derives(a, b) || (ty(b).k == K_UARR && ty(a).k == K_ARR); if (rel && (v.cat || (is_class(a) && !keep))) return to_base(as_lvalue(v), a, b); if (is_class(a) && !rel && !(is_class(b) && takes_ctors(b))) { Pick k; if (conv_fn(v, to, &k) >= 0) { const Val z = call_fn(k, &v, nullptr, 0, at, false); if (bad) return 0; if (z.cat) return bind(z, to, at, keep); } } }
        const Val w = cvt(v, nocv(x), at); if (bad || !emit) return 0; const u32 t = nocv(x); u32 o; if (keep) { o = hidden(t, trivial(t, F_DTOR) ? 0 : LF_DTOR); *keep = o; } else o = temp(t); const u32 code = is_class(t) || is_arr(t) ? place(w.n, use(o)) : assign(use(o), value(w)); return then(keep ? code : built(o, code), use(o), t);
    }
    NI u32 pass(const Val& v, u32 to, u32 at) { // as an argument for a parameter of type `to`
        if (isref(to)) { const u32 n = bind(v, to, at); return emit && !bad ? addr(n, ty(to).a) : 0; }
        const Val w = cvt(v, to, at); if (bad || !emit) return 0; if (!is_class(to)) return value(w);
        const u32 o = hidden(nocv(to)); const u32 code = place(w.n, use(o)); return by_ptr(to) ? comma(code, addr(use(o), to)) : comma(code, use(o)); // the function that is called destroys it
    }
    NI Val truth(const Val& v, u32 at) { if (bad || ty(v.t).dep) return bad ? none() : unknown(); return cvt(v, K_BOOL, at, true); }

    // ------------------------------------------------------------ calls
    NI u32 fn_node(const Pick& k) { const Ent& x = en(k.e); (void)x; if (!emit) return 0; return member_fn(k); }
    NI u32 default_arg(i32 e, u32 i) const { const Ent& x = en(e); u32 d = D->par[x.par0 + i].def; if (!d) for (i32 o = find(x.scope, x.h); o >= 0; o = en(o).next) if (en(o).kind == E_FUNC && en(o).npar == x.npar && D->par[en(o).par0 + i].def) return D->par[en(o).par0 + i].def; return d; }
    NI u32 self_arg(const Val& obj, u32 cls) { if (!emit) return 0; const u32 n = to_base(as_lvalue(obj), obj.t, cls); return bad ? 0 : arg(addr(n, cls)); }
    // obj: the object of a member function. direct: not virtual, because the class was named.
    NI Val call_fn(const Pick& k, const Val* obj, const Val* a, int n, u32 at, bool direct, u32 into = 0) {
        const Ent& x = en(k.e); if (bad) return none(); if (x.flags & F_DELETED) { err(at, "this function is deleted"); return none(); }
        const u32 r = result(k.e, k.cls, k.args); if (!r) return none(); if (ty(r).dep) return unknown(); const u32 P = sig(k.e, k.cls, k.args); if (bad) return none(); const u32 np_ = ln(P);
        if (throws_ && !nothrow(k.e, k.cls, k.args)) throws_ = 2; if (bad) return none();
        Val z{ noref(r), (u8)(ty(r).k == K_LREF ? 1 : ty(r).k == K_RREF ? 2 : 0), false, 0 }; Room<i64, MAXA> known(*this); bool all = true; u32 first = 0, last = 0; const bool mem = !(x.flags & F_STATIC) && k.cls && !(x.flags & F_FRIEND), virt = mem && obj && !direct && emit && virtual_(k); u32 pre = 0, who = 0;
        if (mem && obj && emit) { u32 o = self_arg(*obj, k.cls); if (bad) return none(); if (virt) { const u32 pt = mk(K_PTR, k.cls), w = hidden(pt); pre = assign(use(w), o); o = arg(use(w)); who = node(X_DEREF, k.cls, use(w)); } first = last = o; } if (into && emit) { first = last = arg(addr(into, k.cls)); }
        for (u32 i = 0; i < np_ || (int)i < n; i++) {
            Val v; u32 code; const u32 t = i < np_ ? li(P, i) : 0;
            if ((int)i < n) v = a[i]; else { const u32 d = default_arg(k.e, i < x.npar ? i : x.npar - 1); if (!d) { if (par_pack(D->par[x.par0 + (i < x.npar ? i : x.npar - 1)])) continue; err(at, "missing argument"); return none(); } const Keep kp = outside(cst); emit = kp.emit; throws_ = kp.throws_; branch = kp.branch; u32 q = d; const Scope ds = scope_of(k.e, k.cls, k.args); v = isp(q, '{') ? listval(q, &ds) : expr(q, ds, 1); code = bad ? 0 : pass(v, t, at); const u8 th = throws_; back(kp); throws_ = th; if (bad) return none(); goto have; }
            if (t) code = pass(v, t, at); else { if (is_class(v.t)) { err(at, "class given to `...`"); return none(); } const u32 q = decay(v.t); code = v.cat == 4 ? err(at, "function given to `...`") : value(cvt(v, q == K_FLOAT ? K_DOUBLE : q == K_NULLPTR ? mk(K_PTR, K_VOID) : is_int(q) && ty(q).k < K_INT ? K_INT : q, at)); }
        have:
            if (bad) return none(); if (i < (u32)MAXA && cst && (x.flags & F_CONSTEXPR) && t && !v.known && v.cat == 1 && v.e > 0 && is_ptr(t) && is_arr(v.t) && (en(v.e).flags & F_CONSTEXPR)) known[i] = into_array(mkinst(v.e | EMIT, v.cls, v.args)); else if (i < (u32)MAXA) { all &= v.known || (v.t && is_empty_class(v.t)); known[i] = v.known && t && !isref(t) ? fit(v.v, is_enum(t) ? underlying(t) : t) : v.v; }
            if (emit) { code = arg(code); if (last) nd(last).next = code; else first = code; last = code; }
        }
        if (cst && (x.flags & F_CONSTEXPR) && all && (is_int(z.t) || is_enum(z.t) || is_ptr(z.t)) && np_ <= (u32)MAXA) run_constant(k, known, (int)np_, z, at);
        if (bad || !emit) return bad ? none() : z;
        const u32 f = virt ? node(X_SLOT, r, who, slot_of(k), P) : member_fn(k); if (bad) return none();
        if (is_class(r) && !isref(r)) {
            const u32 h = node(X_HOLE, nocv(r)); u32 c; if (sret_type(r)) { const u32 o = arg(node(X_ADDR, mk(K_PTR, nocv(r)), h)); const bool hs = (mem && obj) || into; if (hs && first) { nd(o).next = nd(first).next; nd(first).next = o; } else { nd(o).next = first; first = o; } c = node(X_CALL, mk(K_PTR, nocv(r)), f, first); } else c = assign(h, node(X_CALL, nocv(r), f, first));
            z.t = nocv(r); z.n = node(X_INIT, nocv(r), comma(pre, c), h); return z;
        }
        z.n = comma(pre, node(X_CALL, r, f, first)); if (isref(r)) z.n = node(X_DEREF, noref(r), z.n); return z;
    }
    HD bool is_empty_class(u32 t) { return is_class(t) && is_empty(t); }
    NI bool virtual_(const Pick& k) { if (en(k.e).flags & F_VIRTUAL) return true; return poly(k.cls) && slot_index(k.cls, k.e, k.pt, false) >= 0; }

    // ------------------------------------------------------------ lists of values
    HD Val listval(u32& p, const Scope* s) const { Val v{ 0, 5, false, 0 }; v.e = (i32)p; v.s = s; v.pk = packi; p = tk(p).match + 1; return v; }
    NI void list(u32 p, u32 e, const Scope* s, Val* a, int& n) { // the values in ( ) or { }, with packs written out
        const int pk = packi; const u32 ps = stop; stop = 0; n = 0;
        while (p < e && !bad) {
            const u32 q = arg_end(p, e); const bool x = isp(q - 1, DOTS); const int c = x ? pack_len(p, q - 1, *s) : 1; if (c < 0) { if (c == -2) { if (n < MAXA) a[n++] = unknown(); } else err(p, "no parameter pack here"); }
            for (int i = 0; i < c && !bad; i++) { if (x) packi = i; if (n >= MAXA) { err(p, "more than 32 arguments or values"); break; } u32 r = p; stop = x ? q - 1 : q; a[n] = isp(r, '{') ? listval(r, s) : expr(r, *s, 1); if (!bad && r != (x ? q - 1 : q)) err(r, "',' expected"); n++; }
            packi = pk; p = q + (isp(q, ',') ? 1 : 0);
        }
        stop = ps; packi = pk;
    }
    NI u32 construct(const Pick& k, u32 c, u32 to, const Val* a, int n, u32 at) { // builds an object of class c with constructor k
        if (k.cls != c) { // a constructor of a base class: it builds that part, then the rest is built
                u32 chain[10], idx[10], len = 0, x = c; for (; nocv(x) != k.cls && len < 10; len++) { u32 b[8]; const u32 nb = bases(x, b); u32 i = 0; while (i < nb && b[i] != k.cls && !derives(b[i], k.cls)) i++; if (i >= nb) return err(at, "this constructor is not reachable"); chain[len] = x; idx[len] = i; x = b[i]; to = node(X_BASE, x, to, i, is_empty(x)); }
                const Val z = call_fn(k, nullptr, a, n, at, true, emit ? to : 0); u32 code = z.n; while (len-- && !bad) { to = emit ? nd(to).a : 0; code = comma(code, special(chain[len], SP_INHERIT + 16 * idx[len], to, 0)); } return code;
            }
        const Val z = call_fn(k, nullptr, a, n, at, true, emit ? to : 0); return z.n;
    }
    // Code that builds an object of type t at `to`. how: 0 as in `T x;`, 1 `T x(...)`, 2 `T x{...}`, 3 `T x = ...`
    NI u32 build(u32 to, u32 t, const Val* a, int n, int how, u32 at) {
        if (bad) return 0; if (low()) return err(at, "nested too deeply"); const Type T = ty(nocv(t)); if (T.dep) return 0;
        if (isref(t)) { if (n != 1) return err(at, "a reference needs a value"); if (a[0].cat == 5) { Args b(*this); int m = 0; list((u32)a[0].e + 1, tk((u32)a[0].e).match, a[0].s, b, m); if (m == 1) { const u32 o = bind(b[0], t, at); return emit && !bad ? assign(to, addr(o, ty(t).a)) : 0; } } const u32 o = bind(a[0], t, at); return emit && !bad ? assign(to, addr(o, ty(t).a)) : 0; }
        if (T.k == K_ARR) {
            if (n == 1 && a[0].cat == 5) return build_list(to, t, a[0], at); if (n == 1 && a[0].n && nd(a[0].n).op == X_STR) return node(X_COPYSTR, t, to, a[0].n); if (n == 1 && a[0].t && is_arr(a[0].t) && nocv(a[0].t) == nocv(t) && trivial(T.a, 0) && trivial(T.a, F_CTOR) && trivial(T.a, F_DTOR)) { if (!emit) return 0; u32 al = 1; const u32 sz = sizeof_type(t, at, al); if (bad) return 0; return rt(RT_MEMCPY, K_VOID, arg(addr(to, t)), arg(addr(as_lvalue(a[0]), a[0].t)), arg(num(K_ULLONG, sz))); } if (n) { if (emit || !is_arr(a[0].t)) return err(at, "an array needs { }"); return 0; }
            if (how == 0 && trivial(T.a, F_CTOR)) return 0; if (trivial(T.a, F_CTOR)) return node(X_ZERO, t, to); if (T.n > 64) return err(at, "arrays of more than 64 objects with a constructor are not supported yet"); u32 c = 0; for (u32 i = 0; i < T.n && !bad; i++) c = comma(c, build(item_at(to, T.a, i), T.a, nullptr, 0, how, at)); return c;
        }
        if (T.k != K_CLASS) { if (nocv(t) == K_VOID) return err(at, "an object of type void"); if (n > 1) return err(at, "too many values"); if (!n) return how ? assign(to, num(nocv(t), 0)) : 0; const Val v = cvt(a[0], t, at, how == 1 && !is_class(a[0].t) && false); return bad || !emit ? 0 : assign(to, value(v)); }
        if (!(emit && nd(to).op == X_BASE) && abstract(t)) return err(at, "an object of an abstract class"); u32 c = nocv(t); if (def_of(c) < 0) return err(at, "class without a definition");
        if (n == 1 && a[0].cat == 5) return build_list(to, t, a[0], at); if (n == 1 && a[0].cat == 0 && nocv(a[0].t) == c) return place(a[0].n, to);
        const bool same = n == 1 && a[0].t && base_depth(a[0].t, c) >= 0; Pick k; bool ok = takes_ctors(c) && ctor(c, a, n, k, how == 2, how != 3); if (stopped()) return err(at, "stopped");
        if (same && !copies(c)) { const int q = a[0].cat == 1 ? (cvof(a[0].t) & 1 ? 0 : 1) : 0; if (!ok || k.cost[0] > q || (k.cost[0] == q && (en(k.e).flags & F_TEMPLATE))) { if (!can_copy(c, a[0].cat != 1)) return err(at, "this class cannot be copied"); const u32 from = emit ? to_base(as_lvalue(a[0]), a[0].t, c) : 0; if (trivial(c, 0)) return is_empty(c) ? 0 : assign(to, from); return special(c, a[0].cat != 1 && (!(cvof(a[0].t) & 1)) ? 2 : 1, to, from); } }
        if (ok && n == 1 && !same && k.cost[0] >= USER && is_class(a[0].t) && kind_of(k.e, c) >= 0) { Pick f; if (conv_fn(a[0], c, &f, how == 1) >= 0) { const Val z = call_fn(f, a, nullptr, 0, at, false); return bad ? 0 : build(to, t, &z, 1, how, at); } } // the class's own conversion gives the object; no copy
        if (ok && en(k.e).ceval && is_empty(c)) { // a consteval empty-class constructor only validates its constant argument and leaves no runtime bytes (for example std::_Literal_zero)
            bool cargs = true; for (int i = 0; i < n; i++) if (!a[i].known) cargs = false;
            if (cargs) return node(X_ZERO, c, to);
        }
        if (ok) return construct(k, c, to, a, n, at);
        if (!ok && n == 1 && a[0].t && !same && is_class(a[0].t)) { Pick f; if (conv_fn(a[0], c, &f, how == 1) >= 0) { const Val z = call_fn(f, &a[0], nullptr, 0, at, false); if (bad) return 0; return build(to, t, &z, 1, how, at); } }
        if (!n && !own_ctors(c)) { if (!constructible(c, nullptr, 0, at, emit && nd(to).op == X_BASE)) return err(at, "this class has no default constructor"); const u32 z = how ? node(X_ZERO, c, to) : 0; return trivial(c, F_CTOR) ? z : comma(z, special(c, 0, to, 0)); }
        return err(at, n || own_ctors(c) ? "no constructor fits" : "cannot be built");
    }
    HD bool is_arr(u32 t) const { const u32 k = ty(nocv(t)).k; return k == K_ARR || k == K_UARR; }
    HD u32 item_at(u32 to, u32 t, u32 i) { return emit ? node(X_DEREF, t, node(X_BIN, mk(K_PTR, t), to, num(K_INT, i), '+')) : 0; }
    struct Items { u32 p, e, q; int j, c, pk; bool x; const Scope* s; }; // a walk through the items of { ... }, those of packs included
    NI bool item(Items& w) { // is there another one? The packs are set for it
        for (;;) {
            if (w.c < 0) { if (w.p >= w.e || bad) return false; w.q = arg_end(w.p, w.e); w.x = isp(w.q - 1, DOTS); packi = w.pk; w.c = w.x ? pack_len(w.p, w.q - 1, *w.s) : 1; w.j = 0; if (w.c < 0) w.c = 0; }
            if (w.j < w.c) { packi = w.x ? w.j : w.pk; return true; } w.p = w.q + (isp(w.q, ',') ? 1 : 0); w.c = -1;
        }
    }
    NI Val item_val(const Items& w) { u32 r = w.p; const u32 end = w.x ? w.q - 1 : w.q; stop = end; const Val v = isp(r, '{') ? listval(r, w.s) : expr(r, *w.s, 1); stop = 0; if (!bad && r != end) err(r, "',' expected"); return v; }
    NI bool in_parts(u32 t) { return is_arr(t) || (is_class(t) && def_of(t) >= 0 && !own_ctors(t) && aggregate(t)); }
    NI bool gives(const Items& w, u32 t) { // does this item give all of a t, or only its first part?
        const bool em = emit; emit = false; const Val v = item_val(w); emit = em; if (bad || !v.t || ty(v.t).dep) return true; if (is_arr(t)) return tk(w.p).kind == T_STR && is_arr(v.t) && ty(nocv(ty(nocv(t)).a)).k <= K_CHAR32;
        if (nocv(v.t) == nocv(t)) return true; const u32 sb = bad; const char* sm = msg; const int r = rank(v, t); bad = sb; msg = sm; return r >= 0;
    }
    NI u32 put_item(u32 to, u32 t, Items& w, u32 at) { // one part, from the next item, or from several when its own { } are left out
        if (!isp(w.p, '{') && in_parts(t) && !gives(w, t)) return bad ? 0 : fill(to, t, w, false, at); const Val v = item_val(w); w.j++; return bad ? 0 : build(to, t, &v, 1, 3, at);
    }
    NI u32 count_items(u32 p, u32 el, const Scope& s) { // how many el the list at p makes
        if (isp(p + 1, '{') || !in_parts(el)) return count_list(p, s); const bool em = emit; const int pk = packi; const u32 ps = stop; emit = false; stop = 0; Items w{ p + 1, tk(p).match, 0, 0, -1, packi, false, &s }; u32 n = 0;
        while (item(w)) { const u32 q = w.p; const int j = w.j; put_item(0, el, w, p); if (bad || (w.p == q && w.j == j)) break; n++; } emit = em; packi = pk; stop = ps; return n;
    }
    NI u32 build_list(u32 to, u32 t, const Val& l, u32 at) { // from { ... }
        if (is_class(t)) { if (const u32 el = list_elem(t)) return build_values(to, t, el, l, at); if (takes_ctors(t)) { Pick k; if (list_ctor(t, l, k)) return construct(k, nocv(t), to, &l, 1, at); if (stopped()) return err(at, "stopped"); } }
        const u32 p0 = (u32)l.e + 1, e = tk((u32)l.e).match; const Type T = ty(nocv(t)); const int pk0 = packi; packi = l.pk; u32 code = 0;
        if (T.k == K_CLASS && (own_ctors(t) || !aggregate(t))) { Args a(*this); int n = 0; list(p0, e, l.s, a, n); code = bad ? 0 : build(to, t, a, n, n ? 2 : 1, at); packi = pk0; return code; }
        if (T.k == K_CLASS) { u32 q = p0; if (q < e && arg_end(q, e) >= e - (isp(e - 1, ',') ? 1 : 0) && !isp(q, '{') && !isp(e - 1, DOTS)) { const bool em = emit; emit = false; const Val v = expr(q, *l.s, 1); emit = em; if (!bad && nocv(v.t) == nocv(t)) { q = p0; const Val w = expr(q, *l.s, 1); code = build(to, t, &w, 1, 1, at); packi = pk0; return code; } if (bad) return 0; } }
        const u32 ps = stop; stop = 0; if (T.k == K_ARR && p0 + 1 == e && tk(p0).kind == T_STR && ty(nocv(T.a)).k <= K_CHAR32) { u32 q = p0; const Val v = expr(q, *l.s, 1); stop = ps; packi = pk0; return node(X_COPYSTR, t, to, v.n); }
        Items w{ p0, e, 0, 0, -1, l.pk, false, l.s }; code = fill(to, t, w, true, at); stop = ps; packi = pk0; return code;
    }
    NI u32 fill(u32 to, u32 t, Items& w, bool all, u32 at) { // the parts of an array or a simple class; all: from every item there is
        const Type T = ty(nocv(t)); Steps vals{}; const i32 d = T.k == K_CLASS ? def_of(t) : -1; i32 m = d >= 0 ? en(d).child : -1; u32 b[8], nb = 0, ib = 0; if (d >= 0) nb = bases(nocv(t), b); u32 i = 0; if (low()) return err(at, "nested too deeply");
        i32 cur = -1; // the field it was, for its default value
        auto slot_ = [&](u32& st) -> u32 { // the next part that gets a value
            if (T.k == K_ARR) { if (i >= T.n) { err(at, "too many values"); return 0; } st = T.a; return item_at(to, T.a, i++); }
            if (ib < nb) { const u32 bi = ib++; st = b[bi]; return node(X_BASE, b[bi], to, bi, is_empty(b[bi])); }
            for (; m >= 0; m = en(m).sib) if (en(m).kind == E_VAR && !(en(m).flags & F_STATIC)) break; if (m < 0) { err(at, "too many values"); return 0; } st = var_type(field_name(m, nocv(t))); const u32 f = node(X_FIELD, st, to, (u32)m); cur = m; m = en(d).flags & F_UNION ? -1 : en(m).sib; return f;
        };
        auto more = [&]() -> bool { return T.k == K_ARR ? i < T.n : ib < nb || (m = next_field(m)) >= 0; };
        while (!bad && (all || more()) && item(w)) { u32 st = 0; const u32 o = slot_(st); if (bad) break; const u32 c = put_item(o, st, w, at); if (!bad) step_in(vals, c); } packi = w.pk;
        Steps rest{};
        while (!bad && more()) { // the rest: its default, or zero
            if (T.k == K_ARR && trivial(T.a, F_CTOR) && T.n - i > 8 && i == 0) { step_in(rest, node(X_ZERO, t, to)); break; }
            if (T.k == K_ARR && trivial(T.a, F_CTOR) && T.n - i > 8 && i > 0) {
                u32 al = 1; const u32 esz = sizeof_type(T.a, at, al);
                step_in(rest, rt(3, K_VOID, arg(addr(item_at(to, T.a, i), T.a)), arg(num(K_INT, 0)), num(K_ULLONG, (u64)(T.n - i) * esz)));
                break;
            }
            if (T.k == K_ARR && T.n - i > 256) { err(at, "large array with some values: not supported yet"); break; }
            u32 st = 0; cur = -1; const u32 o = slot_(st); if (bad) break; if (cur >= 0 && en(cur).init) { step_in(rest, field_default(o, st, cur, nocv(t), at)); continue; } step_in(rest, build(o, st, nullptr, 0, 1, at));
        }
        return bad ? 0 : comma(steps(vals), steps(rest));
    }
    HD i32 next_field(i32 m) const { for (; m >= 0; m = en(m).sib) if (en(m).kind == E_VAR && !(en(m).flags & F_STATIC)) break; return m; }
    HD Name field_name(i32 m, u32 cls) const { return Name{ N_ENT, 0, m, cls, 0 }; }
    NI u32 field_default(u32 to, u32 t, i32 m, u32 cls, u32 at) { // int x = 3; inside a class
        const Keep k = outside(false); self = k.self; emit = k.emit; throws_ = k.throws_; branch = k.branch; const Scope s{ -1, 0, cls, en(m).ns }; u32 p = en(m).init; Val v = isp(p, '{') ? listval(p, &s) : expr(p, s, 1); const u32 c = bad ? 0 : build(to, t, &v, 1, 3, at); const u8 th = throws_; back(k); throws_ = th; return c;
    }

    // ------------------------------------------------------------ operators
    NI u32 common(u32 a, u32 b) const { // usual arithmetic conversions
        u32 x = ty(nocv(noref(a))).k, y = ty(nocv(noref(b))).k; if (x == K_ENUM) x = K_INT; if (y == K_ENUM) y = K_INT;
        if (x >= K_BUILTINS || y >= K_BUILTINS) return 0; // non-builtin kinds (e.g. K_MEMPTR) are not usable as type ids
        if (x >= K_FLOAT || y >= K_FLOAT) return x > y ? x : y;
        auto up = [](u32 k) -> u32 { return k == K_CHAR32 ? K_UINT : k < K_INT ? K_INT : k; }; x = up(x); y = up(y); if (x < y) { const u32 z = x; x = y; y = z; }
        return x == K_LONG && y == K_UINT ? K_ULONG : x;
    }
    NI int binary(u32 p, u64& op, u32& len) const { // strength of the operator at p, 0 if there is none
        if (p == stop || tk(p).kind != T_P) return 0; op = tk(p).h; len = 1;
        if (op == '>' && isp(p + 1, '>') && (tk(p + 1).adj & 1) && p + 1 != stop) { op = P2('>', '>'); len = 2; return 11; }
        if (op == '>' && isp(p + 1, P2('>', '=')) && (tk(p + 1).adj & 1) && p + 1 != stop) { op = P3('>', '>', '='); len = 2; return 1; }
        switch (op) {
        case ',': return -1; case '=': case P2('+', '='): case P2('-', '='): case P2('*', '='): case P2('/', '='): case P2('%', '='): case P2('&', '='): case P2('|', '='): case P2('^', '='): case P3('<', '<', '='): return 1;
        case '?': return 2; case P2('|', '|'): return 3; case ANDAND: return 4; case '|': return 5; case '^': return 6; case '&': return 7; case P2('=', '='): case P2('!', '='): return 8;
        case '<': case '>': case P2('<', '='): case P2('>', '='): case P3('<', '=', '>'): return 9; case P2('<', '<'): return 11; case '+': case '-': return 12; case '*': case '/': case '%': return 13; case P2('.', '*'): case P3('-', '>', '*'): return 14;
        }
        return 0;
    }
    NI bool cmp_category(bool partial, u32& out) {
        const i32 st = find(GLOBAL, H("std")); if (st < 0) return false;
        const Name n = in_ns(en(st).sub, partial ? H("partial_ordering") : H("strong_ordering"), true);
        if (n.kind != N_TYPE) return false; out = nocv(n.t); return true;
    }
    NI Val spaceship(const Val& l, const Val& r, u32 at) {
        const u32 a = nocv(l.t), b0 = nocv(r.t);
        const bool fl = is_float(a) || is_float(b0);
        if (!(is_arith(a) || (is_enum(a) && !(en((i32)ty(a).a).flags & F_SCOPED))) || !(is_arith(b0) || (is_enum(b0) && !(en((i32)ty(b0).a).flags & F_SCOPED)))) return err(at, "operator on this type"), none();
        u32 cat = 0; if (!cmp_category(fl, cat)) return err(at, "the comparison category type is missing"), none();
        const i32 d = def_of(cat); if (d < 0) return err(at, "class without a definition"), none();
        const i32 fm = next_field(en(d).child); if (fm < 0) return err(at, "comparison category without a value"), none();
        const u32 ft = var_type(field_name(fm, cat)); if (!ft) return none();
        u32 lv = value(l), rv = value(r), pre = 0;
        if (lv && !pure_(lv)) { const u32 w = hidden(nocv(l.t)); pre = comma(pre, assign(use(w), lv)); lv = use(w); }
        if (rv && !pure_(rv)) { const u32 w = hidden(nocv(r.t)); pre = comma(pre, assign(use(w), rv)); rv = use(w); }
        const u32 lt = node(X_BIN, K_BOOL, lv, rv, '<');
        const u32 gt = node(X_BIN, K_BOOL, lv, rv, '>');
        u32 sel = node(X_COND, ft, lt, num(ft, -1), node(X_COND, ft, gt, num(ft, 1), num(ft, 0)));
        if (fl) { const u32 eq = node(X_BIN, K_BOOL, lv, rv, P2('=', '=')); sel = node(X_COND, ft, lt, num(ft, -1), node(X_COND, ft, gt, num(ft, 1), node(X_COND, ft, eq, num(ft, 0), num(ft, -128)))); }
        const u32 h = node(X_HOLE, cat); Val fv = made(ft, 0, sel);
        const u32 c = build(node(X_FIELD, ft, h, (u32)fm), ft, &fv, 1, 1, at);
        if (bad) return none();
        return made(cat, 0, node(X_INIT, cat, comma(pre, c), h));
    }
    // An operator on classes or enums: finds the operator function. Returns false if the built-in one must be used.
    NI bool overloaded(u64 op, const Val* a, int n, const Scope& s, u32 at, Val& out, bool post = false) {
        bool any = false; for (int i = 0; i < n; i++) any |= a[i].t && (is_class(a[i].t) || is_enum(a[i].t)); if (!any || bad) return false; for (int i = 0; i < n; i++) if (a[i].t && ty(a[i].t).dep) { out = unknown(); return true; }
        const u64 h = h_oper(op); Pick m, f; bool im = false, jf = false; Room<Val, 3> b(*this); for (int i = 0; i < n; i++) b[i] = a[i]; int nb = n; if (post) b[nb++] = val(K_INT, 0);
        if (is_class(a[0].t) && def_of(a[0].t) >= 0) { Room<Set, 1> S_(*this, true); Set& S = S_[0]; const Name q = member(a[0].t, h, false); if (q.kind == N_ENT || q.kind == N_TMPL) all_of(S, q, h); im = choose_fn(S, 0, b + 1, nb - 1, &a[0], m); }
        if (stopped()) { err(at, "stopped"); return true; }
        if (op != '=' && op != '[' && op != '(' && op != ARROW) { Room<Set, 1> S_(*this, true); Set& S = S_[0]; for (i32 ns = s.ns;; ns = en(ns).ns) { const int k = S.n; in_scope(S, ns_scope(ns), h, 0); if (S.n > k || ns < 0) break; } for (int i = 0; i < n; i++) if (a[i].t) near_(S, a[i].t, h); jf = choose_fn(S, 0, b, nb, nullptr, f); if (stopped()) { err(at, "stopped"); return true; } }
        if (im && jf) { bool x = false, y = false; const int c0 = m.cost[nb - 1]; if (c0 < f.cost[0]) x = true; if (c0 > f.cost[0]) y = true; for (int i = 1; i < nb; i++) { if (m.cost[i - 1] < f.cost[i]) x = true; if (m.cost[i - 1] > f.cost[i]) y = true; } if (x == y) { const bool tm = en(m.e).flags & F_TEMPLATE, tf = en(f.e).flags & F_TEMPLATE; if (tm != tf) { x = !tm; y = tm; } else { x = true; y = false; } } if (x) jf = false; else im = false; }
        if (im) { if (m.amb) { err(at, "ambiguous operator"); return true; } out = call_fn(m, &a[0], b + 1, nb - 1, at, false); return true; }
        if (jf) { if (f.amb) { err(at, "ambiguous operator"); return true; } out = call_fn(f, nullptr, b, nb, at, false); return true; }
        if (!bad && !stopped() && op == P2('!', '=')) { // C++20 rewritten candidate: a != b uses operator==
            Val z; if (overloaded(P2('=', '='), a, n, s, at, z)) { if (bad) return true; const Val t = truth(z, at); if (bad) return true; out = val(K_BOOL, !t.v, t.known); if (emit && !t.known) out.n = node(X_UN, K_BOOL, value(t), 0, '!'); return true; }
        }
        if (!bad && !stopped() && n == 2 && (op == '<' || op == '>' || op == P2('<', '=') || op == P2('>', '='))) { // C++20 rewritten candidate: a < b uses (a <=> b) < 0
            Val z; if (overloaded(P3('<', '=', '>'), a, n, s, at, z)) {
                if (bad) return true;
                Val zero = val(K_INT, 0); zero.lit = true; const Val pair[2] = { z, zero }; Val cmp;
                if (overloaded(op, pair, 2, s, at, cmp)) { if (bad) return true; out = cmp; return true; }
                if (z.t && !ty(z.t).dep && !is_class(z.t)) { out = arith(z, zero, op, 9, at); return true; }
            }
        }
        return false;
    }
    NI Val scalar(const Val& v, u32 at) { // a class used where only a number or pointer fits: its one conversion function
        if (!is_class(v.t)) return v; const i32 d = def_of(v.t); if (d >= 0) { i32 f = -1; u32 c = nocv(v.t); u32 guard = 0; while (guard++ < 8) { f = find(en(def_of(c)).sub, h_conv); if (f >= 0) break; u32 b[8]; if (!bases(c, b)) break; c = b[0]; if (def_of(c) < 0) break; } if (f >= 0 && !(en(f).flags & (F_TEMPLATE | F_EXPLICIT))) { Pick k; k.e = f; k.cls = c; k.args = 0; k.n = 0; k.pt = 0; const Val z = call_fn(k, &v, nullptr, 0, at, false); if (!bad) return z; } } err(at, "no operator for this class"); return none();
    }
    NI Val choice(Val l, u32& p, const Scope& s, u32 at) { const Val q = truth(l, at); const bool cs = cst; if (cst && q.known && !q.v) cst = false; branch++; Val a = expr(p, s, 1); cst = cs; if (bad) return none(); if (!isp(p, ':')) { err(p, "':' expected"); return none(); } p++; if (cst && q.known && q.v) cst = false; Val b = expr(p, s, 1); cst = cs; branch--; if (bad) return none();
                l = conditional(q, a, b, at); return l; }
    NI Val and_or(Val l, u32& p, const Scope& s, u32 at, int pr, u64 op) { const Val x = truth(l, at); const bool cs = cst; if (x.known && (pr == 3) == (x.v != 0)) cst = false; branch++; const Val r = expr(p, s, pr + 1); branch--; cst = cs; if (bad) return none(); if (ty(r.t).dep || ty(x.t).dep) { l = unknown(); return l; } const Val y = truth(r, at); if (bad) return none(); l = val(K_BOOL, pr == 3 ? (x.v || y.v) : (x.v && y.v), (x.known && y.known) || (x.known && (pr == 3 ? x.v != 0 : x.v == 0))); if (emit && !l.known) l.n = node(X_BIN, K_BOOL, value(x), value(y), (u32)op); return l; }
    NI Val after(Val l, const Val& r) { Val o = r; if (emit && l.n) { if (nd(l.n).op == X_INIT) l.n = as_lvalue(l); if (r.cat) { const u32 n = as_lvalue(r); o.n = node(X_DEREF, r.t, node(X_COMMA, mk(K_PTR, r.t), l.n, addr(n, r.t))); } else if (r.n && nd(r.n).op == X_INIT) nd(r.n).a = comma(l.n, nd(r.n).a); else o.n = node(X_COMMA, r.t, l.n, value(r)); o.known = false; } return o; } // l, r
    NI Val expr(u32& p, const Scope& s, int min) {
        if (low()) { err(p, "nested too deeply"); return none(); }
        Val l = unary(p, s);
        while (!bad) {
            u64 op = 0; u32 len = 0; int pr = binary(p, op, len); if (!pr || (pr == -1 ? min > 0 : pr < min)) break; const u32 at = p; p += len;
            if (pr == 2) { l = choice(l, p, s, at); continue; }
            if (pr == 3 || pr == 4) { l = and_or(l, p, s, at, pr, op); continue; }
            Val r = pr == 1 && isp(p, '{') ? listval(p, &s) : expr(p, s, pr == 1 || pr == -1 ? 1 : pr + 1); if (bad) break;
            if (pr == -1) { l = after(l, r); continue; }
            if ((l.t && ty(l.t).dep) || (r.t && ty(r.t).dep)) { l = unknown(); continue; }
            {
                const Val ab[2] = { l, r };
                // An implicitly declared copy/move assignment operator belongs to this class and
                // hides base operator=; synthesize it instead of selecting an inherited one.
                const i32 ld = pr == 1 && op == '=' && is_class(l.t) ? def_of(l.t) : -1;
                const bool implicit_class_assign = ld >= 0 && find(en(ld).sub, h_oper('=')) < 0;
                Val o;
                if (!implicit_class_assign && overloaded(op, ab, 2, s, at, o)) { l = o; continue; }
                if (bad) break;
            }
            if (pr == 14) { l = to_member(l, r, op, at); continue; }
            l = pr == 1 ? assignment(l, r, op, at) : arith(l, r, op, pr, at);
        }
        return bad ? none() : l;
    }
    NI Val conditional(const Val& q, Val a, Val b, u32 at) {
        if (ty(q.t).dep || (a.t && ty(a.t).dep) || (b.t && ty(b.t).dep)) return unknown(); if (a.cat > 3 || b.cat > 3) { err(at, "this ?: is not supported yet"); return none(); } const u32 x = a.t, y = b.t; Val r;
        if (a.cat && a.cat == b.cat && uncv(x) == uncv(y)) { const u32 t = mkcv(uncv(x), cvof(x) | cvof(y)); r = Val{ t, a.cat, false, 0 }; if (q.known) { r = q.v ? a : b; r.t = t; return r; } if (emit) { const u32 pt = mk(K_PTR, t); r.n = node(X_DEREF, t, node(X_COND, pt, value(q), addr(as_lvalue(a), t), addr(as_lvalue(b), t))); } return r; }
        u32 t; const u32 u = nocv(x), w = nocv(y);
        if (u == w) t = u; else if (is_class(u) || is_class(w)) { const int f = rank(a, w), g = rank(b, u); if ((f >= 0) == (g >= 0)) { const u32 su = is_class(u) ? 0 : u, sw = is_class(w) ? 0 : w; if (f < 0 && g < 0 && !su && !sw) { err(at, "operands of ?: differ"); return none(); } t = su ? su : sw ? sw : w; if (f < 0 && g < 0) { err(at, "operands of ?: differ"); return none(); } } else t = f >= 0 ? w : u; }
        else if (u == K_VOID || w == K_VOID) t = K_VOID; else if ((is_arith(x) || is_enum(x)) && (is_arith(y) || is_enum(y))) t = common(x, y); else if (ty(w).k == K_NULLPTR || (b.lit && b.known && !b.v)) t = decay(x); else if (ty(u).k == K_NULLPTR || (a.lit && a.known && !a.v)) t = decay(y); else if (!(t = common_ptr(x, y))) { err(at, "operands of ?: differ"); return none(); }
        if (t == K_VOID) { r = made(K_VOID, 0, 0); if (emit) r.n = node(X_COND, K_VOID, value(q), node(X_CAST, K_VOID, flat(a)), node(X_CAST, K_VOID, flat(b))); return r; }
        a = cvt(a, decay(t), at); b = cvt(b, decay(t), at); if (bad) return none(); t = decay(t); r = val(t, q.v ? a.v : b.v, q.known && (q.v ? a : b).known); if (!emit || r.known) return r; if (q.known) return q.v ? a : b;
        if (is_class(t)) { const u32 h = node(X_HOLE, t); const u32 f = place(a.n, h), g = place(b.n, h); r.n = node(X_INIT, t, node(X_COND, K_VOID, value(q), node(X_CAST, K_VOID, f ? f : num(K_INT, 0)), node(X_CAST, K_VOID, g ? g : num(K_INT, 0))), h); return r; }
        r.n = node(X_COND, t, value(q), value(a), value(b)); return r;
    }
    NI u32 flat(const Val& v) { if (!emit) return 0; if (v.known && !v.n) return num(K_INT, 0); if (!v.n) return num(K_INT, 0); return nd(v.n).op == X_INIT ? as_lvalue(v) : v.n; } // only for its effects
    NI Val assignment(const Val& l, const Val& r, u64 op, u32 at) {
        const u32 t = l.t; Val z{ t, 1, false, 0 };
        if (is_class(t)) { // no operator= of its own
            if (op != '=') { err(at, "no operator for this class"); return none(); } const Val v = r.cat && r.cat < 3 && base_depth(r.t, t) >= 0 ? r : cvt(r, nocv(t), at); if (bad) return none(); if ((cvof(t) & 1) || !can_assign(t, v.cat != 1)) { err(at, "this class cannot be assigned"); return none(); } if (!emit) return z;
            u32 to = as_lvalue(l), from = to_base(as_lvalue(v), v.t, t); z.n = to; if (trivial(t, 0)) { if (!is_empty(t)) z.n = node(X_ASSIGN, t, to, from, '='); return z; } u32 pre = 0; if (!pure_(to)) { pre = once(from, noref(v.t)); pre = comma(pre, once(to, t)); } z.n = node(X_DEREF, t, comma(comma(pre, special(nocv(t), v.cat != 1 && !(cvof(v.t) & 1) ? 4 : 3, to, from)), addr(to, t))); return z;
        }
        if (l.cat != 1) { err(at, "this cannot be assigned to"); return none(); } if (cvof(t) & 1) { err(at, "this is const"); return none(); } if (!is_scalar(t)) { err(at, "this cannot be assigned to"); return none(); }
        const bool shift = op == P3('<', '<', '=') || op == P3('>', '>', '='); Val v;
        if (op == '=') v = cvt(r, t, at); else { v = scalar(r, at); if (bad) return none(); if (is_ptr(t) ? !is_int(v.t) && !is_enum(v.t) : !is_arith(t) || !(is_arith(v.t) || is_enum(v.t))) { err(at, "operator on this type"); return none(); } } (void)shift;
        if (bad) return none(); z.n = node(X_ASSIGN, t, l.n, value(v), (u32)op); return z;
    }
    NI Val arith(Val l, Val r, u64 op, int pr, u32 at) {
        l = scalar(l, at); if (bad) return none(); r = scalar(r, at); if (bad) return none();
        const u32 a = nocv(l.t), b = nocv(r.t); const bool pa = is_ptr(a), pb = is_ptr(b), cmp = pr == 8 || pr == 9; Val z;
        if (op == P3('<', '=', '>') && !pa && !pb && a != K_NULLPTR && b != K_NULLPTR) return spaceship(l, r, at);
        if (ty(a).k == K_MEMPTR || ty(b).k == K_MEMPTR) { const u32 t = ty(a).k == K_MEMPTR && rank(r, a, false) >= 0 ? a : b; if (pr != 8 || ty(t).k != K_MEMPTR) { err(at, "operator on this type"); return none(); } const Val x = cvt(l, t, at), y = cvt(r, t, at); if (bad) return none(); z = val(K_BOOL, (x.v == y.v) == (op == P2('=', '=')), x.known && y.known); if (!z.known) z.n = node(X_BIN, K_BOOL, value(x), value(y), (u32)op); return z; }
        if (l.cat == 4 || r.cat == 4) { err(at, "comparing functions is not supported yet"); return none(); }
        if (pa || pb || a == K_NULLPTR || b == K_NULLPTR) {
            if (pr == 12 && pa && pb && op == '-') {
                u32 al = 1; (void)sizeof_type(ty(decay(a)).a, at, al); if (bad) return none();
                z = val(K_LLONG, 0, false); z.n = node(X_BIN, K_LLONG, value(l), value(r), '-'); return z;
            }
            if (pr == 12 && (pa ? is_int(b) || is_enum(b) : (is_int(a) || is_enum(a)) && op == '+')) { const u32 t = decay(pa ? a : b); if (nocv(ty(t).a) == K_VOID || (is_class(ty(t).a) && !define(nocv(ty(t).a)))) { err(at, "arithmetic on this pointer"); return none(); } z = val(t, 0, false); z.n = node(X_BIN, t, value(l), value(r), (u32)op); return z; }
            const bool zl = a == K_NULLPTR || (l.known && l.lit && !l.v), zr = b == K_NULLPTR || (r.known && r.lit && !r.v); if (cmp && ((pa && (pb || zr)) || (zl && (pb || zr)))) { if (pa && pb && !common_ptr(a, b)) { err(at, "comparing pointers to different types"); return none(); } z = val(K_BOOL, op == P2('=', '=') ? l.v == r.v : l.v != r.v, l.known && r.known && pr == 8); if (emit && !z.known) { const u32 vp = mk(K_PTR, K_VOID); z.n = node(X_BIN, K_BOOL, node(X_CAST, vp, value(l)), node(X_CAST, vp, value(r)), (u32)op); } return z; }
            err(at, "operator on a pointer"); return none();
        }
        if (cmp && a == b && is_enum(a)) { l.t = r.t = underlying(a); l.cat = r.cat = 0; } else if (!(is_arith(a) || (is_enum(a) && !(en((i32)ty(a).a).flags & F_SCOPED))) || !(is_arith(b) || (is_enum(b) && !(en((i32)ty(b).a).flags & F_SCOPED)))) { err(at, "operator on this type"); return none(); }
        const u32 t = pr == 11 ? common(l.t, K_INT) : common(l.t, r.t); if (is_float(t) && (pr == 5 || pr == 6 || pr == 7 || pr == 11 || op == '%')) { err(at, "operator on this type"); return none(); } const bool u = is_unsigned(t), k = l.known && r.known && !is_float(t); const i64 x = pr == 11 ? l.v : fit(l.v, t), y = pr == 11 ? r.v : fit(r.v, t); i64 v = 0;
        switch (op) {
        case '*': v = (i64)((u64)x * (u64)y); break; case '+': v = (i64)((u64)x + (u64)y); break; case '-': v = (i64)((u64)x - (u64)y); break;
        case '/': case '%': if (k && !y) { if (cst || !emit) err(at, "division by zero in a constant"); z = val(t, 0, false); z.n = node(X_BIN, t, value(l), value(r), (u32)op); return z; } if (k) v = op == '/' ? (u ? (i64)((u64)x / (u64)y) : y == -1 ? (i64)(0 - (u64)x) : x / y) : (u ? (i64)((u64)x % (u64)y) : y == -1 ? 0 : x % y); break;
        case P2('<', '<'): v = (i64)((u64)x << (y & 63)); break; case P2('>', '>'): v = u ? (i64)((u64)x >> (y & 63)) : x >> (y & 63); break;
        case '&': v = x & y; break; case '|': v = x | y; break; case '^': v = x ^ y; break; case P2('=', '='): v = x == y; break; case P2('!', '='): v = x != y; break;
        case '<': v = u ? (u64)x < (u64)y : x < y; break; case '>': v = u ? (u64)x > (u64)y : x > y; break; case P2('<', '='): v = u ? (u64)x <= (u64)y : x <= y; break; case P2('>', '='): v = u ? (u64)x >= (u64)y : x >= y; break;
        }
        z = cmp ? val(K_BOOL, v, k) : val(t, k ? fit(v, t) : 0, k); if (!k) z.n = node(X_BIN, z.t, value(l), value(r), (u32)op); return z;
    }

    NI Val cast(u32 t, const Val& v, u32 at) { // an explicit conversion
        if (bad) return none(); if (nocv(t) == K_VOID && is_class(v.t)) { u32 n = 0; if (emit) n = v.cat ? addr(as_lvalue(v), v.t) : v.n && nd(v.n).op == X_INIT ? as_lvalue(v) : v.n; return made(K_VOID, 0, emit ? node(X_CAST, K_VOID, n) : 0); } if (ty(t).dep || (v.t && ty(v.t).dep)) return unknown();
        if (isref(t)) {
            const u32 x = ty(t).a; Val r{ x, (u8)(ty(t).k == K_LREF ? 1 : 2), v.known, v.v }; r.e = v.e; r.cls = v.cls; r.args = v.args; if (v.cat == 0 || v.cat == 5) { if (ty(t).k == K_LREF && cvof(x) != 1) { err(at, "reference to a temporary"); return none(); } r.known = false; r.n = bind(v, t, at); return r; }
            if (!emit) { if (!is_class(v.t) || !is_class(x)) r.known = v.known && uncv(v.t) == uncv(x); return r; } if (v.known && uncv(v.t) == uncv(x)) { r.n = v.n; r.known = r.cat == 1; if (r.known) return r; } const u32 n = as_lvalue(v); if (bad) return none(); r.known = false;
            if (uncv(v.t) == uncv(x)) r.n = n; else if (derives(v.t, x)) r.n = to_base(n, v.t, x); else { if (is_class(v.t) && is_class(x) && derives(x, v.t)) r.n = node(X_DEREF, x, to_derived(addr(n, v.t), v.t, x, false)); else r.n = node(X_DEREF, x, node(X_CAST, mk(K_PTR, x), addr(n, v.t))); } return r;
        }
        return cvt(v, t, at, true);
    }

    // ------------------------------------------------------------ operands
    NI Val number_(u32 p) { Val v = number(p); v.lit = true; if (!v.known) v.n = node(X_TOK, v.t, p); return v; }
    NI u32 find_local(u64 h) const { for (u32 l = locals; l; l = nd(l).b) if (nd(l).a && tk(nd(l).a).h == h) return l; return 0; }
    NI Val local_value(u32 l, u32 at) {
        if (nd(l).op == L_PACK) { if (packi < 0 || (u32)packi >= nd(l).c) { err(at, "parameter pack without `...`"); return none(); } u32 e = nd(l).d; for (int i = 0; i < packi; i++) e = nd(e).next; l = e; }
        const Node& x = nd(l); if (x.op != L_VAR) { err(at, "this name is not a value"); return none(); } if (!x.t || ty(x.t).dep) return unknown(); Val v{ noref(x.t), 1, false, 0 }; if (emit) v.n = x.c & LF_BYPTR ? node(X_DEREF, v.t, use(l)) : use(l); if (x.c & LF_KNOWN) { v.known = true; v.v = (i64)((u64)nd(x.next).a | (u64)nd(x.next).b << 32); } v.loc = l; v.decl = x.t; return v;
    }
    NI u32 decl_of(const Val& v, u32 t) { (void)v; return t; }
    NI Val field(const Val& obj, const Name& n, u32 at) { // obj.member
        const Ent& x = en(n.e); const u32 t = var_type(n); if (!t) return none(); if (ty(t).dep) return unknown(); if (x.bits && false) err(at, "bit-field"); const u32 q = x.flags & F_MUTABLE ? 0 : cvof(obj.t); Val v{ isref(t) ? noref(t) : mkcv(t, q), (u8)(isref(t) || obj.cat == 1 ? 1 : 2), false, 0 }; v.decl = t; if (!emit) return v;
        u32 o = as_lvalue(obj); if (bad) return none(); o = to_base(o, obj.t, anon_owner(n.cls)); if (n.cls != anon_owner(n.cls)) o = anon_path(o, anon_owner(n.cls), n.cls); if (bad) return none(); v.n = node(X_FIELD, t, o, (u32)n.e); if (isref(t)) v.n = node(X_DEREF, v.t, v.n); return v;
    }
    HD bool is_anon(u32 cls) const { return ty(cls).k == K_CLASS && !en((i32)ty(cls).a).name && ty(cls).own; } // an unnamed struct or union inside a class
    NI i32 anon_member(u32 own, u32 cls) { const i32 d = def_of(own); for (i32 m = en(d).child; m >= 0; m = en(m).sib) if (en(m).kind == E_VAR && (en(m).flags & F_ANON) && !en(m).name && nocv(var_type(field_name(m, own))) == cls) return m; return -1; }
    NI u32 anon_owner(u32 cls) { while (is_anon(cls) && anon_member(ty(cls).own, cls) >= 0) cls = ty(cls).own; return cls; }
    NI u32 anon_path(u32 o, u32 from, u32 to) { if (from == to) return o; const u32 up_ = ty(to).own; o = anon_path(o, from, up_); return node(X_FIELD, to, o, (u32)anon_member(up_, to)); }
    HD Val this_obj() { Val o = made(self, 1, 0); if (emit) o.n = node(X_DEREF, self, self_ptr()); return o; }

    NI Val named(const Name& n, const Val* obj, u32& p, const Scope& s, u32 at, bool direct, bool adl) { // a variable, member or function that was found
        if (n.kind == N_DEP) { while (isp(p, '(') && p != stop) p = tk(p).match + 1; return unknown(); }
        if (n.kind == N_VAL) { if (ty(n.t).k == K_TPARAM) { Val v{ n.t, 3, false, 0 }; return v; } if (ty(n.t).k != K_VALUE) return unknown(); return val(ty(n.t).a, ty(n.t).val); }
        if ((n.kind == N_ENT || n.kind == N_TMPL) && n.e >= 0 && en(n.e).kind == E_CONCEPT) return val(K_BOOL, concept_ok_args(n.e, n.args)); // concept-ids are evaluated
        const bool f = (n.kind == N_ENT || n.kind == N_TMPL) && en(n.e).kind == E_FUNC; if (n.kind != N_ENT && !f) { err(at, "this name is not a value"); return none(); }
        if (!f) {
            const Ent& x = en(n.e); if (x.kind == E_VAR && x.parent >= 0 && !(x.flags & F_STATIC) && n.cls) { if (obj) return field(*obj, n, at); if (!self) { if (emit || cst) { err(at, "no object for this member"); return none(); } const Val o = made(n.cls, 1, 0); return field(o, n, at); } const Val o = this_obj(); return field(o, n, at); }
            Val v = var_value(n, at); if (bad) return none(); if (x.kind == E_ENUMR && in_enum == x.aux + 1) v.t = underlying(v.t); // between the { } of the enum it is still a number
            if (v.cat == 1 || v.cat == 0) { v.e = n.e; v.cls = n.cls; v.args = n.args; } const u32 vt = v.t; v.t = noref(vt); if (isref(vt)) v.cat = 1; if (emit && !v.known && v.cat) { v.n = node(X_GLOBAL, vt, mkinst(n.e | EMIT, n.cls, n.args)); if (isref(vt)) v.n = node(X_DEREF, v.t, v.n); } v.decl = vt; return v;
        }
        if (!isp(p, '(') || p == stop) { Val v{ 0, 4, false, 0 }; v.t = 0; v.e = n.e; v.cls = n.cls; v.args = n.args; Pick k; if (only_one(n, k)) { const u32 ft = fn_type(k); if (bad) return none(); v.t = ft; if (!(k.cls && !(en(k.e).flags & F_STATIC))) { v.cat = 1; v.n = emit ? node(X_DEREF, ft, fn_node(k)) : 0; v.e = 0; v.fn = (u32)k.e + 1; } } return v; }
        Args a(*this); int na = 0; const u32 e = tk(p).match; list(p + 1, e, &s, a, na); p = e + 1; if (bad) return none(); for (int i = 0; i < na; i++) if (a[i].t && ty(a[i].t).dep) return unknown();
        Room<Set, 1> S_(*this, true); Set& S = S_[0]; all_of(S, n, en(n.e).h); if (!n.cls) { for (u32 l = locals; l; l = nd(l).b) if (nd(l).op == L_NS) in_scope(S, ns_scope((i32)nd(l).c), en(n.e).h, 0); if (adl && !obj) for (int i = 0; i < na; i++) if (a[i].t) near_(S, a[i].t, en(n.e).h); }
        return call_set(S, n.args, obj, n.cls, a, na, at, direct);
    }
    NI Val call_set(const Set& S, u32 given, const Val* obj, u32 cls, const Val* a, int na, u32 at, bool direct) {
        if (given && ty(given).dep && false) return unknown(); Val me; if (!obj && cls && self) { me = this_obj(); if (derives(self, cls) || nocv(self) == cls) obj = &me; }
        Pick k; if (!choose_fn(S, given, a, na, obj, k)) { err(at, stopped() ? "stopped" : "no function fits this call"); return none(); } if (k.amb) { err(at, "this call is ambiguous"); return none(); }
        const bool st = en(k.e).flags & F_STATIC; if (k.cls && !st && !obj && !(en(k.e).flags & F_FRIEND) && (emit || cst)) { err(at, "no object for this member function"); return none(); } return call_fn(k, st || !k.cls || (en(k.e).flags & F_FRIEND) ? nullptr : obj, a, na, at, direct);
    }
    NI bool only_one(const Name& n, Pick& k) { // a function name that can only mean one function
        Room<Set, 1> S_(*this, true); Set& S = S_[0]; all_of(S, n, en(n.e).h); i32 f = -1; u32 cls = 0, l0 = 0; for (int h = 0; h < S.n; h++) for (i32 i = S.head[h]; i >= 0; i = en(i).next) if (en(i).kind == E_FUNC) { if ((en(i).flags & F_TEMPLATE) && !n.args) return false; const u32 sb = bad; const char* sm = msg; bad = 0; u32 ar = 0; if (en(i).flags & F_TEMPLATE) ar = infer(i, S.cls[h], n.args, nullptr, 0); const u32 l = (en(i).flags & F_TEMPLATE) && !ar ? 0 : sig(i, S.cls[h], ar); const bool ok = !bad && l; bad = sb; msg = sm; if (!ok) continue; if (f >= 0 && l != l0) return false; if (f < 0 || en(i).body) { f = i; k.args = ar; } cls = S.cls[h]; l0 = l; }
        if (f < 0) return false; k.e = f; k.cls = cls; k.pt = l0; k.n = 0; k.amb = false; return true;
    }
    NI u32 fn_type(const Pick& k) { const Ent& x = en(k.e); const u32 r = result(k.e, k.cls, k.args); if (!r) return 0; u32 fl = nothrow(k.e, k.cls, k.args) ? FF_NOEXCEPT : 0; if (x.flags & F_ELLIPSIS) fl |= FF_ELLIPSIS; if (x.flags & F_CONST) fl |= FF_CONST; if (x.flags & F_VOLATILE) fl |= FF_VOLATILE; if (x.flags & F_LREF) fl |= FF_LREF; if (x.flags & F_RREF) fl |= FF_RREF; return bad ? 0 : mk(K_FUNC, r, fl, k.pt); }
    NI u64 oper_name(u32& p) { // p at `operator`; leaves p after the name
        u32 q = p + 1; u64 op = tk(q).h; if (isp(q, '(') || isp(q, '[')) q++; if (isid(q) && isp(q + 1, '[')) { op = mix(op, '['); q += 2; } if (isp(q, '>') && isp(q + 1, '>') && (tk(q + 1).adj & 1)) { op = P2('>', '>'); q++; } p = q + 1; return h_oper(op);
    }
    NI Val new_(u32& p, const Scope& s) { // new T(...), new (place) T(...), new T[n]
        const u32 at = p; p++; Args a(*this); Args pa(*this); int na = 0, pna = 0; u32 where = 0; bool given = false, placed = false; throws_ = throws_ ? 2 : 0; if (isp(p, '(') ) { const u32 e = tk(p).match; u32 q = p + 1; const u32 sb = bad; const char* sm = msg; const bool em = emit; emit = false; ptype(q, s); emit = em; const bool type = !bad && q == e; bad = sb; msg = sm; if (!type) { list(p + 1, e, &s, pa, pna); if (bad) return none(); p = e + 1; if (pna == 1) { const u32 b0 = bad; const char* m0 = msg; const Val wv = cvt(pa[0], mk(K_PTR, K_VOID), at); if (!bad && ty(wv.t).k == K_PTR) { where = value(wv); given = true; } else { bad = b0; msg = m0; } } if (!given && pna > 0) placed = true; } }
        const bool par = isp(p, '('); const u32 pe = par ? tk(p).match : 0; if (par) p++; u32 t = specs(p, s); while (t && (isp(p, '*') || isk(p, h_const))) { t = isp(p, '*') ? mkptr(t, p) : mkcv(t, 1); p++; } if (!t) return none(); if (par) p = pe + 1; if (ty(t).dep) { if (isp(p, '[') || isp(p, '(') || isp(p, '{')) p = skip(p); if (isp(p, '(')) p = skip(p); return unknown(); }
        const u32 pt = mk(K_PTR, t); Val count = val(K_ULLONG, 1); const bool arr = isp(p, '['); if (arr) { const u32 e = tk(p).match; u32 q = p + 1; const u32 ps = stop; stop = 0; count = cvt(expr(q, s, 0), K_ULLONG, at); stop = ps; p = e + 1; if (bad) return none(); }
        u32 al = 1; const u32 z = sizeof_type(t, at, al); if (bad) return none(); u32 alloc = 0;
        if (placed && !arr && !emit) { // dry pass: operator new must exist but the call itself is only built when emitting
            const u64 hnew = h_oper(h_new); Room<Set, 1> S_(*this, true); Set& S = S_[0];
            for (i32 ns = s.ns;; ns = en(ns).ns) { const int k = S.n; in_scope(S, ns_scope(ns), hnew, 0); if (S.n > k || ns < 0) break; }
            for (int i = 0; i < pna; i++) if (pa[i].t) near_(S, pa[i].t, hnew);
            Room<Val, MAXA> b(*this); b[0] = val(K_ULLONG, z); for (int i = 0; i < pna; i++) b[i + 1] = pa[i];
            Pick f; if (!choose_fn(S, 0, b, pna + 1, nullptr, f)) { err(at, "no matching operator new"); return none(); } if (f.amb) { err(at, "ambiguous operator new"); return none(); }
        } else if (placed && !arr && emit) {
            const u64 hnew = h_oper(h_new); Room<Set, 1> S_(*this, true); Set& S = S_[0];
            for (i32 ns = s.ns;; ns = en(ns).ns) { const int k = S.n; in_scope(S, ns_scope(ns), hnew, 0); if (S.n > k || ns < 0) break; }
            for (int i = 0; i < pna; i++) if (pa[i].t) near_(S, pa[i].t, hnew);
            Room<Val, MAXA> b(*this); b[0] = val(K_ULLONG, z); for (int i = 0; i < pna; i++) b[i + 1] = pa[i];
            Pick f; if (!choose_fn(S, 0, b, pna + 1, nullptr, f)) { err(at, "no matching operator new"); return none(); } if (f.amb) { err(at, "ambiguous operator new"); return none(); }
            const Val vr = call_fn(f, nullptr, b, pna + 1, at, false); if (bad) return none();
            const Val vp = cvt(vr, mk(K_PTR, K_VOID), at); if (bad) return none(); alloc = value(vp);
        }
        int how = 0; na = 0; Val l; if (isp(p, '(') && p != stop) { how = 1; list(p + 1, tk(p).match, &s, a, na); p = tk(p).match + 1; } else if (isp(p, '{')) { how = 2; l = listval(p, &s); a[0] = l; na = 1; } if (bad) return none();
        if (arr) { const u32 w = emit ? hidden(pt) : 0; const u32 code = new_row(w, t, count, z, al, given, where, how, a, na, at); return bad ? none() : made(pt, 0, comma(code, use(w))); }
        const u32 w = emit ? hidden(pt) : 0; u32 code = 0; if (emit) { const u32 size = num(K_ULLONG, z); code = assign(use(w), node(X_CAST, pt, given ? where : placed ? alloc : rt(0, mk(K_PTR, K_VOID), size))); }
        code = comma(code, build(node(X_DEREF, t, use(w)), t, a, na, how, at)); if (bad) return none(); return made(pt, 0, comma(code, use(w)));
    }
    NI Val delete_(u32& p, const Scope& s) {
        const u32 at = p; p++; const bool arr = isp(p, '['); if (arr) p += 2; const Val v = unary(p, s); if (bad) return none(); if (ty(v.t).dep) return unknown(); const u32 t = decay(v.t); if (ty(t).k != K_PTR) { err(at, "not a pointer"); return none(); } const u32 c = ty(t).a; if (!emit) return val(K_VOID, 0, false);
        const u32 w = hidden(t); if (arr && !trivial(c, F_DTOR)) { const u32 d = delete_row(w, c); return bad ? none() : made(K_VOID, 0, comma(assign(use(w), value(v)), node(X_COND, K_VOID, use(w), node(X_CAST, K_VOID, d), node(X_CAST, K_VOID, num(K_INT, 0))))); } const bool vd = !arr && poly(c) && dtor_slot(c) >= 0; const u32 d = destroy(node(X_DEREF, c, use(w)), c, true, 1); return made(K_VOID, 0, comma(assign(use(w), value(v)), node(X_COND, K_VOID, use(w), node(X_CAST, K_VOID, vd ? d : comma(d, rt(1, K_VOID, use(w)))), node(X_CAST, K_VOID, num(K_INT, 0)))));
    }
    NI Val type_call(u32 t, u32& p, const Scope& s, u32 at) { // T(...) or T{...}
        const bool br = isp(p, '{'); const u32 e = tk(p).match; Args a(*this); int n = 0; if (br) { a[0] = listval(p, &s); n = 1; } else { list(p + 1, e, &s, a, n); p = e + 1; } if (bad) return none(); if (ty(t).dep) return unknown(); for (int i = 0; i < n; i++) if (a[i].t && ty(a[i].t).dep) return unknown();
        if (ty(nocv(t)).k == K_TMPL) { t = class_from(t, a, n, at); if (!t) return none(); if (ty(t).dep) return unknown(); }
        if (!is_class(t)) { if (n > 1) { err(at, "too many values"); return none(); } if (!n) return t == K_VOID ? made(K_VOID, 0, num(K_INT, 0)) : val(nocv(t), 0, !is_float(t)).with(is_float(t) ? num(nocv(t), 0) : 0); return br && !isref(t) ? cvt(a[0], t, at) : cast(t, a[0], at); }
        if (n == 1 && !br) return cast(nocv(t), a[0], at); const u32 h = node(X_HOLE, nocv(t)); const u32 c = build(h, nocv(t), a, n, br ? 2 : 1, at); return bad ? none() : made(nocv(t), 0, node(X_INIT, nocv(t), c, h));
    }
    NI Val signed_(u32& p, const Scope& s) {
        const u32 at = p; const Tok& T = tk(p); const u64 o = T.h; (void)o; (void)at; p++; Val v = unary(p, s); if (bad || (v.t && ty(v.t).dep)) return bad ? none() : unknown(); Val r; if (overloaded(o, &v, 1, s, at, r)) return bad ? none() : r;
                if (o == '!') { v = truth(v, at); if (bad) return none(); r = val(K_BOOL, !v.v, v.known); if (!v.known) r.n = node(X_UN, K_BOOL, value(v), 0, '!'); return r; } v = scalar(v, at); if (bad) return none(); if (o == '+' && is_ptr(v.t)) return cvt(v, decay(v.t), at);
                if (!is_arith(v.t) && !is_enum(v.t)) { err(at, "operator on this type"); return none(); } const u32 t = common(v.t, K_INT); if (o == '~' && is_float(t)) { err(at, "operator on this type"); return none(); } r = val(t, fit(o == '-' ? (i64)(0 - (u64)v.v) : o == '~' ? ~v.v : v.v, t), v.known); if (!v.known) r.n = node(X_UN, t, value(v), 0, (u32)o); return r;
    }
    HD bool member_name(u32 p) const { // C::x, and no operator that belongs to x
        bool two = false; if (isp(p, COLONS)) p++; for (;;) { if (isk(p, h_decltype)) p = tk(p + 1).match + 1; else if (isid(p)) p++; else return false; const u32 a = isp(p, '<') ? angles(p) : 0; if (a && isp(a, COLONS)) p = a; if (!isp(p, COLONS)) break; two = true; p++; if (isk(p, h_template)) p++; }
        return two && !isp(p, '(') && !isp(p, '.') && !isp(p, ARROW) && !isp(p, '[') && !isp(p, '<');
    }
    NI Val member_ptr(const Pick& k, u32 at) { // &C::f
        const u32 f = fn_type(k); if (!f) return none(); Type m{}; m.k = K_MEMPTR; m.a = f; m.own = nocv(k.cls); const u32 t = mk(m); return made(t, 0, emit ? node(X_CAST, t, virtual_(k) ? node(X_FN, 0, mkinst(k.e, k.cls, SPECIAL + SP_VFPTR)) : fn_node(k)) : 0);
    }
    NI Val field_ptr(const Name& n, u32 at) { // &C::x
        const u32 x = var_type(n); if (!x) return none(); if (ty(x).dep) return unknown(); if (isref(x) || en(n.e).bits) { err(at, "a pointer to this member is not possible"); return none(); } Type m{}; m.k = K_MEMPTR; m.a = x; m.own = nocv(n.cls); const u32 t = mk(m); const i64 o = offset(n.cls, n.e, at); return bad ? none() : val(t, o + 1);
    }
    NI Val to_member(Val l, const Val& r, u64 op, u32 at) { // l.*r, l->*r
        if (op != P2('.', '*')) { l = deref(l, at); if (bad) return none(); } const u32 m = nocv(r.t), c = ty(m).own, x = ty(m).a; if (ty(m).k != K_MEMPTR || !is_class(l.t) || (nocv(l.t) != c && !derives(l.t, c))) { err(at, "this is not a pointer to a member of this class"); return none(); }
        const u32 o = emit ? addr(to_base(as_lvalue(l), l.t, c), c) : 0; if (bad) return none(); if (ty(x).k == K_FUNC) { Val v{ m, 6, false, 0 }; v.n = emit ? value(r) : 0; v.e = (i32)o; v.cls = mkcv(c, cvof(l.t)); return v; }
        const u32 t = mkcv(x, cvof(l.t)), pc = mk(K_PTR, K_CHAR); Val v{ t, (u8)(l.cat == 1 ? 1 : 2), false, 0 }; if (emit) v.n = node(X_DEREF, t, node(X_CAST, mk(K_PTR, t), node(X_BIN, pc, node(X_CAST, pc, o), r.known ? num(K_INT, r.v - 1) : node(X_BIN, K_INT, value(r), num(K_INT, 1), '-'), '+'))); return v;
    }
    NI u32 member_code(const Val& v, const Type& F) { // the function of a v.*f, with its object as the first parameter
        List32 l(*this); const u32 n = ln(F.list); if (sret_type(F.a)) { if (n + 2 > MAXT) return err(1, "too many parameters"); const u32 pt = mk(K_PTR, nocv(F.a)); l[0] = mk(K_PTR, nocv(v.cls)); l[1] = pt; for (u32 i = 0; i < n; i++) l[i + 2] = li(F.list, i); return node(X_CAST, mk(K_PTR, mk(K_FUNC, pt, F.n & FF_ELLIPSIS, mklist(l, n + 2))), v.n); } if (n + 1 > MAXT) return err(1, "too many parameters"); l[0] = mk(K_PTR, nocv(v.cls)); for (u32 i = 0; i < n; i++) l[i + 1] = li(F.list, i); return node(X_CAST, mk(K_PTR, mk(K_FUNC, F.a, F.n & FF_ELLIPSIS, mklist(l, n + 1))), v.n);
    }
    NI Val address_of(u32& p, const Scope& s) {
        const u32 at = p; const Tok& T = tk(p); const u64 o = T.h; (void)o; (void)at; p++; if (member_name(p)) { u32 q = p; const Name n = name(q, s, false); if (bad) return none(); if (n.kind == N_ENT && n.cls && en(n.e).kind == E_VAR && en(n.e).parent >= 0 && !(en(n.e).flags & F_STATIC)) { p = q; return field_ptr(n, at); } }
        Val v = unary(p, s); if (bad || (v.t && ty(v.t).dep)) return bad ? none() : unknown(); if (v.cat == 4) { Pick k; if (v.t && v.cls) { const Name n{ N_ENT, 0, v.e, v.cls, v.args }; if (only_one(n, k) && !(en(k.e).flags & F_STATIC)) return member_ptr(k, at); } return v; } Val r; if (is_class(v.t) && overloaded('&', &v, 1, s, at, r)) return bad ? none() : r; if (v.cat != 1) { err(at, "address of a temporary"); return none(); } r = val(mk(K_PTR, v.t), 0, false); if (emit) r.n = addr(as_lvalue(v), v.t); return r;
    }
    NI Val paren(u32& p, const Scope& s) { // (T)x, a fold expression, or ( )
        const u32 at = p; const Tok& T = tk(p); const u64 o = T.h; (void)o; (void)at; const u32 e = T.match, sb = bad, ps = stop; const char* sm = msg; u32 q = p + 1; stop = 0; bool f = fold(p, s); const bool em = emit; emit = false; u32 t = f ? 0 : ptype(q, s); emit = em; stop = ps;
                if (!bad && t && q == e && e + 1 != ps && !isp(e + 1, ')') && !isp(e + 1, ',') && (tk(e + 1).kind != T_P || isp(e + 1, '(') || isp(e + 1, '!') || isp(e + 1, '-') || isp(e + 1, '~') || isp(e + 1, '*') || isp(e + 1, '&') || isp(e + 1, '{') || isp(e + 1, COLONS) || isp(e + 1, P2('+', '+')) || isp(e + 1, P2('-', '-')))) { p = e + 1; const Val v = isp(p, '{') ? listval(p, &s) : unary(p, s); return bad ? none() : cast(t, v, at); } // (T)x
                if (stopped()) { err(at, "stopped"); return none(); } bad = sb; msg = sm; stop = 0; Val v = none(); if (f) v = folded(p, s); else { q = p + 1; v = expr(q, s, 0); if (!bad && q != e) err(q, "')' expected"); }
                stop = ps; p = e + 1; v.decl = 0; v.lit = v.lit && v.known; return bad ? none() : postfix(p, s, v);
    }
    NI Val starred(u32& p, const Scope& s) { const u32 at = p; const Tok& T = tk(p); const u64 o = T.h; (void)o; (void)at; p++; Val v = unary(p, s); if (bad || ty(v.t).dep) return bad ? none() : unknown(); Val r; if (overloaded('*', &v, 1, s, at, r)) return bad ? none() : r; v = scalar(v, at); if (bad) return none(); return deref(v, at); }
    NI Val stepped(u32& p, const Scope& s) { const u32 at = p; const Tok& T = tk(p); const u64 o = T.h; (void)o; (void)at; p++; const Val v = unary(p, s); if (bad || ty(v.t).dep) return bad ? none() : unknown(); Val r; if (overloaded(o, &v, 1, s, at, r)) return bad ? none() : r; return step(v, o, false, at); }
    NI Val size_of(u32& p, const Scope& s) {
        const u32 at = p; const Tok& T = tk(p); const u64 o = T.h; (void)o; (void)at; p++; if (isp(p, DOTS)) { const int n = pack_len(p + 2, p + 3, s); if (n == -1) { err(p + 2, "not a parameter pack"); return none(); } p += 4; return n < 0 ? unknown() : val(K_ULLONG, n); } const bool em = emit, cs = cst; emit = cst = false;
            u32 t = 0; if (isp(p, '(')) { const u32 e = tk(p).match, sb = bad, ps = stop; const char* sm = msg; stop = 0; u32 q = p + 1; bad = 0; t = ptype(q, s); if (bad || q != e) { bad = sb; msg = sm; q = p + 1; Val v = expr(q, s, 0); t = bad ? 0 : v.t; } else bad = sb; stop = ps; p = e + 1; } else { Val v = unary(p, s); t = bad ? 0 : v.t; }
            emit = em; cst = cs; if (!t) return none(); if (ty(t).dep) return unknown(); u32 al = 1; const u32 z = sizeof_type(t, at, al); return bad ? none() : val(K_ULLONG, T.h == h_sizeof ? z : al);
    }
    NI Val no_throw(u32& p, const Scope& s) {
        const u32 at = p; const Tok& T = tk(p); const u64 o = T.h; (void)o; (void)at; const u32 e = tk(p + 1).match, ps = stop; const bool em = emit, cs = cst; const u8 th = throws_; emit = false; cst = false; stop = 0; throws_ = 1; u32 q = p + 2; const Val v = expr(q, s, 0); const bool r = throws_ == 1; throws_ = th; emit = em; cst = cs; stop = ps; p = e + 1; if (bad) return none(); return v.t && ty(v.t).dep ? unknown() : val(K_BOOL, r);
    }
    NI Val named_cast(u32& p, const Scope& s) {
        const u32 at = p; const Tok& T = tk(p); const u64 o = T.h; (void)o; (void)at; const u32 e = angles(p + 1); u32 q = p + 2; const u32 t = ptype(q, s); if (!t) return none(); if (!e || !isp(e, '(')) { err(p, "'(' expected"); return none(); } const u32 ps = stop; stop = 0; u32 r = e + 1; const Val v = expr(r, s, 0); stop = ps; p = tk(e).match + 1; if (bad) return none(); return postfix(p, s, T.h == h_reinterpret_cast && isref(t) ? pun(t, v) : cast(t, v, at));
    }
    NI Val text(u32& p, const Scope& s) { const u32 at = p; const Tok& T = tk(p); const u64 o = T.h; (void)o; (void)at; u32 n = 0; u32 len = 1; while (tk(p).kind == T_STR) { len += str_len(p); p++; n++; } const u32 t = mk(K_ARR, mkcv(T.h == h_L ? K_WCHAR : T.h == h_u ? K_CHAR16 : T.h == h_U ? K_CHAR32 : K_CHAR, 1), len); return postfix(p, s, made(t, 1, node(X_STR, t, at, n))); }
    NI Val by_name(u32& p, const Scope& s) { // T(x), T{x}, or a name
        const u32 at = p; const Tok& T = tk(p); const u64 o = T.h; (void)o; (void)at; 
        if (T.h == h_operator && self && isid(p + 1) && !isk(p + 1, h_new) && !isk(p + 1, h_delete)) { // implicit this->operator T()
            u32 r = p + 1; u32 to = specs(r, s);
            while (to && (isp(r, '*') || isp(r, '&') || isp(r, ANDAND) || isk(r, h_const) || isk(r, h_volatile))) {
                if (isp(r, '*')) to = mkptr(to, r); else if (isp(r, '&')) to = mk(K_LREF, to); else if (isp(r, ANDAND)) to = mk(K_RREF, to); else if (isk(r, h_const)) to = mkcv(to, 1); else to = mkcv(to, 2);
                r++;
            }
            if (bad || !to) return none();
            if (!isp(r, '(')) { err(r, "'(' expected"); return none(); }
            p = tk(r).match + 1;
            Val obj = this_obj(); Pick k; if (conv_fn(obj, to, &k, true) < 0) { err(at, "no matching conversion operator"); return none(); }
            return postfix(p, s, call_fn(k, &obj, nullptr, 0, at, false));
        }
        if (T.h != h_operator) { const u32 sb = bad; const char* sm = msg; bad = 0; u32 q = p; const u32 t = specs(q, s); if (stopped()) { err(at, "stopped"); return none(); } if (!bad && t && (isp(q, '(') || isp(q, '{')) && q != stop) { bad = sb; msg = sm; p = q; return postfix(p, s, type_call(t, p, s, at)); } bad = sb; msg = sm; }
        const bool simple = isid(p) && !isp(p + 1, COLONS) && T.h != h_decltype; u64 h = T.h; Name n{ N_NONE, 0, -1, 0, 0 };
        if (T.h == h_operator) { h = oper_name(p); n = lookup(h, s, false); if (n.kind == N_NONE && isp(p, '(')) n.kind = N_NONE; }
        else if (simple && (isp(p + 1, '(') || (isp(p + 1, '<') && angles(p + 1) && isp(angles(p + 1), '('))) && !find_local(h) && lookup(h, s, false).kind == N_NONE && !bad) { // only found through the types of its arguments
            p++; u32 given = 0; if (isp(p, '<')) given = args(p, s); if (bad) return none(); Args a(*this); int na = 0; const u32 e = tk(p).match; list(p + 1, e, &s, a, na); p = e + 1; if (bad) return none(); Room<Set, 1> S_(*this, true); Set& S = S_[0]; for (int i = 0; i < na; i++) { if (a[i].t && ty(a[i].t).dep) return unknown(); if (a[i].t) near_(S, a[i].t, h); } if (!S.n) { err(at, "this name is not declared"); return none(); } const Val r = call_set(S, given, nullptr, 0, a, na, at, false); return bad ? none() : postfix(p, s, r);
        } else { n = name(p, s); if (bad) return none(); }
        if (n.kind == N_NONE) { err(at, "this name is not declared"); return none(); } const Val r = named(n, nullptr, p, s, at, !simple, simple); return bad ? none() : postfix(p, s, r);
    }
    NI Val requires_expr(u32& p, const Scope& s) { // requires (params) { requirements }
        const u32 at = p; p++; const u32 save_locals = locals; const int pk = packi;
        const bool em = emit, cs = cst; emit = false; cst = true;
        if (isp(p, '(')) {
            const u32 e = tk(p).match; u32 q = p + 1;
            while (q < e && !bad) {
                const u32 qe = arg_end(q, e); u32 r = q, nm = 0; const u32 t0 = specs(r, s);
                u32 t = 0; if (t0 && !bad) t = declarator(r, t0, s, nm);
                if (t && !bad && nm) local(nm, param_type(t), LF_PARAM);
                bad = 0; msg = 0; q = qe + (isp(qe, ',') ? 1 : 0);
            }
            if (isp(p, '(')) p = tk(p).match + 1;
        }
        bool ok = true;
        if (!isp(p, '{')) { emit = em; cst = cs; locals = save_locals; packi = pk; return val(K_BOOL, true); }
        const u32 e = tk(p).match; p++;
        while (p < e && !bad && ok) {
            if (isp(p, ';')) { p++; continue; }
            if (isp(p, '{')) { // compound requirement { expression } [noexcept] [-> type-constraint]
                const u32 ce = tk(p).match; u32 q = p + 1;
                const u32 sb = bad; const char* sm = msg; bad = 0;
                const u32 ps = stop; stop = ce; const Val v = expr(q, s, 1); stop = ps; (void)v;
                const bool good = !bad && q == ce; bad = sb; msg = sm;
                if (!good) { ok = false; p = ce + 1; break; }
                p = ce + 1; if (isk(p, h_noexcept)) p++;
                if (isp(p, ARROW)) p++;
                if (p < e && !isp(p, ';')) p = past(p, ';');
                if (p < e && isp(p, ';')) p++; else if (p == e) break;
            } else if (isk(p, h_typename)) { // type requirement typename T::name;
                p++; u32 q = p; const u32 sb = bad; const char* sm = msg; bad = 0;
                const u32 t = ptype(q, s); const bool good = t && !bad && isp(q, ';');
                bad = sb; msg = sm; if (!good) { ok = false; p = past(p, ';'); if (p < e && isp(p, ';')) p++; break; }
                p = q + 1;
            } else if (isk(p, h_requires)) { // nested requirement requires constraint-expression;
                p++; const u32 semi = past(p, ';'); const u32 sb = bad; const char* sm = msg; bad = 0;
                const u32 ps = stop; stop = semi; Val v = expr(p, s, 0); stop = ps;
                bool good = !bad && p == semi;
                if (good) { const bool em2 = emit, cs2 = cst; emit = false; cst = true; v = truth(v, at); emit = em2; cst = cs2; if (!bad && v.known && !v.v) good = false; }
                bad = sb; msg = sm; if (!good) { ok = false; p = semi; if (p < e && isp(p, ';')) p++; break; }
                p = semi; if (p < e && isp(p, ';')) p++;
            } else { // simple requirement expression;
                const u32 semi = past(p, ';'); const u32 sb = bad; const char* sm = msg; bad = 0;
                const u32 ps = stop; stop = semi; u32 q = p; const Val v = expr(q, s, 1); stop = ps; (void)v;
                const bool good = !bad && q == semi; bad = sb; msg = sm;
                if (!good) { ok = false; p = semi; if (p < e && isp(p, ';')) p++; break; }
                p = semi; if (p < e && isp(p, ';')) p++;
            }
        }
        emit = em; cst = cs; locals = save_locals; packi = pk; p = e + 1;
        return val(K_BOOL, ok);
    }
    NI Val unary(u32& p, const Scope& s) {
        const u32 at = p; const Tok& T = tk(p); if (low()) { err(p, "nested too deeply"); return none(); }
        if (isk(p, h_requires)) { const Val v = requires_expr(p, s); return postfix(p, s, v); }
        if (isk(p, H("typeid"))) { const Val v = typeid_(p, s); return bad ? none() : postfix(p, s, v); }
        if (isk(p, H("__uuidof"))) { const Val v = win_uuidof(p, s); return bad ? none() : postfix(p, s, v); }
        if (isp(p, '[')) { const Val v = lambda_(p, s); return bad ? none() : postfix(p, s, v); }
        if (T.kind == T_NUM) { p++; return postfix(p, s, number_(at)); } if (T.kind == T_CHR) { p++; Val v = letter(at); v.lit = true; return v; }
        if (T.kind == T_STR) return text(p, s);
        if (T.kind == T_P) {
            const u64 o = T.h;
            if (o == '!' || o == '-' || o == '~' || o == '+') return signed_(p, s);
            if (o == P2('+', '+') || o == P2('-', '-')) return stepped(p, s);
            if (o == '*') return starred(p, s);
            if (o == '&') return address_of(p, s);
            if (o == '(') return paren(p, s);
            if (o != COLONS) { err(p, "expression expected"); return none(); }
        }
        if (T.h == h_true || T.h == h_false) { p++; return val(K_BOOL, T.h == h_true); } if (T.h == h_nullptr || T.h == h___nullptr) { p++; return val(K_NULLPTR, 0); }
        if (T.h == h_fn_name) { p++; const u32 t = mk(K_ARR, mkcv(K_CHAR, 1), 1); return postfix(p, s, made(t, 1, node(X_STR, t, 0, 0))); }
        if (T.h == h_this) { if (!self) { err(at, "`this` outside a member function"); return none(); } p++; return postfix(p, s, made(mk(K_PTR, self), 0, self_ptr())); }
        if (T.h == h_new || (isp(p, COLONS) && isk(p + 1, h_new))) { if (isp(p, COLONS)) p++; return new_(p, s); } if (T.h == h_delete || (isp(p, COLONS) && isk(p + 1, h_delete))) { if (isp(p, COLONS)) p++; return delete_(p, s); }
        if (T.h == h_throw) { err(at, "exceptions are not supported yet"); return none(); }
        if (T.h == h_sizeof || T.h == h_alignof || T.h == h___alignof) return size_of(p, s);
        if (T.h == h_noexcept) return no_throw(p, s);
        if (T.h == h_static_cast || T.h == h_const_cast || T.h == h_reinterpret_cast) return named_cast(p, s);
        if (isid(p) && isp(p + 1, '(') && D->src[T.off] == '_' && D->src[T.off + 1] == '_') { bool f; Val v = trait(T.h, p, s, f); if (f || bad) return v; v = builtin(T.h, p, s, f); if (f || bad) return bad ? none() : postfix(p, s, v); }
        if (isid(p) && !isp(p + 1, COLONS)) { const u32 l = find_local(T.h); if (l && nd(l).op != L_TYPE && nd(l).op != L_USE) { p++; return postfix(p, s, local_value(l, at)); } }
        return by_name(p, s);
    }
    NI Val pun(u32 t, const Val& v) { const u32 x = ty(t).a; Val r{ x, (u8)(ty(t).k == K_LREF ? 1 : 2), false, 0 }; if (emit) r.n = node(X_DEREF, x, node(X_CAST, mk(K_PTR, x), addr(as_lvalue(v), v.t))); return r; }
    NI u32 str_len(u32 p) const { const char* c = D->src + tk(p).off; const u32 n = tk(p).len; u32 i = 0, k = 0; while (c[i] != '"') { if (c[i] == 'R') return n; i++; } for (i++; i + 1 < n; i++, k++) if (c[i] == '\\') { i++; if (c[i] == 'x') { while (i + 2 < n && ((c[i + 1] >= '0' && c[i + 1] <= '9') || ((c[i + 1] | 32) >= 'a' && (c[i + 1] | 32) <= 'f'))) i++; } else for (int d = 0; d < 2 && c[i] >= '0' && c[i] <= '7' && c[i + 1] >= '0' && c[i + 1] <= '7'; d++) i++; } return k; }
    NI Val deref(const Val& v, u32 at) { const u32 t = decay(v.t); if (ty(t).k != K_PTR || nocv(ty(t).a) == K_VOID) { err(at, "not a pointer"); return none(); } Val r{ ty(t).a, 1, false, 0 }; if (emit) r.n = node(X_DEREF, r.t, value(v)); return r; }
    NI Val step(const Val& v, u64 op, bool post, u32 at) { if (v.cat != 1 || (cvof(v.t) & 1) || !(is_arith(v.t) || ty(nocv(v.t)).k == K_PTR)) { err(at, "++ or -- on this"); return none(); } Val r{ post ? nocv(v.t) : v.t, (u8)(post ? 0 : 1), false, 0 }; r.n = node(post ? X_POST : X_UN, r.t, v.n, 0, (u32)op); return r; }
    NI Val call_value(Val v, u32& p, const Scope& s, u32 at) { // calling a value: a function object, a function pointer or a pointer to a member function
        if (v.cat == 4) { Name n{}; n.kind = N_ENT; n.e = v.e; n.cls = v.cls; n.args = v.args; return named(n, nullptr, p, s, at, false, false); } // (f)(x)
        Args a(*this); int n = 0; const u32 e = tk(p).match; list(p + 1, e, &s, a, n); p = e + 1; if (bad) return none(); bool dp = false; for (int i = 0; i < n; i++) dp |= a[i].t && ty(a[i].t).dep; if (dp) { return unknown(); }
        if (is_class(v.t)) { const Name m = member(v.t, h_oper('('), false); if (m.kind == N_NONE) { err(at, "this object cannot be called"); return none(); } Room<Set, 1> S_(*this, true); Set& S = S_[0]; all_of(S, m, h_oper('(')); return call_set(S, 0, &v, m.cls, a, n, at, false); }
        u32 f = nocv(v.t); if (ty(f).k == K_PTR || v.cat == 6) f = nocv(ty(f).a); if (ty(f).k != K_FUNC || v.cat == 4) { err(at, "this cannot be called"); return none(); } const Type F = ty(f); const u32 np_ = ln(F.list); if ((u32)n < np_ || ((u32)n > np_ && !(F.n & FF_ELLIPSIS))) { err(at, "wrong number of arguments"); return none(); } if (throws_ && !(F.n & FF_NOEXCEPT)) throws_ = 2; u32 first = 0, last = 0; if (v.cat == 6) { if ((cvof(v.cls) & 1) && !(F.n & FF_CONST)) { err(at, "this function may change its object, which is const"); return none(); } if (emit) { first = last = arg((u32)v.e); v.n = member_code(v, F); } }
        for (int i = 0; i < n && !bad; i++) { const u32 c = i < (int)np_ ? pass(a[i], li(F.list, i), at) : value(cvt(a[i], nocv(a[i].t) == K_FLOAT ? K_DOUBLE : decay(a[i].t), at)); if (bad || !emit) goto next; const u32 g = arg(c); if (last) nd(last).next = g; else first = g; last = g; next:; } if (bad) return none(); const u32 r = F.a, fnn = v.n;
        Val z{ noref(r), (u8)(ty(r).k == K_LREF ? 1 : ty(r).k == K_RREF ? 2 : 0), false, 0 }; if (emit) { if (is_class(r) && !isref(r)) { const u32 h = node(X_HOLE, nocv(r)); u32 c; if (sret_type(r)) { const u32 q = arg(node(X_ADDR, mk(K_PTR, nocv(r)), h)); if (v.cat == 6 && first) { nd(q).next = nd(first).next; nd(first).next = q; } else { nd(q).next = first; first = q; } c = node(X_CALL, mk(K_PTR, nocv(r)), fnn, first); } else c = assign(h, node(X_CALL, nocv(r), fnn, first)); z.n = node(X_INIT, nocv(r), c, h); } else { z.n = node(X_CALL, r, fnn, first); if (isref(r)) z.n = node(X_DEREF, z.t, z.n); } } return z;
    }
    NI Val index_(const Val& v, u32& p, const Scope& s, u32 at) { const u32 e = tk(p).match, ps = stop; stop = 0; u32 q = p + 1; const Val i = isp(q, '{') ? listval(q, &s) : expr(q, s, 0); stop = ps; p = e + 1; if (bad) return none(); if (i.t && ty(i.t).dep) { return unknown(); } const Val ab[2] = { v, i }; Val r; if (overloaded('[', ab, 2, s, at, r)) { return r; } if (bad) return none(); const Val w = arith(v, i, '+', 12, at); if (bad) return none(); return deref(w, at); }
    NI Val postfix(u32& p, const Scope& s, Val v) {
        while (!bad && p != stop && tk(p).kind == T_P) {
            const u64 o = tk(p).h; const u32 at = p; if (o != '.' && o != ARROW && o != '[' && o != '(' && o != P2('+', '+') && o != P2('-', '-')) break;
            if (v.t && ty(v.t).dep) { if (o == '[' || o == '(') p = tk(p).match + 1; else if (o == '.' || o == ARROW) { p++; if (isk(p, h_template)) p++; if (isp(p, '~')) p++; if (isk(p, h_operator)) oper_name(p); else p++; const u32 a = isp(p, '<') ? angles(p) : 0; if (a && isp(a, '(')) p = a; } else p++; v = unknown(); continue; }
            if (o == P2('+', '+') || o == P2('-', '-')) { p++; Val r; if (overloaded(o, &v, 1, s, at, r, true)) { v = r; continue; } if (!bad) v = step(v, o, true, at); continue; }
            if (o == '[') { v = index_(v, p, s, at); continue; }
            if (o == '(') { v = call_value(v, p, s, at); continue; }
            p++; if (o == ARROW) { for (int i = 0; i < 8 && is_class(v.t) && !bad; i++) { Val r; if (!overloaded(ARROW, &v, 1, s, at, r)) { err(at, "no operator-> for this class"); break; } v = r; } if (bad) break; v = deref(v, at); if (bad) break; }
            if (isk(p, h_template)) p++;
            u32 q = p; while (isid(q) && !isp(q, '~')) { const u32 a = isp(q + 1, '<') ? angles(q + 1) : 0; if (a && isp(a, COLONS)) q = a + 1; else if (isp(q + 1, COLONS)) q += 2; else break; } // p.A::~A()
            if (isp(q, '~')) { u32 r = q + 1; if (isk(r, h_decltype)) r = tk(r + 1).match + 1; else { r++; if (isp(r, '<') && angles(r)) r = angles(r); } if (!isp(r, '(')) { err(r, "'(' expected"); break; } p = tk(r).match + 1; const u32 t = v.t; v = made(K_VOID, 0, emit ? destroy(as_lvalue(v), t, q == p) : 0); if (emit && !v.n) v.n = num(K_INT, 0); continue; }
            if (!is_class(v.t)) { err(at, "this is not a class"); break; } if (def_of(v.t) < 0) { err(at, "class without a definition"); break; } Name n; const u32 nt_ = p; bool direct = false;
            if (isk(p, h_operator)) {
                u32 r = p;
                if (isid(r + 1) && !isk(r + 1, h_new) && !isk(r + 1, h_delete)) {
                    p = r + 1; u32 to = specs(p, s);
                    while (to && (isp(p, '*') || isp(p, '&') || isp(p, ANDAND) || isk(p, h_const) || isk(p, h_volatile))) {
                        if (isp(p, '*')) to = mkptr(to, p); else if (isp(p, '&')) to = mk(K_LREF, to); else if (isp(p, ANDAND)) to = mk(K_RREF, to); else if (isk(p, h_const)) to = mkcv(to, 1); else to = mkcv(to, 2);
                        p++;
                    }
                    if (bad || !to) break;
                    if (!isp(p, '(')) { err(p, "'(' expected"); break; }
                    p = tk(p).match + 1;
                    Pick k; if (conv_fn(v, to, &k, true) < 0) { err(r, "no matching conversion operator"); break; }
                    v = call_fn(k, &v, nullptr, 0, r, false); if (bad) break;
                    continue;
                }
                const u64 h = oper_name(r); p = r; n = member(v.t, h, false);
            }
            else if (q != p) { direct = true; n = name(p, Scope{ s.te, s.ta, nocv(v.t), s.ns }); }
            else { n = member(v.t, tk(p).h, false); p++; if (n.kind == N_TMPL && isp(p, '<') && angles(p)) n = apply(n, p, s); }
            if (bad) break; if (n.kind == N_NONE) { err(nt_, "this class has no such member"); break; } const Val o2 = v; v = named(n, &o2, p, s, nt_, direct, false);
        }
        return bad ? none() : v;
    }
    HD u32 over(u32 q) const { const u32 a = isp(q, '<') && isid(q - 1) ? angles(q) : 0; return a ? a : skip(q); } // past one token, or past ( ) and < >
    NI bool fold(u32 p, const Scope&) const { const u32 e = tk(p).match; if (isp(p + 1, DOTS)) return true; for (u32 q = p + 1; q < e; q = over(q)) { if (isp(q, DOTS) && !isk(q - 1, h_sizeof) && q > p + 1 && tk(q - 1).kind == T_P && !isp(q - 1, ')') && !isp(q - 1, ']')) return true; } return false; }
    NI Val folded(u32 p, const Scope& s) { // (... op pack), (pack op ...), (first op ... op pack)
        const u32 e = tk(p).match; u32 d = p + 1; while (!isp(d, DOTS)) d = over(d); const bool left = d == p + 1; u32 a, b; u64 op; bool two = !left && d + 1 < e;
        if (left) { op = tk(d + 1).h; a = d + 2; b = e; } else { op = tk(d - 1).h; a = p + 1; b = d - 1; } bool lfold = left; if (two && pack_len(a, b, s) == -1) { a = d + 2; b = e; lfold = true; }
        const int n = pack_len(a, b, s), pk = packi; if (n == -2) return unknown(); if (n < 0) { err(p, "no parameter pack here"); return none(); } u64 o2 = 0; u32 len = 0; const u32 ps = stop; stop = 0; const int pr = binary(left ? d + 1 : d - 1, o2, len); if (!pr) { err(d, "operator expected"); return none(); }
        Val r = none(); bool have = false; if (two) { u32 q = a == p + 1 ? d + 2 : p + 1; r = expr(q, s, 14); have = true; } if (!n && !have) { stop = ps; if (op == ANDAND || op == P2('|', '|')) return val(K_BOOL, op == ANDAND); if (op == ',') return made(K_VOID, 0, num(K_INT, 0)); err(p, "empty parameter pack"); return none(); }
        for (int j = 0; j < n && !bad; j++) {
            packi = lfold ? j : n - 1 - j; stop = b; u32 q = a; if (pr == 3 || pr == 4) branch++; const Val v = expr(q, s, pr > 0 ? pr + 1 : 1); if (pr == 3 || pr == 4) branch--; stop = 0; if (bad) break; if (!have) { r = v; have = true; continue; } if ((v.t && ty(v.t).dep) || (r.t && ty(r.t).dep)) { r = unknown(); continue; }
            const Val &x = lfold ? r : v, &y = lfold ? v : r; if (pr == 3 || pr == 4) { const Val f = truth(x, p), g = truth(y, p); if (bad) break; Val z = val(K_BOOL, pr == 3 ? f.v || g.v : f.v && g.v, f.known && g.known); if (!z.known) z.n = node(X_BIN, K_BOOL, value(f), value(g), (u32)op); r = z; continue; }
            if (pr == -1) { Val z = made(K_VOID, 0, 0); if (emit) z.n = node(X_COMMA, K_VOID, node(X_CAST, K_VOID, flat(x)), node(X_CAST, K_VOID, flat(y))); r = z; continue; } const Val xy[2] = { x, y }; Val z; if (overloaded(op, xy, 2, s, p, z)) { r = z; continue; } if (!bad) r = pr == 1 ? assignment(x, y, op, p) : arith(x, y, op, pr, p);
        }
        packi = pk; stop = ps; if (n == 1 && !two && (pr == 3 || pr == 4) && !bad && !ty(r.t).dep) r = truth(r, p); return bad ? none() : r;
    }
    NI Val constant(u32& p, const Scope& s, int min) {
        const bool em = emit, cs = cst; emit = false; cst = true; const u8 th = throws_; throws_ = 0; const u32 p0 = p; Val v = expr(p, s, min);
        if (!bad && !v.known && v.t && !ty(v.t).dep && (is_int(v.t) || is_enum(v.t)) && !v.e) { // such as table[1] or f(table + 1): the tree is run
            const u32 nv = vars, sb = bad, lc = locals; const char* sm = msg; const int nt_ = ntemp; emit = true; u32 q = p0; const Val w = expr(q, s, min); emit = false; i64 r = 0; Env e; e.n = 0; e.steps = 0; e.ref = false;
            if (!bad && w.n && ntemp == nt_ && eval(w.n, e, r)) { v.known = true; v.v = fit(r, is_enum(v.t) ? underlying(v.t) : v.t); v.cat = 0; } vars = nv; locals = lc; ntemp = nt_; if (!stopped()) { bad = sb; msg = sm; }
        }
        emit = em; cst = cs; throws_ = th; return v;
    }
    enum : u32 { RT_MALLOC, RT_FREE, RT_MEMCPY, RT_MEMSET, RT_STRLEN, RT_WCSLEN, RT_MEMCMP, RT_MEMCHR, RT_WMEMCHR, RT_WMEMCMP, RT_INF, RT_INFF, RT_NAN, RT_NANF, RT_NANS, RT_NANSF }; // C functions, see library() in print.cuh
    NI Val builtin(u64 h, u32& p, const Scope& s, bool& f) {
        f = false; if (h == H("__builtin_offsetof")) { f = true; return win_offsetof(p, s); }
        const u32 at = p, e = tk(p + 1).match; const u64 lib[] = { H("__builtin_strlen"), H("__builtin_wcslen"), H("__builtin_memcmp"), H("__builtin_char_memchr"), H("__builtin_wmemchr"), H("__builtin_wmemcmp"), H("__builtin_huge_val"), H("__builtin_huge_valf"), H("__builtin_nan"), H("__builtin_nanf"), H("__builtin_nans"), H("__builtin_nansf") };
        for (u32 i = 0; i < 12; i++) if (lib[i] == h) {
            f = true; Args a(*this); int n = 0; list(p + 2, e, &s, a, n); p = e + 1; if (bad) return none(); for (int k = 0; k < n; k++) if (a[k].t && ty(a[k].t).dep) return unknown(); if (i >= 6) return made(i & 1 ? K_FLOAT : K_DOUBLE, 0, rt(RT_STRLEN + i, i & 1 ? K_FLOAT : K_DOUBLE, 0));
            const int want = i < 2 ? 1 : 3; if (n != want) { err(at, "wrong number of arguments"); return none(); } const u32 cp = mk(K_PTR, mkcv(K_CHAR, 1)), wp = mk(K_PTR, mkcv(K_WCHAR, 1)), vp = mk(K_PTR, mkcv(K_VOID, 1)), r = i < 2 ? K_ULLONG : i == 3 ? cp : i == 4 ? wp : K_INT; const u32 first = i == 0 || i == 3 ? cp : i == 2 ? vp : wp;
            u32 v[3]; for (int k = 0; k < n; k++) v[k] = arg(value(cvt(a[k], k == 2 ? K_ULLONG : k == 1 && i == 3 ? K_INT : k == 1 && i == 4 ? K_WCHAR : first, at))); if (bad) return none(); return made(r, 0, rt(RT_STRLEN + i, r, v[0], n > 1 ? v[1] : 0, n > 2 ? v[2] : 0));
        }
        if (h == H("__builtin_bit_cast")) { f = true; u32 q = p + 2; const u32 t = nocv(ptype(q, s)); if (bad || !isp(q, ',')) { err(q, "',' expected"); return none(); } const Val v = expr(++q, s, 1); if (!bad && q != e) err(q, "')' expected"); p = e + 1; if (bad) return none(); if (ty(t).dep || (v.t && ty(v.t).dep)) return unknown(); if (v.known && (is_int(t) || is_enum(t)) && (is_int(v.t) || is_enum(v.t))) return cvt(v, t, at, true); if (!emit) return made(t, 0, 0);
            const u32 o = hidden(t); u32 from = v.cat ? as_lvalue(v) : 0, code = 0; if (!from) { const u32 w = hidden(nocv(v.t)); code = is_class(v.t) ? place(v.n, use(w)) : assign(use(w), value(v)); from = use(w); } if (bad) return none(); return made(t, 0, comma(comma(code, rt(RT_MEMCPY, K_VOID, arg(addr(use(o), t)), arg(addr(from, v.t)), arg(num(K_ULLONG, (i64)arr_size(t, at))))), use(o))); }
 const u64 names[] = { H("__builtin_addressof"), H("__builtin_launder"), H("__builtin_assume_aligned"), H("__assume"), H("__builtin_expect"), H("__builtin_unreachable") }; int w = -1; for (int i = 0; i < 6; i++) if (names[i] == h) w = i; if (w < 0) return none(); f = true;
        Args a(*this); int n = 0; list(p + 2, e, &s, a, n); p = e + 1; if (bad) return none(); for (int i = 0; i < n; i++) if (a[i].t && ty(a[i].t).dep) return unknown(); if (w == 3 || w == 5) return made(K_VOID, 0, num(K_INT, 0)); if (!n) { err(at, "missing argument"); return none(); }
        if (w == 0) { Val r = val(mk(K_PTR, a[0].t), 0, false); if (emit) r.n = addr(as_lvalue(a[0]), a[0].t); return r; } if (w == 2) { return cvt(a[0], decay(a[0].t), at); } return cvt(a[0], decay(a[0].t), at);
    }
