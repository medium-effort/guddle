    // Part of struct Sema: function bodies, constructors and destructors, virtual tables, constexpr functions.
    static constexpr u32 SPECIAL = 0xFFFF0000u; // instead of template arguments: a function the compiler writes itself. + SP_x + 16 * table + 256 * place in the table
    enum : u32 { SP_CTOR, SP_COPY, SP_MOVE, SP_ASSIGN, SP_MOVE_ASSIGN, SP_DTOR, SP_VTABLE, SP_DELETE /* destroys, and frees the memory if asked to */, SP_THUNK /* corrects `this` and calls the real function */, SP_INHERIT /* a constructor, without the base that is already there */, SP_STATIC /* a lambda as a normal function */, SP_ARR_NEW /* builds n objects in a row */, SP_ARR_DEL /* destroys them */, SP_VFPTR /* pointer to a virtual member function: looks up the slot and calls it */ };
    struct Chain { u32 first, last; };
    HD void add(Chain& c, u32 n) const { if (!n) return; if (c.last) nd(c.last).next = n; else c.first = n; while (nd(n).next) n = nd(n).next; c.last = n; }
    HD void addx(Chain& c, u32 code) { if (code) add(c, node(S_EXPR, 0, full_expr(code, 0))); }

    // ------------------------------------------------------------ copying, assigning, destroying
    NI u32 special(u32 c, u32 k, u32 to, u32 from) { if (!emit) return 0; const u32 a = arg(addr(to, c)); if (from) nd(a).next = arg(addr(from, c)); return node(X_CALL, K_VOID, node(X_FN, 0, mkinst(def_of(c), nocv(c), SPECIAL + k)), a); }
    NI int kind_of(i32 e, u32 cls) { // which special function is this member? -1: none
        const Ent& x = en(e); if (x.kind != E_FUNC || (x.flags & F_TEMPLATE)) return -1; if (x.flags & F_DTOR) return SP_DTOR; const bool c = x.flags & F_CTOR; if (!c && x.h != h_oper('=')) return -1; if (!x.npar) return c ? SP_CTOR : -1; if (c && x.npar > 1 && !D->par[x.par0 + 1].def) return -1;
        const u32 l = sig(e, cls, 0); if (!l || !ln(l)) return -1; const u32 t = li(l, 0); if (uncv(noref(t)) != nocv(cls)) return -1; return (c ? SP_COPY : SP_ASSIGN) + (ty(t).k == K_RREF);
    }
    NI i32 declared(u32 c, int k) { const i32 d = def_of(c); if (d < 0) return -1; const u64 h = k == SP_DTOR ? h_dtor : k >= SP_ASSIGN ? h_oper('=') : h_ctor; for (i32 i = find(en(d).sub, h); i >= 0; i = en(i).next) if (kind_of(i, nocv(c)) == k) return i; return -1; }
    HD bool copies(u32 c) { return declared(c, SP_COPY) >= 0 || declared(c, SP_MOVE) >= 0; }
    NI bool each_part(u32 c, int what, bool rv) { // can every base and field be copied (0) or assigned (1)?
        const i32 d = def_of(c); if (d < 0) return false; u32 b[8]; const u32 n = bases(nocv(c), b); for (u32 i = 0; i < n; i++) if (!(what ? can_assign(b[i], rv) : can_copy(b[i], rv))) return false;
        for (i32 m = en(d).child; m >= 0; m = en(m).sib) if (en(m).kind == E_VAR && !(en(m).flags & F_STATIC)) { u32 t = var_type(field_name(m, nocv(c))); if (!t) return false; if (what && (isref(t) || (cvof(t) & 1))) return false; if (isref(t)) continue; while (ty(nocv(t)).k == K_ARR) t = ty(nocv(t)).a; if (is_class(t) && !(what ? can_assign(t, rv) : can_copy(t, rv))) return false; } return true;
    }
    NI bool can_copy(u32 c, bool rv) {
        c = nocv(c); if (!is_class(c)) return true; if (def_of(c) < 0) return false;
        if (copies(c)) { Val v{ rv ? c : mkcv(c, 1), (u8)(rv ? 2 : 1), false, 0 }; Pick k; return ctor(c, &v, 1, k, false, true) && !(en(k.e).flags & F_DELETED); } if (declared(c, SP_MOVE_ASSIGN) >= 0) return false; return each_part(c, 0, rv);
    }
    NI bool can_assign(u32 c, bool rv) {
        c = nocv(c); if (!is_class(c)) return true; if (def_of(c) < 0) return false; i32 e = rv ? declared(c, SP_MOVE_ASSIGN) : -1; if (e < 0) e = declared(c, SP_ASSIGN); if (e >= 0) return !(en(e).flags & F_DELETED) && (!(en(e).flags & F_DEFAULTED) || each_part(c, 1, rv));
        if (declared(c, SP_MOVE) >= 0 || declared(c, SP_MOVE_ASSIGN) >= 0) return false; return each_part(c, 1, rv);
    }
    NI bool constructible(u32 t, const u32* a, u32 n, u32 at, bool base = false) { // __is_constructible, given the types of the arguments
        if (ty(nocv(t)).k == K_ARR) { while (ty(nocv(t)).k == K_ARR) t = ty(nocv(t)).a; return n == 0 && constructible(t, a, 0, at); } if (nocv(t) == K_VOID || ty(t).k == K_FUNC || ty(nocv(t)).k == K_UARR || n > (u32)MAXA) return false;
        Args v(*this); for (u32 i = 0; i < n; i++) { if (nocv(a[i]) == K_VOID) return false; v[i] = Val{ noref(a[i]), (u8)(ty(a[i]).k == K_LREF ? 1 : 2), false, 0 }; }
        if (!is_class(t)) { if (!n) return !isref(t); if (n > 1) return false; if (isref(t)) return rank(v[0], t) >= 0 || (is_class(v[0].t) && conv_fn(v[0], t, nullptr, true) >= 0); if (is_enum(t)) return is_class(v[0].t) ? rank(v[0], t) >= 0 : nocv(v[0].t) == nocv(t); if (is_class(v[0].t)) return conv_fn(v[0], t, nullptr, true) >= 0; if (nocv(t) == K_BOOL && nocv(v[0].t) == K_NULLPTR) return true; return rank(v[0], t) >= 0; }
        const u32 c = nocv(t); if (!base && abstract(c)) return false; if (def_of(c) < 0) { err(at, "class without a definition"); return false; } Pick k; if (takes_ctors(c) && ctor(c, v, (int)n, k, false, true)) { const Ent& x = en(k.e); if (x.flags & F_DELETED) return false; if (n || !(x.flags & F_DEFAULTED)) return true; }
        if (n == 1 && base_depth(v[0].t, c) >= 0) return !copies(c) && can_copy(c, v[0].cat != 1) && !(cvof(v[0].t) & 2); if (n == 1 && conv_fn(v[0], c, nullptr, true) >= 0) return true; if (n) return false;
        if (own_ctors(c) && declared(c, SP_CTOR) < 0) return false; const i32 d = def_of(c); u32 b[8]; const u32 nb = bases(c, b); for (u32 i = 0; i < nb; i++) if (!constructible(b[i], nullptr, 0, at, true)) return false; if (en(d).flags & F_UNION) return true;
        for (i32 m = en(d).child; m >= 0; m = en(m).sib) if (en(m).kind == E_VAR && !(en(m).flags & F_STATIC) && !en(m).init) { const u32 f = var_type(field_name(m, c)); if (!f || isref(f) || ((cvof(f) & 1) && !is_class(f))) return false; if (is_class(f) && !constructible(f, nullptr, 0, at)) return false; } return true;
    }
    NI bool nothrow_build(u32 t, const u32* a, u32 n) { // only called when it can be built
        while (ty(nocv(t)).k == K_ARR) t = ty(nocv(t)).a; const u8 th = throws_; const bool em = emit, cs = cst; emit = cst = false; throws_ = 1; Args v(*this); for (u32 i = 0; i < n; i++) v[i] = Val{ noref(a[i]), (u8)(ty(a[i]).k == K_LREF ? 1 : 2), false, 0 }; bool r = nothrow_parts(t, v, (int)n); if (throws_ != 1) r = false; throws_ = th; emit = em; cst = cs; return r;
    }
    NI bool nothrow_parts(u32 t, const Val* v, int n) {
        if (!is_class(t)) { if (n) build(0, t, v, n, 1, 1); return true; } const u32 c = nocv(t); const i32 u = declared(c, SP_DTOR); if (u >= 0 && en(u).bits && !nothrow(u, c, 0)) return false; Pick k; if (own_ctors(c) && ctor(c, v, n, k, false, true) && !(en(k.e).flags & F_DEFAULTED)) return nothrow(k.e, c, k.args);
        const i32 d = def_of(c); u32 b[8]; const u32 nb = bases(c, b); for (u32 i = 0; i < nb; i++) { Val x = n ? v[0] : Val{}; x.t = mkcv(b[i], n ? cvof(v[0].t) : 0); if (!nothrow_parts(b[i], &x, n)) return false; }
        for (i32 m = en(d).child; m >= 0; m = en(m).sib) if (en(m).kind == E_VAR && !(en(m).flags & F_STATIC)) { u32 f = var_type(field_name(m, c)); if (isref(f)) continue; while (ty(nocv(f)).k == K_ARR) f = ty(nocv(f)).a; if (!is_class(f)) { if (!n && en(m).init) { field_default(0, f, m, c, 1); } continue; } Val x = n ? v[0] : Val{}; x.t = mkcv(nocv(f), n ? cvof(v[0].t) : 0); if (!nothrow_parts(f, &x, n)) return false; } return true;
    }
    NI u32 destroy(u32 n, u32 t, bool dynamic, u32 free_ = 0) { // code that destroys object n; dynamic: its real class may be a derived one
        if (isref(t) || trivial(t, F_DTOR)) return 0; const Type T = ty(nocv(t)); if (T.k == K_ARR) { if (T.n > 64) return err(1, "arrays of more than 64 objects with a destructor are not supported yet"); u32 c = 0; for (u32 i = T.n; i > 0; i--) c = comma(c, destroy(item_at(n, T.a, i - 1), T.a, false)); return c; }
        const u32 c = nocv(t); const i32 d = def_of(c); if (d < 0) return err(1, "class without a definition"); if (!emit) return 0;
        if (dynamic && poly(c)) { const int s = dtor_slot(c); if (s >= 0) { u32 l[1] = { K_UINT }; const u32 vp = mk(K_PTR, K_VOID), f = node(X_SLOT, vp, n, (u32)s, mklist(l, 1)), a = arg(addr(n, c)); nd(a).next = num(K_UINT, free_); return node(X_CALL, vp, f, a); } }
        const i32 u = declared(c, SP_DTOR); if (u >= 0 && !(en(u).flags & F_DEFAULTED)) return node(X_CALL, K_VOID, node(X_FN, 0, mkinst(u, c, 0)), arg(addr(n, c))); return special(c, SP_DTOR, n, 0);
    }

    // ------------------------------------------------------------ virtual functions
    // A class shares the table of its first base with virtual functions. Every other such base has a table of its own (Sub).
    struct Slots { static constexpr int MAX = 800; i32 e[MAX]; u32 cls[MAX], pt[MAX]; int n; };
    struct Sub { u32 cls, len; u8 path[8]; }; // path: which base to take, step by step
    struct Subs { Sub s[15]; u32 n; };
    NI int main_base(const u32* b, u32 n) { for (u32 i = 0; i < n; i++) if (poly(b[i])) return (int)i; return -1; }
    NI void layout(const u32* b, u32 n, u32* o) { u32 k = 0; for (int w = 1; w >= 0; w--) for (u32 i = 0; i < n; i++) if (poly(b[i]) == (w == 1)) o[k++] = i; } // like Microsoft: bases with virtual functions first
    NI bool base_first(u32 c, u32 i) { // is base i at the start of an object?
        if (base_virt(c, i)) return false;
        u32 b[8], o[8]; const u32 n = bases(c, b); if (is_empty(b[i])) return true; if (poly(c) && main_base(b, n) < 0) return false; layout(b, n, o); for (u32 j = 0; j < n; j++) { if (o[j] == i) return true; if (!is_empty(b[o[j]])) return false; } return false;
    }
    NI void subs(u32 c, Sub at, Subs& l) {
        u32 b[8]; const u32 n = bases(c, b); const int m = main_base(b, n);
        for (u32 i = 0; i < n && !bad; i++) if (poly(b[i])) { Sub x = at; if (x.len >= 8 || l.n >= 15) { err(en(def_of(c)).name, "too many base classes with virtual functions"); return; } x.path[x.len++] = (u8)i; x.cls = b[i]; if ((int)i != m) l.s[l.n++] = x; subs(b[i], x, l); }
    }
    NI void chain(u32 c, const Sub& at, u32* ch) { ch[0] = c; for (u32 i = 0; i < at.len; i++) { u32 b[8]; bases(ch[i], b); ch[i + 1] = b[at.path[i]]; } } // the classes along the path
    NI u32 part_of(u32 n, u32 c, const Sub& at, u32 from) { u32 ch[9]; chain(c, at, ch); for (u32 i = from; i < at.len; i++) n = node(X_BASE, ch[i + 1], n, at.path[i], 0); return n; } // n: an object of the class at step `from`
    NI int same_slot(const Slots& s, i32 m, u32 c, u32& P) { const Ent& x = en(m); for (int i = 0; i < s.n; i++) if (s.e[i] >= 0 && !(en(s.e[i]).flags & F_DTOR) && en(s.e[i]).h == x.h && ((en(s.e[i]).flags ^ x.flags) & F_CONST) == 0) { if (!P) P = sig(m, c, 0); if (P == s.pt[i]) return i; } return -1; }
    NI void replace(u32 c, Slots& s, bool add) { // the functions of class c take the place of those they override. add: new ones come after them
        const i32 d = def_of(c); for (int i = 0; i < s.n; i++) if (s.e[i] == -2 || (en(s.e[i]).flags & F_DTOR)) { const i32 u = declared(c, SP_DTOR); s.e[i] = u >= 0 ? u : -2; s.cls[i] = c; }
        u32 b[8]; const u32 nb = add ? bases(c, b) : 0; const int mb = main_base(b, nb);
        for (i32 m = en(d).child; m >= 0 && !bad; m = en(m).sib) {
            const Ent& x = en(m); if (x.kind != E_FUNC || (x.flags & (F_TEMPLATE | F_STATIC | F_CTOR | F_FRIEND))) continue; if (x.flags & F_DTOR) { if (add && (x.flags & F_VIRTUAL) && dtor_in(s) < 0) push_slot(s, m, c, mklist(nullptr, 0)); continue; }
            u32 P = 0; const int at = same_slot(s, m, c, P); if (at >= 0) { if (emit) same_result(s.e[at], s.cls[at], m, c); s.e[at] = m; s.cls[at] = c; continue; } if (!add) continue;
            bool v = x.flags & F_VIRTUAL; for (u32 i = 0; i < nb && !v; i++) if ((int)i != mb && poly(b[i])) { Room<Slots, 1> t_(*this); Slots& t = t_[0]; slots(b[i], t); v = same_slot(t, m, c, P) >= 0; } if (v) push_slot(s, m, c, P ? P : sig(m, c, 0));
        }
    }
    NI void same_result(i32 e, u32 cls, i32 m, u32 c) { const u32 a = result(e, cls, 0), b = result(m, c, 0); if (bad || a == b) return; const Type x = ty(a), y = ty(b); if (x.k != y.k || (x.k != K_PTR && !isref(a)) || !base_at_start(y.a, x.a)) err(en(m).name, "a virtual function with this other result type is not supported yet"); }
    NI void push_slot(Slots& s, i32 m, u32 c, u32 P) { if (s.n >= Slots::MAX) { err(m >= 0 ? en(m).name : 1, "too many virtual functions"); return; } s.e[s.n] = m; s.cls[s.n] = c; s.pt[s.n++] = P; }
    NI int dtor_in(const Slots& s) const { for (int i = 0; i < s.n; i++) if (s.e[i] == -2 || (en(s.e[i]).flags & F_DTOR)) return i; return -1; }
    NI void slots(u32 c, Slots& s) { // the virtual functions of a class in order, for its main table
        s.n = 0; const i32 d = def_of(c); if (d < 0) return; if (low()) { err(1, "nested too deeply"); return; } u32 b[8]; const u32 n = bases(c, b); const int mb = main_base(b, n); if (mb >= 0) slots(b[mb], s); if (bad) return; replace(c, s, true);
        if (dtor_in(s) < 0) for (u32 i = 0; i < n; i++) if ((int)i != mb && poly(b[i]) && dtor_slot(b[i]) >= 0) { const i32 u = declared(c, SP_DTOR); push_slot(s, u >= 0 ? u : -2, c, mklist(nullptr, 0)); break; }
    }
    NI void table(u32 c, u32 sub, Slots& s, Sub& at) { // table `sub` of class c; 0 is the main one
        at = Sub{ c, 0, {} }; if (!sub) { slots(c, s); return; } s.n = 0; Room<Subs, 1> l_(*this); Subs& l = l_[0]; l.n = 0; subs(c, at, l); if (bad) return; at = l.s[sub - 1]; slots(at.cls, s); u32 ch[9]; chain(c, at, ch); for (u32 j = at.len; j-- > 0 && !bad;) replace(ch[j], s, false);
    }
    NI int slot_index(u32 c, i32 e, u32 pt, bool) { Room<Slots, 1> s_(*this); Slots& s = s_[0]; s.n = 0; slots(c, s); for (int i = 0; i < s.n; i++) if (s.e[i] == e && s.pt[i] == pt) return i; return -1; }
    NI int dtor_slot(u32 c) { Room<Slots, 1> s_(*this); Slots& s = s_[0]; s.n = 0; slots(c, s); return dtor_in(s); }
    HD u32 slot_of(const Pick& k) { return (u32)slot_index(k.cls, k.e, k.pt, true); }
    NI int moved(const Sub& at, const u32* ch, u32 cls) { for (u32 j = 0; j < at.len; j++) if (ch[j] == cls) { for (u32 k = j; k < at.len; k++) if (!base_first(ch[k], at.path[k])) return (int)j; return -1; } return -1; } // the step of the class whose function needs another `this`, or -1
    NI u32 special_fn(u32 c, u32 k) { return node(X_FN, 0, mkinst(def_of(c), c, SPECIAL + k)); }
    NI u32 slot_fn(const Slots& s, int i, u32 c) { if (s.e[i] == -2 || (en(s.e[i]).flags & F_DTOR)) return special_fn(c, SP_DELETE); Pick k; k.e = s.e[i]; k.cls = s.cls[i]; k.args = 0; return member_fn(k); }
    NI void run_vtable(Inst& I, u32 sub) {
        Room<Slots, 1> s_(*this); Slots& s = s_[0]; Sub at; table(I.cls, sub, s, at); if (bad) return; u32 ch[9]; chain(I.cls, at, ch); Chain c{ 0, 0 };
        for (int i = 0; i < s.n && !bad; i++) add(c, s.e[i] >= 0 && (en(s.e[i]).flags & F_PURE) && !(en(s.e[i]).flags & F_DTOR) ? num(K_INT, 0) : moved(at, ch, s.cls[i]) >= 0 ? special_fn(I.cls, SP_THUNK + 16 * sub + 256 * (u32)i) : slot_fn(s, i, I.cls)); I.root = c.first;
    }
    NI void run_thunk(Inst& I, u32 sub, u32 i) {
        begin(I, I.cls, false); Room<Slots, 1> s_(*this); Slots& s = s_[0]; Sub at; table(I.cls, sub, s, at); if (bad) return; u32 ch[9]; chain(I.cls, at, ch); const int j = moved(at, ch, s.cls[i]); if (j < 0) { err(1, "internal error: nothing to correct"); return; }
        const bool dt = s.e[i] == -2 || (en(s.e[i]).flags & F_DTOR); u32 one[1] = { K_UINT }; I.ret = dt ? mk(K_PTR, K_VOID) : result(s.e[i], s.cls[i], 0); I.sig = dt ? mklist(one, 1) : sig(s.e[i], s.cls[i], 0); if (bad) return; const bool big = !isref(I.ret) && sret_type(I.ret);
        for (u32 k = 0; k < ln(I.sig); k++) local(0, li(I.sig, k), LF_PARAM); I.params = param_nodes(0); if (big) { retv = hidden(mkref(nocv(I.ret), false, 1), LF_PARAM); nd(retv).c |= LF_BYPTR; const u32 u = lnode(X_LOCAL, nd(retv).t, retv); nd(u).next = I.params; I.params = u; }
        const u32 cp = mk(K_PTR, K_CHAR), pt = mk(K_PTR, ch[j]), some = node(X_CAST, pt, num(K_ULLONG, 4096)); const u32 off = node(X_BIN, K_LLONG, node(X_CAST, cp, addr(part_of(node(X_DEREF, ch[j], some), I.cls, at, (u32)j), at.cls)), node(X_CAST, cp, some), '-');
        u32 first = 0, last = 0; auto put = [&](u32 n) { n = arg(n); if (last) nd(last).next = n; else first = n; last = n; }; u32 p = I.params;
        put(node(X_CAST, pt, node(X_BIN, cp, node(X_CAST, cp, node(X_SELF, mk(K_PTR, I.cls))), off, '-'))); if (big) { put(node(X_LOCAL, nd(p).t, nd(p).a)); p = nd(p).next; } for (; p; p = nd(p).next) put(node(X_LOCAL, nd(p).t, nd(p).a));
        const u32 call = node(X_CALL, big ? mk(K_PTR, nocv(I.ret)) : I.ret, slot_fn(s, (int)i, I.cls), first); I.root = node(S_BLOCK, 0, I.ret == K_VOID ? node(S_EXPR, 0, call) : node(S_RET, 0, call)); I.vars = vars;
    }
    NI void run_vfptr(Inst& I) { // pointer to a virtual function: call through the object's table
        const u32 cls = I.cls; const i32 e = I.ent; begin(I, cls, en(e).flags & F_CONST); I.sig = sig(e, cls, 0); if (bad) return; I.ret = result(e, cls, 0); if (bad) return; const bool big = !isref(I.ret) && sret_type(I.ret);
        const int slot = slot_index(cls, e, I.sig, true); if (slot < 0) { err(en(e).name, "this virtual function has no table slot"); return; }
        for (u32 k = 0; k < ln(I.sig); k++) local(0, li(I.sig, k), LF_PARAM); I.params = param_nodes(0);
        if (big) { retv = hidden(mkref(nocv(I.ret), false, 1), LF_PARAM); nd(retv).c |= LF_BYPTR; const u32 u = lnode(X_LOCAL, nd(retv).t, retv); nd(u).next = I.params; I.params = u; }
        u32 first = 0, last = 0; auto put = [&](u32 n) { n = arg(n); if (last) nd(last).next = n; else first = n; last = n; }; u32 p = I.params;
        const u32 pt = mk(K_PTR, cls); put(node(X_SELF, pt)); if (big) { put(node(X_LOCAL, nd(p).t, nd(p).a)); p = nd(p).next; } for (; p; p = nd(p).next) put(node(X_LOCAL, nd(p).t, nd(p).a));
        const u32 fn = node(X_SLOT, I.ret, node(X_DEREF, cls, node(X_SELF, pt)), (u32)slot, I.sig);
        const u32 call = node(X_CALL, big ? mk(K_PTR, nocv(I.ret)) : I.ret, fn, first); I.root = node(S_BLOCK, 0, I.ret == K_VOID ? node(S_EXPR, 0, call) : node(S_RET, 0, call)); I.vars = vars;
    }
    NI void run_delete(Inst& I) {
        begin(I, I.cls, false); u32 l[1] = { K_UINT }; I.sig = mklist(l, 1); I.ret = mk(K_PTR, K_VOID); const u32 f = local(0, K_UINT, LF_PARAM); I.params = param_nodes(0); Chain c{ 0, 0 }; const u32 d = destroy(me(), I.cls, false); if (d) add(c, node(S_EXPR, 0, d));
        const u32 sf = node(X_SELF, mk(K_PTR, I.cls)); add(c, node(S_IF, 0, use(f), node(S_EXPR, 0, rt(1, K_VOID, sf)))); add(c, node(S_RET, 0, node(X_SELF, mk(K_PTR, I.cls)))); I.root = node(S_BLOCK, 0, c.first); I.vars = vars;
    }
    NI void run_array(Inst& I, bool del) { // the objects from `this` on; the parameter says how many
        begin(I, I.cls, false); u32 l[1] = { K_ULLONG }; I.sig = mklist(l, 1); I.ret = K_VOID; const u32 n = local(0, K_ULLONG, LF_PARAM); I.params = param_nodes(0); const u32 i = hidden(K_ULLONG), pt = mk(K_PTR, I.cls); Chain c{ 0, 0 };
        const u32 one = node(X_DEREF, I.cls, node(X_BIN, pt, node(X_SELF, pt), use(i), '+')); const u32 code = del ? destroy(one, I.cls, false) : build(one, I.cls, nullptr, 0, 0, 1); if (bad) return;
        add(c, node(S_EXPR, 0, assign(use(i), del ? use(n) : num(K_ULLONG, 0)))); const u32 body = node(S_BLOCK, 0, code ? node(S_EXPR, 0, full_expr(code, 0)) : 0);
        if (del) add(c, node(S_FOR, 0, 0, node(X_POST, K_ULLONG, use(i), 0, P2('-', '-')), 0, body)); else add(c, node(S_FOR, 0, 0, node(X_BIN, K_INT, use(i), use(n), '<'), node(X_POST, K_ULLONG, use(i), 0, P2('+', '+')), body)); I.root = node(S_BLOCK, 0, c.first); I.vars = vars;
    }
    HD u32 shifted(u32 p, u32 t, i64 by, u32 to) { if (!emit) return 0; const u32 cp = mk(K_PTR, K_CHAR); (void)t; return node(X_CAST, to, node(X_BIN, cp, node(X_CAST, cp, p), num(K_LLONG, by), '+')); } // p, moved by some bytes, as a pointer of type `to`
    NI u32 row(u32 t, u32 k, u32 p, u32 n) { if (!emit) return 0; const u32 c = nocv(t); const u32 a = arg(p); nd(a).next = arg(n); return node(X_CALL, K_VOID, node(X_FN, 0, mkinst(def_of(c), c, SPECIAL + k)), a); }
    // Memory from new[] starts with the number of objects if they have to be destroyed.
    NI u32 new_row(u32 w, u32 t, const Val& count, u32 z, u32 al, bool given, u32 where, int how, const Val* a, int na, u32 at) {
        const u32 ck = trivial(t, F_DTOR) ? 0 : al > 8 ? al : 8, pt = mk(K_PTR, t), vp = mk(K_PTR, K_VOID), np = mk(K_PTR, K_ULLONG); if (is_arr(t)) return err(at, "new of an array of arrays is not supported yet"); if (given && ck) return err(at, "this form of new[] is not supported yet"); if (how == 1 && na) return err(at, "new[] takes no values in ( )");
        const bool plain = trivial(t, F_CTOR), zero = how && plain; u32 code = 0, n = emit ? hidden(K_ULLONG) : 0, m = 0;
        if (emit) { code = assign(use(n), value(count)); u32 size = node(X_BIN, K_ULLONG, use(n), num(K_ULLONG, z), '*'); if (ck) size = node(X_BIN, K_ULLONG, size, num(K_ULLONG, ck), '+'); code = comma(code, assign(use(w), given ? node(X_CAST, pt, where) : ck ? shifted(rt(RT_MALLOC, vp, size), vp, ck, pt) : node(X_CAST, pt, rt(RT_MALLOC, vp, size)))); if (ck) code = comma(code, assign(node(X_DEREF, K_ULLONG, shifted(use(w), pt, -(i64)ck, np)), use(n))); }
        if (zero) code = comma(code, rt(RT_MEMSET, K_VOID, arg(use(w)), arg(num(K_INT, 0)), arg(node(X_BIN, K_ULLONG, use(n), num(K_ULLONG, z), '*'))));
        if (how == 2 && na) { Steps st{}; each_value(a[0], [&](const Val& v) { step_in(st, build(item_at(use(w), t, m++), t, &v, 1, 3, at)); }); code = comma(code, steps(st)); }
        if (!plain) code = comma(code, row(t, SP_ARR_NEW, m ? node(X_BIN, pt, use(w), num(K_INT, m), '+') : use(w), m ? node(X_BIN, K_ULLONG, use(n), num(K_ULLONG, m), '-') : use(n))); return bad ? 0 : code;
    }
    NI u32 delete_row(u32 w, u32 t) { const u32 pt = mk(K_PTR, t); u32 al = 1; sizeof_type(t, 1, al); const i64 ck = al > 8 ? al : 8; return comma(row(t, SP_ARR_DEL, use(w), node(X_DEREF, K_ULLONG, shifted(use(w), pt, -ck, mk(K_PTR, K_ULLONG)))), rt(RT_FREE, K_VOID, arg(shifted(use(w), pt, -ck, mk(K_PTR, K_VOID))))); }
    NI u32 member_fn(const Pick& k) { const Ent& x = en(k.e); if (x.flags & F_DEFAULTED) { const int w = kind_of(k.e, k.cls); if (w >= 0) return node(X_FN, 0, mkinst(def_of(k.cls), k.cls, SPECIAL + (u32)w)); } return node(X_FN, 0, mkinst(k.e, k.cls, k.args)); }

    // ------------------------------------------------------------ full expressions and scopes
    NI u32 full_expr(u32 n, u32 t) { // n with everything that must happen after it. t: type of the value that is needed, 0 if none
        if (!emit || bad) { ntemp = 0; return n; } if (t == 0 && n && nd(n).op == X_INIT) { const u32 w = temp(nd(n).t); n = built(w, place(n, use(w))); } if (!ntemp) return n;
        u32 before = 0, after = 0, r = 0; for (int i = ntemp; i-- > 0;) { const u32 w = temps[i]; u32 d = destroy(use(w), nd(w).t, false); if (nd(w).c & LF_MAYBE) { const u32 fl = node(X_LOCAL, K_BOOL, w, 1); before = comma(before, node(X_ASSIGN, K_BOOL, fl, num(K_BOOL, 0), '=')); d = node(X_COND, K_VOID, node(X_LOCAL, K_BOOL, w, 1), node(X_CAST, K_VOID, d), node(X_CAST, K_VOID, num(K_INT, 0))); } after = comma(after, d); }
        ntemp = 0; if (t) { r = hidden(t); n = assign(use(r), n); } n = comma(comma(before, n), after); return t ? comma(n, use(r)) : n;
    }
    NI u32 cond_expr(u32& p, u32 e, const Scope& s, Chain& pre) { // a condition; it may declare a variable
        Val v; if (is_decl(p, s)) { const u32 mark = locals; (void)mark; declaration(p, s, pre, true); if (bad) return 0; v = local_value(locals, p); } else v = expr(p, s, 0); if (!bad && p != e) err(p, "')' expected"); v = truth(v, p); if (bad) return 0; return full_expr(value(v), K_BOOL);
    }
    NI void leave(Chain& c, u32 mark) { for (u32 l = locals; l && l != mark && !bad; l = nd(l).b) if (nd(l).op == L_VAR && (nd(l).c & LF_DTOR) && !(nd(l).c & LF_STATIC)) { const u32 t = noref(nd(l).t); const u32 o = nd(l).c & LF_BYPTR ? node(X_DEREF, t, use(l)) : use(l); const u32 d = destroy(o, t, false); if (d) add(c, node(S_EXPR, 0, d)); } }
    NI bool is_decl(u32 p, const Scope& s) {
        if (!isid(p) && !isp(p, COLONS)) return false; const u64 h = tk(p).h; if (is_spec(p) || h == h_const || h == h_volatile || h == h_auto) return true; if (h == h_struct || h == h_class || h == h_union || h == h_enum) return true; if (is_builtin_type(p)) { u32 q = p; while (is_builtin_type(q)) q++; if (isp(q, '(') && memptr_at(q + 1)) return true; if (isp(q, '(') && (isp(q + 1, '*') || isp(q + 1, '&')) && isid(q + 2) && isp(q + 3, ')') && (isp(q + 4, '(') || isp(q + 4, '['))) return true; return !isp(q, '(') && !isp(q, '{'); }
        if (h == h_this || h == h_operator || h == h_new || h == h_delete || h == h_sizeof || h == h_throw || h == h_true || h == h_false || h == h_nullptr || h == h___nullptr || h == h_fn_name || h == h_static_cast || h == h_reinterpret_cast || h == h_const_cast || h == h_noexcept) return false; if (!isp(p + 1, COLONS) && h != h_decltype && h != h_typename) { const u32 l = find_local(h); if (l && nd(l).op != L_TYPE && nd(l).op != L_USE) return false; }
        const u32 sb = bad; const char* sm = msg; bad = 0; const bool em = emit; emit = false; u32 q = p; const u32 t = specs(q, s); emit = em; const bool ok = t && !bad; bad = sb; msg = sm; if (!ok) return false; while (isp(q, '*') || isp(q, '&') || isp(q, ANDAND) || isk(q, h_const)) q++; if (isp(q, '(') && isp(q + 1, '*') && isid(q + 2) && isp(q + 3, ')')) return true; if (isp(q, '(') && memptr_at(q + 1)) return true; if (memptr_at(q)) return true; if (isp(q, '[') && isid(q + 1)) return true;
        return isid(q) && (isp(q + 1, '=') || isp(q + 1, ';') || isp(q + 1, ',') || isp(q + 1, '(') || isp(q + 1, '{') || isp(q + 1, '[') || isp(q + 1, ':') || isp(q + 1, ')'));
    }
    NI u32 auto_type(u32 t, const Val& v, u32 at) { // the type that `auto` in t stands for when it is given v
        if (!has_auto(t)) return t; if (bad) return 0; if (v.cat == 5) { const u32 l = list_type(v, at); return l ? put_auto(t, l) : 0; } if (v.t && ty(v.t).dep) return mk(K_DEP); if (!v.t) return err(at, "the type of this value is not known"); const Type x = ty(t);
        if (t == K_AUTO) return decay(v.t); if (t == K_DAUTO) return v.cat == 1 && !v.decl ? mkref(v.t, false, at) : v.decl ? v.decl : v.cat == 1 ? mkref(v.t, false, at) : v.cat == 2 ? mkref(v.t, true, at) : v.t;
        if (x.k == K_CV) return mkcv(auto_type(x.a, v, at), x.n); if (x.k == K_LREF || x.k == K_RREF) { if (x.k == K_RREF && x.a == K_AUTO) return mkref(v.t, v.cat != 1, at); if (x.a == K_AUTO) return mkref(v.t, x.k == K_RREF, at); if (ty(x.a).k == K_CV && ty(x.a).a == K_AUTO) return mkref(mkcv(v.t, ty(x.a).n), x.k == K_RREF, at); return mkref(auto_type(x.a, v, at), x.k == K_RREF, at); }
        if (x.k == K_PTR) { const u32 d = decay(v.t); if (ty(d).k != K_PTR) return err(at, "auto* needs a pointer"); Val in = v; in.t = ty(d).a; const u32 a = ty(x.a).k == K_CV && ty(x.a).a == K_AUTO ? mkcv(ty(d).a, ty(x.a).n) : x.a == K_AUTO ? ty(d).a : auto_type(x.a, in, at); return mkptr(a, at); } return err(at, "this use of auto is not supported yet");
    }
    NI void declaration(u32& p, const Scope& s, Chain& c, bool one = false) { // local variables. one: inside a condition or a range-for
        bool cx = false, st = false, tl = false; for (u32 q = p; isid(q) && (is_spec(q) || isk(q, h_const)); q++) { cx |= isk(q, h_constexpr); st |= isk(q, h_static) || isk(q, h_thread_local); tl |= isk(q, h_thread_local); if (isk(q, h_extern)) { err(q, "local extern is not supported yet"); return; } }
        const u32 base = specs(p, s); if (!base) return;
        for (;;) {
            const u32 at = p; u32 t = base; { u32 qp = p; while (isp(qp, '*') || isp(qp, '&') || isp(qp, ANDAND) || isk(qp, h_const) || isk(qp, h_volatile) || isk(qp, h___cdecl) || isk(qp, h___stdcall) || isk(qp, h___fastcall) || isk(qp, h___vectorcall)) qp++; if (isp(p, '(') || memptr_at(p) || isp(qp, '(') || memptr_at(qp)) { u32 nm = 0; t = declarator(p, t, s, nm); if (!t) return; var_init(p, s, c, t, nm, cx, st, tl, at, one); if (bad || one) return; if (isp(p, ',')) { p++; continue; } return; } }
            t = declarator_result(p, t, s); if (!t) return; if (isp(p, '[') && has_auto(t)) { bindings(p, s, c, t); return; } if (!isid(p)) { err(p, "name expected"); return; } const u32 nm = p; p++;
            if (isp(p, '[')) { if (isp(p + 1, ']')) { u32 q = p + 2; if (isp(q, '[')) { t = suffix(q, t, s); } p = q; t = t ? mk(K_UARR, t) : 0; } else t = suffix(p, t, s); if (!t) return; }
            var_init(p, s, c, t, nm, cx, st, tl, at, one); if (bad || one) return; if (isp(p, ',')) { p++; continue; } return;
        }
    }
    NI u32 count_list(u32 p, const Scope& s) { u32 n = 0; const u32 e = tk(p).match; for (p++; p < e;) { const u32 q = arg_end(p, e); if (isp(q - 1, DOTS)) { const int c = pack_len(p, q - 1, s); n += c > 0 ? c : 0; } else n++; p = q + (isp(q, ',') ? 1 : 0); } return n; }
    NI void var_init(u32& p, const Scope& s, Chain& c, u32 t, u32 nm, bool cx, bool st, bool tl, u32 at, bool one) {
        if (cx) t = mkcv(t, 1); Args a(*this); int n = 0, how = 0; const u32 init = p; if (isp(p, '=')) { how = 3; p++; a[0] = isp(p, '{') ? listval(p, &s) : expr(p, s, 1); n = 1; } else if (isp(p, '{')) { how = 2; a[0] = listval(p, &s); n = 1; if (has_auto(t)) { u32 q = init + 1; a[0] = expr(q, s, 1); how = 1; } } else if (isp(p, '(') && !one) { how = 1; list(p + 1, tk(p).match, &s, a, n); p = tk(p).match + 1; }
        if (bad) return; if (ty(nocv(t)).k == K_TMPL) { t = class_from(t, a, n, at); if (!t) return; } if (has_auto(t)) { if (n != 1) { err(at, "auto needs a value"); return; } t = auto_type(t, a[0], at); if (!t) return; }
        if (ty(t).k == K_UARR) { if (n != 1) { err(at, "array of unknown length"); return; } const u32 q = how == 2 ? init : init + 1; if (isp(q, '{')) { const bool em = emit; emit = false; t = counted(t, q, s); emit = em; if (bad) return; } else if (is_arr(a[0].t)) t = mk(K_ARR, ty(t).a, ty(nocv(a[0].t)).n); else { err(at, "array of unknown length"); return; } } if (ty(t).dep) { err(at, "this type depends on a template parameter"); return; } if (!isref(t) && nocv(t) == K_VOID) { err(at, "a variable of type void"); return; }
        const u32 v = local(nm, t, (st ? LF_STATIC : 0) | (tl ? LF_TLS : 0) | (cx ? LF_CONSTEXPR : 0)); nd(v).b = nd(v).b; const u32 o = use(v); u32 code = 0;
        if (isref(t)) { if (n != 1) { err(at, "a reference needs a value"); return; } u32 keep = 0; const u32 r = bind(a[0], t, at, &keep); if (bad) return; code = assign(o, addr(r, ty(t).a)); if (keep) { nd(keep).b = nd(v).b; nd(v).b = keep; } }
        else {
            if ((cx || (cvof(t) & 1)) && !is_arr(t) && (is_int(t) || is_enum(t) || is_ptr(t)) && how) { Val k = a[0]; if (cx) { const u32 sb = bad; const char* sm = msg; bad = 0; u32 q = how == 3 ? init + 1 : init + 1; const u32 lo = locals; locals = nd(v).b; if (!isp(q, '{')) k = constant(q, s, 1); locals = lo; if (bad && !stopped()) { bad = sb; msg = sm; k.known = false; } } if (k.known && k.cat != 5) { nd(v).c |= LF_KNOWN; nd(v).next = lnode(X_INT, nocv(t)); const i64 w = fit(k.v, is_enum(t) ? underlying(t) : t); nd(nd(v).next).a = (u32)(u64)w; nd(nd(v).next).b = (u32)((u64)w >> 32); } }
            code = build(o, t, a, n, how, at); if (bad) return; if (!trivial(t, F_DTOR)) { nd(v).c |= LF_DTOR; if (st && emit) nd(v).next = node(S_EXPR, 0, destroy(o, t, false)); }
        }
        if (st) { code = full_expr(code, 0); add(c, node(S_ONCE, 0, v, code ? node(S_EXPR, 0, code) : 0)); } else addx(c, code);
    }
    NI void take_apart(u32 at, Chain& c, u32 t, const Val& v) { // [a, b] at token `at` become the parts of a t that is made from v
        const u32 e = tk(at).match, o = local(0, t, 0); u32 keep = 0; if (isref(t)) { const u32 r = bind(v, t, at, &keep); if (bad) return; if (keep) { nd(keep).b = nd(o).b; nd(o).b = keep; } addx(c, assign(use(o), addr(r, ty(t).a))); } else { const u32 code = build(use(o), t, &v, 1, 3, at); if (bad) return; if (!trivial(t, F_DTOR)) nd(o).c |= LF_DTOR; addx(c, code); }
        const u32 ot = noref(t); if (!is_class(ot) && !is_arr(ot)) { err(at, "this cannot be taken apart"); return; } const Val me = made(ot, 1, emit ? (isref(t) ? node(X_DEREF, ot, use(o)) : use(o)) : 0); u32 i = 0;
        if (is_class(ot)) { // std::tuple and the like: std::tuple_size<T> is defined, and get<i>(x) gives the parts
            const i32 st = find(GLOBAL, H("std")); const Name n = st >= 0 ? in_ns(en(st).sub, H("tuple_size"), true) : Name{ N_NONE, 0, -1, 0, 0 }; const u32 one[1] = { nocv(ot) };
            if (n.kind == N_TMPL && define(mk(K_CLASS, (u32)n.e, 0, mklist(one, 1)))) {
                Val x = me; if (ty(t).k != K_LREF) x.cat = 2; for (u32 q = at + 1; q < e && !bad; q += 2, i++) { const u32 nr[1] = { mkval(K_ULLONG, i) }; Room<Set, 1> S_(*this, true); Set& S = S_[0]; near_(S, ot, H("get")); const Val g = call_set(S, mklist(nr, 1), nullptr, 0, &x, 1, q, false); if (bad) return; const u32 rt_ = mkref(g.t, g.cat != 1, q), l = local(q, rt_, 0); u32 k = 0; const u32 r = bind(g, rt_, q, &k); if (bad) return; if (k) { nd(k).b = nd(l).b; nd(l).b = k; } addx(c, assign(use(l), addr(r, g.t))); } return;
            }
            if (stopped()) return;
        }
        i32 m = is_class(ot) ? next_field(en(def_of(ot)).child) : -1;
        for (u32 q = at + 1; q < e; q += 2, i++) { Val f; if (is_arr(ot)) { const Type A = ty(nocv(ot)); if (i >= A.n) { err(q, "too many names"); return; } f = made(A.a, 1, item_at(me.n, A.a, i)); } else { if (m < 0) { err(q, "too many names"); return; } f = field(me, field_name(m, nocv(ot)), q); m = next_field(en(m).sib); } if (bad) return; const u32 x = local(q, mkref(f.t, false, q), 0); addx(c, assign(use(x), addr(f.n, f.t))); }
    }
    NI void bindings(u32& p, const Scope& s, Chain& c, u32 t) { // auto [a, b] = x;
        const u32 at = p, e = tk(p).match; p = e + 1; Val v; if (isp(p, '=')) { p++; v = expr(p, s, 1); } else if (isp(p, '{') || isp(p, '(')) { u32 q = p + 1; v = expr(q, s, 1); p = tk(p).match + 1; } else { err(p, "'=' expected"); return; } if (bad) return; t = auto_type(t, v, at); if (!t) return;
        take_apart(at, c, t, v);
    }

    // ------------------------------------------------------------ statements
    struct Loop { u32 brk, cont; };
    Loop loop; u32 rtype, retv; // marks for break and continue; the type and place of the result
    NI u32 block(u32 p, const Scope& s) { Chain c{ 0, 0 }; const u32 mark = locals; u32 e = tk(p).match; for (p++; p < e && !bad;) stmt(p, s, c); if (!bad) leave(c, mark); locals = mark; return node(S_BLOCK, 0, c.first); }
    NI u32 sub_stmt(u32& p, const Scope& s) { Chain c{ 0, 0 }; const u32 mark = locals; stmt(p, s, c); if (!bad) leave(c, mark); locals = mark; return node(S_BLOCK, 0, c.first); }
    HD u32 skip_stmt(u32 p) const { // the end of a statement that is not used
        for (;;) { if (isp(p, '{')) return tk(p).match + 1; if (isk(p, h_if)) { p++; if (isk(p, h_constexpr)) p++; p = skip_stmt(tk(p).match + 1); if (isk(p, h_else)) { p++; continue; } return p; } if (isk(p, h_for) || isk(p, h_while) || isk(p, h_switch)) { p = tk(p + 1).match + 1; continue; } if (isk(p, h_do)) { p = skip_stmt(p + 1); return past(p, ';') + 1; } return past(p, ';') + 1; }
    }
    NI void stmt(u32& p, const Scope& s, Chain& c) {
        if (low()) { err(p, "nested too deeply"); return; } const u32 at = p; const u64 h = isid(p) ? tk(p).h : 0;
        if (isp(p, ';')) { p++; return; } if (isp(p, '{')) { const u32 e = tk(p).match; add(c, block(p, s)); p = e + 1; return; }
        if (h == h_if) {
            p++; const bool cx = isk(p, h_constexpr); if (cx) p++; const u32 e = tk(p).match, mark = locals; u32 q = p + 1; Chain o{ 0, 0 }; const u32 semi = past(q, ';'); if (semi < e) { stmt(q, s, o); if (bad) return; }
            if (cx) { Val v = constant(q, s, 0); if (!bad && ty(v.t).dep) { err(at, "this condition depends on a template parameter"); return; } if (!bad) { const bool cs = cst; cst = true; const bool em = emit; emit = false; v = truth(v, at); cst = cs; emit = em; } if (bad) return; if (!v.known) { err(at, "this is not a constant"); return; } p = e + 1; if (v.v) { add(o, sub_stmt(p, s)); if (bad) return; if (isk(p, h_else)) p = skip_stmt(p + 1); } else { p = skip_stmt(p); if (isk(p, h_else)) { p++; add(o, sub_stmt(p, s)); } } if (bad) return; leave(o, mark); locals = mark; add(c, node(S_BLOCK, 0, o.first)); return; }
            const u32 k = cond_expr(q, e, s, o); if (bad) return; p = e + 1; const u32 a = sub_stmt(p, s); if (bad) return; u32 b = 0; if (isk(p, h_else)) { p++; b = sub_stmt(p, s); if (bad) return; } add(o, node(S_IF, 0, k, a, b)); leave(o, mark); locals = mark; add(c, node(S_BLOCK, 0, o.first)); return;
        }
        if (h == h_while) { const u32 e = tk(p + 1).match, mark = locals; u32 q = p + 2; Chain o{ 0, 0 }; const u32 k = cond_expr(q, e, s, o); if (bad) return; if (locals != mark) { err(at, "a variable in the condition of while is not supported yet"); return; } p = e + 1; const Loop sv = loop; loop = { locals, locals }; const u32 b = sub_stmt(p, s); loop = sv; add(c, node(S_WHILE, 0, k, b)); return; }
        if (h == h_do) { p++; const Loop sv = loop; loop = { locals, locals }; const u32 b = sub_stmt(p, s); loop = sv; if (bad) return; if (!isk(p, h_while)) { err(p, "'while' expected"); return; } const u32 e = tk(p + 1).match; u32 q = p + 2; Chain o{ 0, 0 }; const u32 k = cond_expr(q, e, s, o); if (bad) return; p = e + 1; if (isp(p, ';')) p++; add(c, node(S_DO, 0, k, b)); return; }
        if (h == h_for) { for_(p, s, c); return; }
        if (h == h_return) { p++; return_(p, s, c, at); return; }
        if (h == h_break || h == h_continue) { leave(c, h == h_break ? loop.brk : loop.cont); add(c, node(h == h_break ? S_BREAK : S_CONT)); p += 2; return; }
        if (h == h_switch) { const u32 e = tk(p + 1).match, mark = locals; u32 q = p + 2; Chain o{ 0, 0 }; const u32 semi = past(q, ';'); if (semi < e) { stmt(q, s, o); if (bad) return; } Val v = expr(q, s, 0); if (!bad) v = scalar(v, at); if (bad) return; if (!is_int(v.t) && !is_enum(v.t)) { err(at, "switch on this type"); return; } const u32 k = full_expr(value(v), nocv(v.t)); p = e + 1; const Loop sv = loop; loop.brk = locals; const u32 st = swtype; swtype = nocv(v.t); const u32 b = sub_stmt(p, s); swtype = st; loop = sv; if (bad) return; add(o, node(S_SWITCH, 0, k, b)); leave(o, mark); locals = mark; add(c, node(S_BLOCK, 0, o.first)); return; }
        if (h == h_case) { p++; const Val v = constant(p, s, 2); if (bad) return; if (!v.known || !isp(p, ':')) { err(at, "this is not a constant"); return; } p++; add(c, node(S_CASE, swtype, emit ? num(nocv(v.t), v.v) : 0)); return; } if (h == h_default) { p += 2; add(c, node(S_DEFAULT)); return; }
        if (h == h_goto) {
            p++; if (!isid(p)) { err(p, "label expected"); return; } const u32 nm = p;
            if (!isp(p + 1, ';')) { err(p + 1, "';' expected"); return; } p += 2;
            const u32 g = node(S_GOTO, 0, nm, locals); if (!g) return;
            const u32 wrap = node(S_BLOCK, 0, g); if (!wrap) return;
            add(c, wrap); return;
        }
        if (isid(p) && isp(p + 1, ':')) {
            for (u32 q = label_head; q; q = nd(q).e) if (tk(nd(q).a).h == h) { err(at, "duplicate label"); return; }
            const u32 ln = node(S_LABEL, 0, at, locals); if (!ln) return;
            nd(ln).e = label_head; label_head = ln; add(c, ln);
            p += 2; if (isp(p, '}') || tk(p).kind == T_EOF) { err(p, "a statement must follow a label"); return; }
            stmt(p, s, c); return;
        }
        if (h == H("try")) { err(at, "exceptions are not supported yet"); return; } if (h == h_static_assert) { u32 q = p + 2; const Val v = constant(q, s, 1); if (bad) return; if (v.t && ty(v.t).dep) return; if (!v.known || !v.v) { err(at, v.known ? "static_assert failed" : "this is not a constant"); return; } p = past(p, ';') + 1; return; }
        if (h == h_using || h == h_typedef) { if (h == h_using && isk(p + 1, h_namespace)) { u32 q = p + 2; const Name n = name(q, s, true); if (!bad && n.kind != N_NS) err(at, "namespace expected"); if (bad) return; locals = lnode(L_NS, 0, 0, locals, (u32)n.e); p = past(p, ';') + 1; return; }
            if (h == h_using && !isp(p + 2, '=')) { u32 q = p + 1; const Name n = name(q, s, false); if (!bad && (n.e < 0 || !isp(q, ';'))) err(at, "this using declaration is not supported yet"); if (bad) return; locals = lnode(L_USE, 0, q - 1, locals, (u32)n.e, n.cls); p = q + 1; return; } u32 nm = 0, t; if (h == h_using) { nm = p + 1; u32 q = p + 3; t = ptype(q, s); } else { u32 q = p + 1; t = specs(q, s); if (t) t = declarator(q, t, s, nm); } if (bad) return; locals = lnode(L_TYPE, t, nm, locals); p = past(p, ';') + 1; return; }
        if ((h == h_struct || h == h_class || h == h_union || h == h_enum) ) { const i32 d = local_def(p); u32 q = p; if (d >= 0) { if (!local_type(q, s, d)) return; if (isp(q + 1, ';')) { p = q + 2; return; } } }
        if (is_decl(p, s)) { declaration(p, s, c); if (!bad && !isp(p, ';')) err(p, "';' expected"); p++; return; } if (stopped()) { err(at, "stopped"); return; }
        const Val v = expr(p, s, 0); if (bad) return; if (!isp(p, ';')) { err(p, "';' expected"); return; } p++; if (emit) { const u32 n = flat(v); add(c, node(S_EXPR, 0, full_expr(n, 0))); }
    }
    NI void for_range(u32& p, u32 r, u32 q, const Scope& s, Chain& c, Chain& o, u32 at, u32 mark) { // for (declaration : range)
        u32 z = r + 1; Val v = isp(z, '{') ? listval(z, &s) : expr(z, s, 0); if (bad) return; if (v.cat == 5) { const u32 lt = list_type(v, at); if (!lt) return; const u32 l = local(0, lt, 0); keep_list = true; const u32 code = build(use(l), lt, &v, 1, 3, at); keep_list = false; if (bad) return; addx(o, code); v = made(lt, 1, use(l)); } const u32 rt_ = mkref(v.t, v.cat != 1, at); const u32 range = local(0, rt_, 0); u32 keep = 0; const u32 b = bind(v, rt_, at, &keep); if (bad) return; if (keep) { nd(keep).b = nd(range).b; nd(range).b = keep; } addx(o, assign(use(range), addr(b, v.t))); const Val R = made(v.t, 1, node(X_DEREF, v.t, use(range))); Val B, E;
        if (is_arr(v.t)) { const u32 pt = decay(v.t); B = cvt(R, pt, at); E = arith(B, val(K_ULLONG, ty(nocv(v.t)).n), '+', 12, at); }
        else { const u64 hb = H("begin"), he = H("end"); const Name m = member(v.t, hb, false); if (m.kind != N_NONE) { u32 x = 0; Room<Set, 1> S_(*this, true); Set& S = S_[0]; all_of(S, m, hb); B = call_set(S, 0, &R, m.cls, nullptr, 0, at, false); if (bad) return; (void)x; const Name m2 = member(v.t, he, false); if (m2.kind == N_NONE) { err(at, "no end() for this class"); return; } Room<Set, 1> S2_(*this, true); Set& S2 = S2_[0]; all_of(S2, m2, he); E = call_set(S2, 0, &R, m2.cls, nullptr, 0, at, false); } else { Room<Set, 1> S_(*this, true); Set& S = S_[0]; near_(S, v.t, hb); B = call_set(S, 0, nullptr, 0, &R, 1, at, false); if (bad) return; Room<Set, 1> S2_(*this, true); Set& S2 = S2_[0]; near_(S2, v.t, he); E = call_set(S2, 0, nullptr, 0, &R, 1, at, false); } }
        if (bad) return; const u32 bt = decay(B.t), et = decay(E.t); const u32 bv = local(0, bt, 0), ev = local(0, et, 0); if (!trivial(bt, F_DTOR)) nd(bv).c |= LF_DTOR; if (!trivial(et, F_DTOR)) nd(ev).c |= LF_DTOR; addx(o, build(use(bv), bt, &B, 1, 3, at)); if (bad) return; addx(o, build(use(ev), et, &E, 1, 3, at)); if (bad) return; const Val vb = made(bt, 1, use(bv)), ve = made(et, 1, use(ev));
        const Val ab[2] = { vb, ve }; Val k; if (!overloaded(P2('!', '='), ab, 2, s, at, k) && !bad) k = arith(vb, ve, P2('!', '='), 8, at); k = truth(k, at); if (bad) return; const u32 ck = full_expr(value(k), K_BOOL); Val i; if (!overloaded(P2('+', '+'), &vb, 1, s, at, i) && !bad) i = step(vb, P2('+', '+'), false, at); if (bad) return; const u32 inc = full_expr(flat(i), 0);
        const Loop sv = loop; loop = { locals, locals }; const u32 m2 = locals; Val x; if (!overloaded('*', &vb, 1, s, at, x) && !bad) x = deref(vb, at); if (bad) return; Chain body{ 0, 0 }; for_item(q, s, body, x, at); if (bad) return; stmt(p, s, body); if (!bad) leave(body, m2); locals = m2; loop = sv; add(o, node(S_FOR, 0, 0, ck, inc, node(S_BLOCK, 0, body.first))); if (!bad) leave(o, mark); locals = mark; add(c, node(S_BLOCK, 0, o.first)); return;
    }
    NI void for_(u32& p, const Scope& s, Chain& c) {
        const u32 at = p, e = tk(p + 1).match, mark = locals; u32 q = p + 2; Chain o{ 0, 0 }; u32 r = q; while (r < e && !isp(r, ';') && !isp(r, ':')) { const u32 a = isp(r, '<') && isid(r - 1) ? angles(r) : 0; r = a ? a : skip(r); if (isp(r, '?')) break; } p = e + 1;
        if (isp(r, ':')) { for_range(p, r, q, s, c, o, at, mark); return; }
        if (!isp(q, ';')) { stmt(q, s, o); if (bad) return; } else q++; u32 k = 0; const u32 m1 = locals; if (!isp(q, ';')) { const u32 z = past(q, ';'); k = cond_expr(q, z, s, o); if (bad) return; if (locals != m1) { err(at, "a variable in the condition of for is not supported yet"); return; } } q++; u32 inc = 0; if (q < e) { const Val v = expr(q, s, 0); if (bad) return; if (q != e) { err(q, "')' expected"); return; } inc = full_expr(flat(v), 0); }
        const Loop sv = loop; loop = { locals, locals }; const u32 b = sub_stmt(p, s); loop = sv; if (bad) return; add(o, node(S_FOR, 0, 0, k, inc, b)); leave(o, mark); locals = mark; add(c, node(S_BLOCK, 0, o.first));
    }
    NI void for_item(u32 q, const Scope& s, Chain& c, const Val& v, u32 at) {
        const u32 base = specs(q, s); if (!base) return; u32 t = declarator_result(q, base, s); if (!t) return; if (isp(q, '[')) { t = auto_type(t, v, at); if (!t) return; take_apart(q, c, t, v); return; }
        if (!isid(q)) { err(q, "name expected"); return; } t = auto_type(t, v, at); if (!t) return; const u32 l = local(q, t, 0); if (isref(t)) { u32 keep = 0; const u32 r = bind(v, t, at, &keep); if (bad) return; if (keep) { nd(keep).b = nd(l).b; nd(l).b = keep; } addx(c, assign(use(l), addr(r, ty(t).a))); } else { const u32 code = build(use(l), t, &v, 1, 3, at); if (bad) return; if (!trivial(t, F_DTOR)) nd(l).c |= LF_DTOR; addx(c, code); }
    }
    NI bool must_leave() { for (u32 l = locals; l; l = nd(l).b) if (nd(l).op == L_VAR && (nd(l).c & LF_DTOR) && !(nd(l).c & LF_STATIC)) return true; return false; }
    NI void return_(u32& p, const Scope& s, Chain& c, u32 at) {
        if (isp(p, ';')) { p++; if (has_auto(rtype)) rtype = K_VOID; if (rtype != K_VOID) { err(at, "a value must be returned"); return; } leave(c, 0); add(c, node(S_RET)); return; }
        const u32 st = p; Val v = isp(p, '{') ? listval(p, &s) : expr(p, s, 0); if (bad) return; if (!isp(p, ';')) { err(p, "';' expected"); return; } p++; if (has_auto(rtype)) { const u32 l = v.loc; if (v.cat == 1 && l && rtype == K_DAUTO && st + 2 == p) rtype = nd(l).t; else { rtype = auto_type(rtype, v, at); } if (!rtype) return; if (!isref(rtype) && sret_type(rtype) && !retv) { retv = hidden(mkref(rtype, false, at), LF_PARAM); nd(retv).c |= LF_BYPTR; } }
        if (rtype == K_VOID) { if (nocv(v.t) != K_VOID) { err(at, "a value returned from a void function"); return; } addx(c, flat(v)); leave(c, 0); add(c, node(S_RET)); return; }
        if (isref(rtype)) { const u32 o = bind(v, rtype, at); if (bad || !emit) return; const u32 pt = mk(K_PTR, ty(rtype).a); u32 n = addr(o, ty(rtype).a); n = full_expr(n, pt); if (must_leave()) { const u32 r = hidden(pt); add(c, node(S_EXPR, 0, assign(use(r), n))); leave(c, 0); n = use(r); } add(c, node(S_RET, 0, n)); return; }
        if (v.loc && v.cat == 1 && st + 2 == p && is_class(v.t) && !(nd(v.loc).c & LF_STATIC) && !isref(nd(v.loc).t)) { v.cat = 2; } // a local variable is moved out
        if (is_class(rtype)) { if (sret_type(rtype)) { const u32 to = !emit ? 0 : node(X_DEREF, nocv(rtype), use(retv)); const u32 code = build(to, rtype, &v, 1, 3, at); if (bad) return; addx(c, code); leave(c, 0); add(c, node(S_RET, 0, use(retv))); return; } u32 r = hidden(nocv(rtype)); const u32 to = !emit ? 0 : use(r); const u32 code = build(to, rtype, &v, 1, 3, at); if (bad) return; addx(c, code); leave(c, 0); add(c, node(S_RET, 0, use(r))); return; }
        const Val w = cvt(v, rtype, at); if (bad || !emit) return; u32 n = full_expr(value(w), nocv(rtype)); if (must_leave()) { const u32 r = hidden(nocv(rtype)); add(c, node(S_EXPR, 0, assign(use(r), n))); leave(c, 0); n = use(r); } add(c, node(S_RET, 0, n));
    }

    // ------------------------------------------------------------ whole functions
    NI i32 definition(i32 e, u32 cls, u32& args_) { // where the body is: here, in another declaration, or outside the class
        const Ent& x = en(e);
        if (x.flags & F_TEMPLATE) for (i32 i = find(x.scope, x.h); i >= 0; i = en(i).next) if (en(i).kind == E_FUNC && (en(i).flags & F_FULLSPEC) && en(i).body && en(i).npar == x.npar) { // template<> written for exactly these arguments?
            const u32 sb = bad; const char* sm = msg; bad = 0; bool ok = sig(i, cls, 0) == sig(e, cls, args_) && !bad; u32 q = en(i).aux; if (ok && q) { const u32 g = args(q, Scope{ -1, 0, cls, en(i).ns }); ok = g && !bad; for (u32 j = 0; ok && j < ln(g) && j < ln(args_) && !tp(e, j).pack; j++) ok = li(g, j) == li(args_, j); } if (ok) ok = result(i, cls, 0, false) == result(e, cls, args_, false) && !bad; bad = sb; msg = sm; if (stopped()) return e; if (ok) { args_ = 0; return i; }
        }
        if (x.body || (x.flags & (F_DEFAULTED | F_DELETED))) return e; const u32 P = sig(e, cls, args_); if (bad) return e;
        for (i32 i = find(x.scope, x.h); i >= 0; i = en(i).next) if (i != e && en(i).kind == E_FUNC && en(i).body && en(i).npar == x.npar && en(i).ntp == x.ntp && sig(i, cls, args_) == P) return i; if (!x.name || (!cls && x.ns < 0)) return e;
        const u64 owner = cls ? en(def_of(cls)).h : en(x.ns).h; for (i32 ns = x.ns, up = 1; up; up = ns >= 0, ns = ns >= 0 ? en(ns).ns : ns) for (i32 i = find(ns_scope(ns), tk(x.name).h); i >= 0; i = en(i).next) { const Ent& o = en(i); if (o.kind != E_OUTDEF || !o.body || o.npar != x.npar || ((o.flags ^ x.flags) & (F_CONST | F_DTOR | F_LREF | F_RREF)) || !outer_is(o.name, owner) || ns_scope(out_ns(i)) != ns_scope(x.ns)) continue; u32 a = !o.ntp ? 0 : cls ? D->selargs[nocv(cls)] : 0; if (o.ntp && (x.flags & F_TEMPLATE)) { if (a) { List32 c(*this); u32 k = 0; for (u32 j = 0; j < ln(a) && k < MAXT; j++) c[k++] = li(a, j); for (u32 j = 0; j < ln(args_) && k < MAXT; j++) c[k++] = li(args_, j); a = bad ? 0 : mklist(c, k); } else a = args_; } if ((o.ntp || args_) && !a) continue; const u32 sb = bad; bad = 0; const u32 Q = sig(i, cls, a); const bool ok = Q == P && !bad; bad = sb; if (ok) { args_ = a; return i; } } return e;
    }
    NI bool outer_is(u32 name, u64 h) const { u32 q = name; if (isp(q - 1, '~')) q--; if (!isp(q - 1, COLONS)) return false; q -= 2; if (isp(q, '>')) { int d = 0; for (;; q--) { if (isp(q, '>')) d++; else if (isp(q, '<') && !--d) { q--; break; } } } return isid(q) && tk(q).h == h; }
    NI u32 find_label(u64 h) const { for (u32 q = label_head; q; q = nd(q).e) if (tk(nd(q).a).h == h) return q; return 0; }
    NI bool local_active(u32 head, u32 l) const { for (u32 q = head; q; q = nd(q).b) if (q == l) return true; return false; }
    NI u32 goto_chain(u32 g) { // prepend destructors for the scopes a goto leaves
        const u32 at = nd(g).a, lab = find_label(tk(at).h);
        if (!lab) { err(at, "unknown label"); return g; }
        const u32 lv = nd(lab).b, gv = nd(g).b; nd(g).c = nd(lab).a;
        for (u32 l = lv; l; l = nd(l).b) if (nd(l).op == L_VAR && !(nd(l).c & LF_STATIC) && !local_active(gv, l)) { err(at, "goto enters the scope of a local variable"); return g; }
        u32 first = 0, last = 0;
        for (u32 l = gv; l && !bad; l = nd(l).b) {
            if (nd(l).op != L_VAR || !(nd(l).c & LF_DTOR) || (nd(l).c & LF_STATIC) || local_active(lv, l)) continue;
            const u32 t = noref(nd(l).t), o = nd(l).c & LF_BYPTR ? node(X_DEREF, t, use(l)) : use(l);
            const u32 d = destroy(o, t, false); if (bad) return g; if (!d) continue;
            const u32 s = node(S_EXPR, 0, d); if (!s) return g;
            if (last) nd(last).next = s; else first = s; last = s;
        }
        if (!first) return g; nd(last).next = g; return first;
    }
    NI void resolve_gotos(u32 n) {
        for (; n && !bad && !stopped(); n = nd(n).next) {
            if (low()) { err(1, "nested too deeply"); return; }
            const Node x = nd(n);
            switch (x.op) {
            case S_BLOCK:
                if (x.a && nd(x.a).op == S_GOTO && !nd(x.a).next) { const u32 h = goto_chain(x.a); if (!bad) nd(n).a = h; }
                else resolve_gotos(x.a);
                break;
            case S_IF: resolve_gotos(x.b); if (!bad) resolve_gotos(x.c); break;
            case S_WHILE: case S_DO: resolve_gotos(x.b); break;
            case S_FOR: resolve_gotos(x.d); break;
            case S_SWITCH: resolve_gotos(x.b); break;
            default: break;
            }
        }
    }
    NI void begin(Inst& I, u32 cls, bool is_const) { emit = true; cst = false; locals = vars = 0; nlocal = 0; ntemp = 0; branch = 0; throws_ = 0; retv = selfn = 0; loop = { 0, 0 }; swtype = 0; packi = -1; stop = 0; label_head = 0; self = cls ? mkcv(cls, is_const ? 1 : 0) : 0; (void)I; }
    NI u32 param_nodes(u32 mark) { u32 first = 0; for (u32 l = locals; l != mark; l = nd(l).b) if (nd(l).op == L_VAR) { const u32 u = lnode(X_LOCAL, nd(l).t, l); nd(u).next = first; first = u; } return first; } // in order
    NI void run_fn(Inst& I) {
        if (I.args >= SPECIAL) { const u32 w = I.args - SPECIAL, k = w & 15; if (k == SP_VTABLE) { begin(I, I.cls, false); run_vtable(I, w >> 4 & 15); } else if (k == SP_THUNK) run_thunk(I, w >> 4 & 15, w >> 8); else if (k == SP_VFPTR) run_vfptr(I); else if (k == SP_DELETE) run_delete(I); else if (k == SP_STATIC) run_static(I); else if (k == SP_ARR_NEW || k == SP_ARR_DEL) run_array(I, k == SP_ARR_DEL); else run_special(I, k, (int)(w >> 4 & 15)); return; }
        u32 a = I.args; const Ent& x0 = en(I.ent); I.sig = sig(I.ent, I.cls, a); if (bad) return; const i32 e = definition(I.ent, I.cls, a); const Ent& x = en(e); u32 r = result(I.ent, I.cls, I.args, false); if (bad) return; I.ret = r;
        if (!x.body || ((x0.flags & F_EXTC) && (x0.flags & F_ELLIPSIS))) { I.params = 0; if (has_auto(r)) err(x.name, "this function has no body"); return; }
        begin(I, x0.flags & (F_STATIC | F_FRIEND) ? 0 : I.cls, x0.flags & F_CONST); const Scope s = scope_of(e, I.cls, a); rtype = r; if (!has_auto(r) && !isref(r) && sret_type(r)) { retv = hidden(mkref(nocv(r), false, 1), LF_PARAM); nd(retv).c |= LF_BYPTR; }
        Chain c{ 0, 0 }; vb_skip_local = 0; if (x0.flags & F_LAMBDA) open_captures(I.cls, c); const u32 mark = locals; push_params(e, I.sig); I.params = param_nodes(mark);
        if (x0.flags & F_CTOR) ctor_start(c, x.init, x.body, I.cls, s, x.name); if (bad) return;
        if ((x0.flags & F_DTOR) && has_vbases(I.cls)) vb_skip_local = vb_begin_skip(c, 1);
        const u32 body = block(x.body, s); if (bad) return; resolve_gotos(body); if (bad) return; add(c, body); if (x0.flags & F_DTOR) dtor_end(c, I.cls); leave(c, 0); if (bad) return; if (has_auto(rtype)) rtype = K_VOID; I.ret = rtype;
        if (retv) { const u32 u = lnode(X_LOCAL, nd(retv).t, retv); nd(u).next = I.params; I.params = u; } I.root = node(S_BLOCK, 0, c.first); I.vars = vars;
    }
    HD Val self_part(u32 cat) { Val v = made(self, (u8)cat, node(X_DEREF, self, self_ptr())); return v; }
    HD u32 me() { return node(X_DEREF, self, self_ptr()); }
    NI void set_vptr(Chain& c, u32 cls) {
        if (!poly(cls)) return;
        if (!vb_has_nv_vfptr(cls)) {
            const u32 own = vb_vfptr_owner(cls); if (!own) return;
            const u32 o = to_base(me(), cls, own);
            add(c, node(S_EXPR, 0, node(X_ASSIGN, 0, node(X_VPTR, 0, o), node(X_VTABLE, 0, mkinst(def_of(cls), nocv(cls), SPECIAL + SP_VTABLE)), '=')));
            return;
        }
        Room<Subs, 1> l_(*this); Subs& l = l_[0]; l.n = 0; subs(nocv(cls), Sub{ nocv(cls), 0, {} }, l);
        for (u32 k = 0; k <= l.n && !bad; k++) { u32 o = me(); if (k) o = part_of(o, nocv(cls), l.s[k - 1], 0); add(c, node(S_EXPR, 0, node(X_ASSIGN, 0, node(X_VPTR, 0, o), node(X_VTABLE, 0, mkinst(def_of(cls), nocv(cls), SPECIAL + SP_VTABLE + 16 * k)), '='))); }
    }
    NI u32 find_init(u32 p, u32 body, u64 h) const { while (p && p < body) { u32 q = p; while (!isp(q, '(') && !isp(q, '{')) { const u32 a = isp(q, '<') ? angles(q) : 0; q = a ? a : q + 1; } if (q == p + 1 && tk(p).h == h) return q; p = tk(q).match + 1; if (isp(p, DOTS)) p++; if (isp(p, ',')) p++; else break; } return 0; }
    NI u32 find_base_init(u32 p, u32 body, u32 b, const Scope& s) { while (p && p < body && !bad) { u32 q = p; while (!isp(q, '(') && !isp(q, '{')) { const u32 a = isp(q, '<') ? angles(q) : 0; q = a ? a : q + 1; } const bool pk = isp(tk(q).match + 1, DOTS); if (pk) { err(p, "initializing a pack of bases is not supported yet"); return 0; } u32 z = p; if (q > p + 1 || !is_field(p)) { const Name n = name(z, s, true); if (!bad && n.kind == N_TYPE && z == q && nocv(n.t) == b) return q; if (bad) { if (stopped()) return 0; bad = 0; } } p = tk(q).match + 1; if (isp(p, ',')) p++; else break; } return 0; }
    NI bool is_field(u32 p) { const i32 d = def_of(self); for (i32 i = find(en(d).sub, tk(p).h); i >= 0; i = en(i).next) if (en(i).kind == E_VAR) return true; return false; }
    NI void init_part(Chain& c, u32 to, u32 t, u32 q, const Scope& s) { Args a(*this); int n = 0; if (isp(q, '{')) { u32 z = q; a[0] = listval(z, &s); n = 1; addx(c, build(to, t, a, n, 2, q)); } else { list(q + 1, tk(q).match, &s, a, n); if (!bad) addx(c, build(to, t, a, n, 1, q)); } }
    NI u32 build_part(u32 to, u32 t, u32 q, const Scope& s, u32 at) { Args a(*this); int n = 0; if (isp(q, '{')) { u32 z = q; a[0] = listval(z, &s); n = 1; return build(to, t, a, n, 2, q); } list(q + 1, tk(q).match, &s, a, n); return bad ? 0 : build(to, t, a, n, 1, q); }
    NI void ctor_start(Chain& c, u32 init, u32 body, u32 cls, const Scope& s, u32 at, int skip = -1) {
        const i32 d = def_of(cls); const bool hvb = has_vbases(cls);
        if (init) { const u32 q = find_base_init(init, body, nocv(cls), s); if (bad) return; if (q) { init_part(c, me(), nocv(cls), q, s); return; } } // another constructor does the work
        u32 b[8]; u8 vf[8]; const u32 nb = vb_bases_v(nocv(cls), b, vf);
        u32 skipv = 0;
        if (hvb) {
            skipv = vb_begin_skip(c, 0);
            Chain vb{ 0, 0 };
            u32 vbl[16]; const u32 nvb = vb_virtual_bases(cls, vbl);
            for (u32 k = 0; k < nvb && !bad; k++) {
                const u32 V = vbl[k]; const u32 q = init ? find_base_init(init, body, V, s) : 0; if (bad) return;
                const i64 off = vb_vbase_complete_offset(cls, V, at);
                const u32 to = vb_at_obj(me(), cls, V, (u32)off);
                u32 code = q ? build_part(to, V, q, s, q) : build(to, V, nullptr, 0, 0, at);
                if (bad) return;
                if (has_vbases(V)) code = vb_wrap_call(code, 0);
                if (code) add(vb, node(S_EXPR, 0, code));
            }
            if (vb.first) add(c, node(S_IF, 0, vb_not(skipv), node(S_BLOCK, 0, vb.first)));
        }
        for (u32 i = 0; i < nb && !bad; i++) {
            if (vf[i] || (int)i == skip) continue;
            const u32 to = node(X_BASE, b[i], me(), i, is_empty(b[i]));
            const u32 q = init ? find_base_init(init, body, b[i], s) : 0;
            if (bad) return;
            u32 code = q ? build_part(to, b[i], q, s, q) : build(to, b[i], nullptr, 0, 0, at);
            if (bad) return;
            if (has_vbases(b[i])) code = vb_wrap_call(code, 0);
            if (code) add(c, node(S_EXPR, 0, code));
        }
        if (bad) return;
        set_vptr(c, cls);
        if (hvb) vb_set_vbptr(c, cls);
        for (i32 m = next_field(en(d).child); m >= 0 && !bad; m = next_field(en(m).sib)) {
            const Ent& x = en(m); const u32 t = var_type(field_name(m, nocv(cls))); if (!t) return; const u32 to = node(X_FIELD, t, me(), (u32)m); u32 q = init ? find_init(init, body, x.h) : 0;
            if (!q && (x.flags & F_ANON) && !x.name && init) { const i32 u = def_of(t); for (i32 k = next_field(en(u).child); k >= 0; k = next_field(en(k).sib)) { const u32 z = find_init(init, body, en(k).h); if (z) { const u32 kt = var_type(field_name(k, nocv(t))); init_part(c, node(X_FIELD, kt, to, (u32)k), kt, z, s); } } continue; }
            if (q) init_part(c, to, t, q, s); else if (x.init) addx(c, field_default(to, t, m, nocv(cls), at)); else if (!(en(d).flags & F_UNION)) { if (isref(t)) { err(at, "a reference member needs a value"); return; } if (is_class(t) && (en((i32)ty(nocv(t)).a).flags & F_UNION)) continue; addx(c, build(to, t, nullptr, 0, 0, at)); }
        }
    }
    NI void dtor_end(Chain& c, u32 cls) { // after the body: the fields and bases, last one first
        const i32 d = def_of(cls); if (en(d).flags & F_UNION) return;
        i32 end = -1;
        for (;;) {
            i32 last = -1;
            for (i32 m = next_field(en(d).child); m >= 0 && m != end; m = next_field(en(m).sib)) last = m;
            if (last < 0) break;
            const u32 t = var_type(field_name(last, nocv(cls))); if (!t) return;
            if (!isref(t)) { const u32 k = destroy(node(X_FIELD, t, me(), (u32)last), t, false); if (k) add(c, node(S_EXPR, 0, k)); }
            end = last; if (bad) return;
        }
        u32 b[8]; u8 vf[8]; u32 nb = vb_bases_v(nocv(cls), b, vf);
        while (nb-- > 0 && !bad) {
            if (vf[nb]) continue;
            u32 k = destroy(node(X_BASE, b[nb], me(), nb, is_empty(b[nb])), b[nb], false);
            if (k) { if (has_vbases(b[nb])) k = vb_wrap_call(k, 1); add(c, node(S_EXPR, 0, k)); }
        }
        if (has_vbases(cls) && vb_skip_local) {
            u32 vbl[16]; const u32 nvb = vb_virtual_bases(cls, vbl); Chain vb{ 0, 0 };
            for (u32 k = nvb; k-- > 0 && !bad;) {
                const u32 V = vbl[k]; const i64 off = vb_vbase_complete_offset(cls, V, 1);
                const u32 target = vb_at_obj(me(), cls, V, (u32)off);
                u32 kd = destroy(target, V, false);
                if (!kd) continue;
                if (has_vbases(V)) kd = vb_wrap_call(kd, 1);
                add(vb, node(S_EXPR, 0, kd));
            }
            if (vb.first) add(c, node(S_IF, 0, vb_not(vb_skip_local), node(S_BLOCK, 0, vb.first)));
        }
    }
    NI void run_special(Inst& I, u32 k, int skip) {
        const u32 cls = I.cls, at = en(I.ent).name; begin(I, cls, false); vb_skip_local = 0; const i32 d = def_of(cls); Chain c{ 0, 0 }; I.ret = k == SP_ASSIGN || k == SP_MOVE_ASSIGN ? mkref(cls, false, at) : K_VOID; u32 l[1]; const bool two = k == SP_COPY || k == SP_MOVE || k == SP_ASSIGN || k == SP_MOVE_ASSIGN, mv = k == SP_MOVE || k == SP_MOVE_ASSIGN; if (two) l[0] = mkref(mv ? cls : mkcv(cls, 1), false, at); I.sig = mklist(l, two); const u32 o = two ? local(0, l[0], LF_PARAM) : 0; I.params = param_nodes(0);
        const u32 ft = two ? (mv ? cls : mkcv(cls, 1)) : 0; const Val from = made(ft, mv ? 2 : 1, two ? node(X_DEREF, ft, use(o)) : 0);
        if (k == SP_CTOR || k == SP_INHERIT) ctor_start(c, 0, 0, cls, Scope{ -1, 0, cls, en(d).ns }, at, k == SP_INHERIT ? skip : -1);
        else if (k == SP_DTOR) {
            if (has_vbases(cls)) vb_skip_local = vb_begin_skip(c, 1);
            set_vptr(c, cls);
            if (has_vbases(cls)) {
                Chain vc{ 0, 0 }; vb_set_vbptr(vc, cls);
                if (vc.first) add(c, node(S_IF, 0, vb_not(vb_skip_local), node(S_BLOCK, 0, vc.first)));
            }
            dtor_end(c, cls);
        }
        else {
            u32 b[8]; u8 vf[8]; const u32 nb = vb_bases_v(nocv(cls), b, vf); const bool ctor_ = k == SP_COPY || k == SP_MOVE; auto part = [&](u32 to, u32 t, const Val& v) { if (ctor_) { addx(c, build(to, t, &v, 1, 1, at)); return; } if (ty(nocv(t)).k == K_ARR) { const Type A = ty(nocv(t)); if (trivial(t, 0)) { add(c, node(S_EXPR, 0, rt(2, K_VOID, arg(addr(to, t)), arg(addr(v.n, t)), num(K_ULLONG, arr_size(t, at))))); return; } if (A.n > 64) { err(at, "large array of objects"); return; } for (u32 i = 0; i < A.n && !bad; i++) assign_one(c, made(A.a, 1, item_at(to, A.a, i)), made(mkcv(A.a, cvof(v.t)), v.cat, item_at(v.n, A.a, i)), at); return; } assign_one(c, made(t, 1, to), v, at); };
            const bool hvb = has_vbases(cls);
            if (ctor_) {
                if (hvb) {
                    const u32 skipv = vb_begin_skip(c, 0);
                    Chain vb{ 0, 0 };
                    u32 vbl[16]; const u32 nvb = vb_virtual_bases(cls, vbl);
                    for (u32 k = 0; k < nvb && !bad; k++) {
                        const u32 V = vbl[k]; const i64 off = vb_vbase_complete_offset(cls, V, at);
                        const u32 to = vb_at_obj(me(), cls, V, (u32)off);
                        const u32 fr = vb_at_obj(from.n, cls, V, (u32)off);
                        const Val fv = made(mkcv(V, cvof(ft)), from.cat, fr);
                        u32 code = build(to, V, &fv, 1, 1, at);
                        if (has_vbases(V)) code = vb_wrap_call(code, 0);
                        if (code) add(vb, node(S_EXPR, 0, code));
                    }
                    if (vb.first) add(c, node(S_IF, 0, vb_not(skipv), node(S_BLOCK, 0, vb.first)));
                    for (u32 i = 0; i < nb && !bad; i++) {
                        if (vf[i]) continue;
                        const u32 bt = mkcv(b[i], cvof(ft));
                        const Val fv = made(bt, from.cat, node(X_BASE, bt, from.n, i, is_empty(b[i])));
                        u32 code = build(node(X_BASE, b[i], me(), i, is_empty(b[i])), b[i], &fv, 1, 1, at);
                        if (has_vbases(b[i])) code = vb_wrap_call(code, 0);
                        if (code) add(c, node(S_EXPR, 0, code));
                    }
                } else {
                    for (u32 i = 0; i < nb && !bad; i++) {
                        const u32 bt = mkcv(b[i], cvof(ft));
                        part(node(X_BASE, b[i], me(), i, is_empty(b[i])), b[i], made(bt, from.cat, node(X_BASE, bt, from.n, i, is_empty(b[i]))));
                    }
                }
                set_vptr(c, cls);
                if (hvb) vb_set_vbptr(c, cls);
            } else {
                for (u32 i = 0; i < nb && !bad; i++) {
                    const u32 bt = mkcv(b[i], cvof(ft));
                    const bool vb = base_virt(cls, i);
                    const u32 dst = vb ? vb_vbase_node(me(), cls, b[i]) : node(X_BASE, b[i], me(), i, is_empty(b[i]));
                    const u32 src = vb ? vb_vbase_node(from.n, cls, b[i]) : node(X_BASE, bt, from.n, i, is_empty(b[i]));
                    part(dst, b[i], made(bt, from.cat, src));
                }
            }
            if (en(d).flags & F_UNION) add(c, node(S_EXPR, 0, assign(me(), from.n))); else for (i32 m = next_field(en(d).child); m >= 0 && !bad; m = next_field(en(m).sib)) { const u32 t = var_type(field_name(m, cls)); if (!t) return; const u32 to = node(X_FIELD, t, me(), (u32)m), fr = node(X_FIELD, t, from.n, (u32)m); if (isref(t)) { add(c, node(S_EXPR, 0, assign(to, fr))); continue; } const u32 vt = en(m).flags & F_MUTABLE ? t : mkcv(t, cvof(ft)); if (ctor_ && ty(nocv(t)).k == K_ARR) { if (trivial(t, 0)) { add(c, node(S_EXPR, 0, rt(2, K_VOID, arg(addr(to, t)), arg(addr(fr, t)), num(K_ULLONG, arr_size(t, at))))); continue; } const Type A = ty(nocv(t)); if (A.n > 64) { err(at, "large array of objects"); return; } for (u32 i = 0; i < A.n && !bad; i++) { const Val v = made(mkcv(A.a, cvof(ft)), from.cat, item_at(fr, A.a, i)); addx(c, build(item_at(to, A.a, i), A.a, &v, 1, 1, at)); } continue; } part(to, t, made(vt, from.cat, fr)); }
            if (!ctor_ && !bad) add(c, node(S_RET, 0, node(X_SELF, mk(K_PTR, cls))));
        }
        if (bad) return; I.root = node(S_BLOCK, 0, c.first); I.vars = vars;
    }
    NI u32 arr_size(u32 t, u32 at) { u32 al = 1; return sizeof_type(t, at, al); }
    NI void assign_one(Chain& c, const Val& l, const Val& r, u32 at) { const Val ab[2] = { l, r }; Val o; if (!(is_class(l.t) && declared(l.t, SP_ASSIGN) < 0 && declared(l.t, SP_MOVE_ASSIGN) < 0) && overloaded('=', ab, 2, Scope{ -1, 0, 0, -1 }, at, o)) {} else if (!bad) o = assignment(l, r, '=', at); if (!bad) addx(c, flat(o)); }
    NI void run_var(Inst& I) { // a global variable or static member. params: 1 constant, 2 defined elsewhere, 3 built when the program starts
        begin(I, 0, false); const i32 e0 = I.ent & ~EMIT; u32 a = I.args; i32 e = e0; if (a && (en(e).flags & F_TEMPLATE)) e = specialize(e0, I.args, I.cls, a); u32 t = var_type(Name{ N_ENT, 0, e0, I.cls, I.args }); if (!t) return; const Ent* x = &en(e); Scope s = scope_of(e, I.cls, a);
        if (I.cls && !x->init) { const i32 d = def_of(I.cls); for (i32 i = find(ns_scope(x->ns), x->h); i >= 0; i = en(i).next) if (en(i).kind == E_OUTDEF && !en(i).npar && outer_is(en(i).name, en(d).h)) { x = &en(i); s = Scope{ x->ntp ? i : -1, x->ntp ? D->selargs[I.cls] : 0, I.cls, out_ns(i) }; break; }
            if (x == &en(e) && !(x->flags & (F_INLINE | F_CONSTEXPR))) { I.sig = t; I.params = 2; return; } } // declared only: it must be in a library
        if ((x->flags & F_EXTERN) && !x->init) for (i32 i = find(x->scope, x->h); i >= 0; i = en(i).next) if (en(i).kind == E_VAR && !((en(i).flags & F_EXTERN) && !en(i).init)) { x = &en(i); s = scope_of(i, 0, 0); break; }
        if (x->init) { t = counted(t, x->init, s); if (bad) return; }
        I.sig = t; if ((x->flags & F_EXTERN) && !x->init) { I.params = 2; return; } const u32 at = x->name; const bool br = x->init && isp(x->init, '{') && !isp(x->init - 1, '='), pa = x->init && isp(x->init, '(') && !isp(x->init - 1, '=');
        if (x->init && !is_arr(t) && (is_int(t) || is_enum(t) || is_ptr(t))) { const u32 sb = bad; const char* sm = msg; u32 q = isp(x->init, '{') ? x->init + 1 : x->init; if (isp(x->init, '{') && isp(q, '}')) { I.params = 1; I.root = num(nocv(t), 0); return; } const Val v = constant(q, s, 1); if (stopped()) return; if (!bad && v.known && !is_float(v.t)) { I.params = 1; I.root = num(nocv(t), fit(v.v, is_enum(t) ? underlying(t) : t)); return; } bad = sb; msg = sm; emit = true; }
        const u32 me_ = node(X_GLOBAL, t, (u32)(&I - D->inst)); Args a_(*this); Val& v = a_[0]; int n = 0; if (pa) list(x->init + 1, tk(x->init).match, &s, a_, n); else if (x->init) { u32 q = x->init; v = isp(q, '{') ? listval(q, &s) : expr(q, s, 1); n = 1; } if (bad) return; u32 code; if (isref(t)) { if (!n) { err(at, "a reference needs a value"); return; } u32 keep = 0; const u32 r = bind(v, t, at, &keep); if (bad) return; if (keep) nd(keep).c |= LF_STATIC; code = assign(me_, addr(r, ty(t).a)); } else code = build(me_, t, a_, n, pa ? 1 : n ? (br ? 2 : 3) : 0, at); if (bad) return;
        I.root = code ? node(S_EXPR, 0, full_expr(code, 0)) : 0; I.vars = vars; I.params = 3; if (!isref(t) && !trivial(t, F_DTOR)) { const u32 k = destroy(me_, t, false); I.fini = k ? node(S_EXPR, 0, k) : 0; }
    }

    // ------------------------------------------------------------ constexpr functions: the tree of the function is run
    struct Env { bool ref; u32 n, steps, key[20]; i64 v[20]; i64 ret; };
    NI void run_constant(const Pick& k, const i64* a, int n, Val& z, u32 at) {
        const u32 id = mkinst(k.e, k.cls, k.args); const Inst& I = D->inst[id]; const u32 st = a_load(&I.status); a_fence(); if (st == I_NEW) { waiting = true; on = id; err(at, "waiting"); return; } if (st == I_DEEP) { full = true; err(at, "nested too deeply"); } if (st != I_DONE || !I.root) return; Env e; e.steps = 0; i64 r = 0; if (interpret(I, a, n, e, r) && !(is_ptr(z.t) && r)) { z.known = true; z.v = fit(r, is_enum(z.t) ? underlying(z.t) : z.t); }
    }
    // A pointer into a constant array, while a constexpr function runs: the variable and the number of the item.
    HD i64 into_array(u32 inst) const { return (i64)((u64)5 << 60 | (u64)inst << 32); }
    HD bool points(i64 p) const { return (u64)p >> 60 == 5; }
    HD i64 moved(i64 p, i64 by) const { return (i64)(((u64)p & 0xFFFFFFFF00000000ull) | (u32)((i32)(u32)p + (i32)by)); }
    NI bool find_item(u32 n, u32 inst, i64 at, Env& e, i64& r) { // the value that the code n gives to item `at`
        for (; n; n = nd(n).a) {
            if (low() || ++e.steps > 100000) return false; const Node x = nd(n); if (x.op == X_COMMA) { if (find_item(x.b, inst, at, e, r)) return true; if (stopped()) return false; continue; }
            if (x.op == X_ZERO && nd(x.a).op == X_GLOBAL && nd(x.a).a == inst) { r = 0; return true; } if (x.op != X_ASSIGN || x.c != '=' || nd(x.a).op != X_DEREF) return false; const Node p = nd(nd(x.a).a); if (p.op != X_BIN || p.c != '+' || nd(p.a).op != X_GLOBAL || nd(p.a).a != inst || nd(p.b).op != X_INT || (i64)((u64)nd(p.b).a | (u64)nd(p.b).b << 32) != at) return false;
            const u32 t = nd(x.a).t; if (!(is_int(t) || is_enum(t)) || !eval(x.b, e, r)) return false; r = fit(r, is_enum(t) ? underlying(t) : t); return true;
        } return false;
    }
    NI const Inst* finished(u32 id) { const Inst& I = D->inst[id]; const u32 st = a_load(&I.status); a_fence(); if (st == I_NEW) { waiting = true; on = id; err(1, "waiting"); return nullptr; } if (st == I_DEEP) { full = true; err(1, "nested too deeply"); } return st == I_DONE ? &I : nullptr; }
    NI bool load(i64 p, Env& e, i64& r) { // what a pointer into a constant array points to
        if (!points(p)) return false; const u32 id = (u32)((u64)p >> 32) & 0x0FFFFFFF; const i64 at = (i32)(u32)p; const Inst* J = finished(id); if (!J || !J->root || !J->sig) return false; const Inst& I = *J;
        const Type A = ty(nocv(I.sig)); if (A.k != K_ARR || at < 0 || at >= (i64)A.n || nd(I.root).op != S_EXPR) return false; return find_item(nd(I.root).a, id, at, e, r);
    }
    NI bool ptr_bin(u64 op, i64 a, i64 b, bool two, i64& r) { // two: both are pointers
        if (!two) { if (!points(a) || (op != '+' && op != '-')) return false; r = moved(a, op == '+' ? b : -b); return true; } if (op == P2('=', '=') || op == P2('!', '=')) { r = (a == b) == (op == P2('=', '=')); return true; } if (!points(a) || !points(b) || (u64)a >> 32 != (u64)b >> 32) return false;
        const i64 x = (i32)(u32)a, y = (i32)(u32)b; switch (op) { case '-': r = x - y; return true; case '<': r = x < y; return true; case '>': r = x > y; return true; case P2('<', '='): r = x <= y; return true; case P2('>', '='): r = x >= y; return true; } return false;
    }
    NI bool interpret(const Inst& I, const i64* a, int n, Env& e, i64& r) { e.n = 0; int i = 0; for (u32 q = I.params; q; q = nd(q).next, i++) { if (i >= n || e.n >= 20) return false; e.key[e.n] = nd(q).a; e.v[e.n++] = a[i]; } if (i != n) return false; e.ref = isref(I.ret); if (run(I.root, e) != 1) return false; r = e.ret; return true; }
    NI i64* slot_var(u32 n, Env& e) { const Node& x = nd(n); if (x.op != X_LOCAL || x.b) return nullptr; for (u32 i = 0; i < e.n; i++) if (e.key[i] == x.a) return e.v + i; if (e.n >= 20) return nullptr; e.key[e.n] = x.a; e.v[e.n] = 0; return e.v + e.n++; }
    // A reference is handled as the value of what it refers to. That is right as long as the value cannot change in between: eval
    // refuses to write through a reference, and to keep the address of a variable.
    NI bool eval_ref(u32 n, Env& e, i64& r) { // n: the address of an object
        if (!n || low() || ++e.steps > 100000) return false; const Node x = nd(n); i64 a = 0;
        switch (x.op) {
        case X_ADDR: return eval(x.a, e, r);
        case X_LOCAL: if (isref(x.t)) return eval(n, e, r); return is_ptr(x.t) && eval(n, e, a) && load(a, e, r);
        case X_CAST: if (x.t) return is_ptr(x.t) && eval(n, e, a) && load(a, e, r); return eval_ref(x.a, e, r);
        case X_COMMA: return eval(x.a, e, a) && eval_ref(x.b, e, r);
        case X_COND: return eval(x.a, e, a) && eval_ref(a ? x.b : x.c, e, r);
        case X_CALL: if (isref(x.t)) return eval(n, e, r, true); return is_ptr(x.t) && eval(n, e, a) && load(a, e, r);
        case X_BIN: case X_UN: case X_POST: return x.t && is_ptr(x.t) && eval(n, e, a) && load(a, e, r);
        default: return false; }
    }
    NI bool eval(u32 n, Env& e, i64& r, bool ref = false) {
        if (!n || low() || ++e.steps > 100000) return false; const Node x = nd(n); i64 a = 0, b = 0;
        switch (x.op) {
        case X_INT: r = (i64)((u64)x.a | (u64)x.b << 32); return true;
        case X_ICE: r = 1; return true;
        case X_GLOBAL: if (x.t && !is_arr(x.t) && (cvof(x.t) & 1) && (is_int(x.t) || is_enum(x.t))) { const Inst* I = finished(x.a); if (!I || I->params != 1 || !I->root || nd(I->root).op != X_INT) return false; return eval(I->root, e, r); } if (!is_arr(x.t) || !(en(D->inst[x.a].ent & ~EMIT).flags & F_CONSTEXPR)) return false; r = into_array(x.a); return true;
        case X_ADDR: { const Node y = nd(x.a); return y.op == X_DEREF && y.a && nd(y.a).t && is_ptr(nd(y.a).t) && eval(y.a, e, r); }
        case X_LOCAL: { const i64* v = slot_var(n, e); if (!v) return false; r = *v; return true; }
        case X_CAST: if (!eval(x.a, e, r)) return false; if (x.t && (is_int(x.t) || is_enum(x.t))) r = fit(r, is_enum(x.t) ? underlying(x.t) : x.t); return !x.t || !is_float(x.t);
        case X_COND: if (!eval(x.a, e, a)) return false; return eval(a ? x.b : x.c, e, r);
        case X_COMMA: return eval(x.a, e, a) && eval(x.b, e, r);
        case X_UN: case X_POST: { if (x.c == P2('+', '+') || x.c == P2('-', '-')) { i64* v = slot_var(x.a, e); if (v && is_ptr(x.t) && points(*v)) { const i64 o = *v; *v = moved(o, x.c == P2('+', '+') ? 1 : -1); r = x.op == X_POST ? o : *v; return true; } if (!v || !is_int(x.t)) return false; const i64 o = *v; *v = fit(o + (x.c == P2('+', '+') ? 1 : -1), x.t); r = x.op == X_POST ? o : *v; return true; } if (!eval(x.a, e, a)) return false; r = x.c == '!' ? !a : fit(x.c == '-' ? (i64)(0 - (u64)a) : x.c == '~' ? ~a : a, x.t); return !is_float(x.t); }
        case X_ASSIGN: { i64* v = slot_var(x.a, e); if (v && is_ptr(nd(x.a).t)) { if (!eval(x.b, e, b)) return false; v = slot_var(x.a, e); if (x.c == '=') { *v = r = b; return true; } if (!ptr_bin(x.c & 0xFF, *v, b, false, r) || (x.c != P2('+', '=') && x.c != P2('-', '='))) return false; *v = r; return true; } if (!v || !(is_int(nd(x.a).t) || is_enum(nd(x.a).t)) || !eval(x.b, e, b)) return false; v = slot_var(x.a, e); const u32 t = nd(x.a).t; if (x.c == '=') { *v = r = fit(b, is_enum(t) ? underlying(t) : t); return true; } const u64 op = x.c == P3('<', '<', '=') ? P2('<', '<') : x.c == P3('>', '>', '=') ? P2('>', '>') : x.c & 0xFF; if (!eval_bin(op, t, nd(x.b).t, *v, b, r)) return false; *v = r = fit(r, t); return true; }
        case X_BIN: if (!eval(x.a, e, a)) return false; if (x.c == ANDAND) { if (!a) { r = 0; return true; } if (!eval(x.b, e, b)) return false; r = b != 0; return true; } if (x.c == P2('|', '|')) { if (a) { r = 1; return true; } if (!eval(x.b, e, b)) return false; r = b != 0; return true; } if (!eval(x.b, e, b)) return false; if (nd(x.a).t && nd(x.b).t) { const bool pa = is_ptr(nd(x.a).t) || is_arr(nd(x.a).t), pb = is_ptr(nd(x.b).t) || is_arr(nd(x.b).t); if (pa) return ptr_bin(x.c, a, b, pb, r); if (pb) return x.c == '+' && ptr_bin(x.c, b, a, false, r); } return eval_bin(x.c, nd(x.a).t, nd(x.b).t, a, b, r);
        case X_DEREF: return eval_ref(x.a, e, r);
        case X_CALL: { if (!x.a || nd(x.a).op != X_FN || (isref(x.t) && !ref)) return false; const Inst* J = finished(nd(x.a).a); if (!J || !J->root) return false; const Inst& I = *J; Room<i64, MAXA> v(*this); int k = 0; u32 pa = I.params; for (u32 q = x.b; q; q = nd(q).next, pa = nd(pa).next) if (k >= MAXA || !pa || !(isref(nd(pa).t) ? eval_ref(q, e, v[k++]) : eval(q, e, v[k++]))) return false; Env f; f.steps = e.steps; const bool ok = interpret(I, v, k, f, r); e.steps = f.steps; return ok; }
        } return false;
    }
    NI bool eval_bin(u64 op, u32 ta, u32 tb, i64 a, i64 b, i64& r) {
        if (!ta || !tb || !(is_int(ta) || is_enum(ta)) || !(is_int(tb) || is_enum(tb))) return false; const bool sh = op == P2('<', '<') || op == P2('>', '>'); Val x = val(ta, a), y = val(tb, b); if (is_enum(ta)) x.t = underlying(ta); if (is_enum(tb)) y.t = underlying(tb); const bool em = emit, cs = cst; emit = false; cst = false; const u32 sb = bad; bad = 0; const Val z = arith(x, y, op, sh ? 11 : op == P2('=', '=') || op == P2('!', '=') ? 8 : op == '<' || op == '>' || op == P2('<', '=') || op == P2('>', '=') ? 9 : 12, 1); emit = em; cst = cs; const bool ok = !bad && z.known; bad = sb; r = z.v; return ok;
    }
    NI int run(u32 n, Env& e) { // 0 goes on, 1 returned, 2 break, 3 continue, -1 cannot be run
        i64 v = 0; for (; n; n = nd(n).next) {
            if (low() || ++e.steps > 100000) return -1; const Node x = nd(n); int r = 0;
            switch (x.op) {
            case S_BLOCK: r = run(x.a, e); if (r) return r; break; case S_EXPR: if (x.a && !eval(x.a, e, v)) return -1; break; case S_RET: if (!x.a) return -1; return (e.ref ? eval_ref(x.a, e, e.ret) : eval(x.a, e, e.ret)) ? 1 : -1; case S_BREAK: return 2; case S_CONT: return 3;
            case S_IF: if (!eval(x.a, e, v)) return -1; r = run(v ? x.b : x.c, e); if (r) return r; break;
            case S_WHILE: for (;;) { if (!eval(x.a, e, v)) return -1; if (!v) break; r = run(x.b, e); if (r == 2) break; if (r == 1 || r < 0) return r; } break;
            case S_DO: do { r = run(x.b, e); if (r == 2) break; if (r == 1 || r < 0) return r; if (!eval(x.a, e, v)) return -1; } while (v); break;
            case S_FOR: for (;;) { if (x.b) { if (!eval(x.b, e, v)) return -1; if (!v) break; } r = run(x.d, e); if (r == 2) break; if (r == 1 || r < 0) return r; if (x.c && !eval(x.c, e, v)) return -1; } break;
            default: return -1;
            }
        } return 0;
    }
