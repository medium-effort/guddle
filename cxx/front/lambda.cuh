    // ------------------------------------------------------------ lambdas (part of Sema)
    // Index::lambda gives every lambda a class with operator(). Its type has a list that says where the lambda stands and what it
    // captures: the items below, then one for each captured name (two if its value is known). The captured values are the fields of
    // a __gpu2exe_caps (see main.cuh), so copying and destroying a lambda works like for any other class.
    enum : u32 { LA_TE /* template entity + 1 */, LA_ARGS, LA_CLS, LA_NS /* + 1 */, LA_THIS /* type of *this, or 0 */, LA_CAPS, LA_FIRST };
    enum : u32 { CAP_COPY, CAP_REF, CAP_KNOWN /* a constant; its value follows */, CAP_TYPE /* a type, or an entity as a number */, CAP_PACK = 4 };
    HD bool is_lambda(u32 c) const { return ty(c).k == K_CLASS && (en((i32)ty(c).a).flags & F_LAMBDA); }
    HD bool is_local(u32 c) const { return is_lambda(c) && en((i32)ty(c).a).type; } // a class inside a function: the same list, but its fields are its own
    HD i64 la(u32 c, u32 i) const { return ty(li(ty(c).list, i)).val; }
    HD Scope outer(u32 c) const { return Scope{ (i32)la(c, LA_TE) - 1, (u32)la(c, LA_ARGS), (u32)la(c, LA_CLS), (i32)la(c, LA_NS) - 1 }; }
    HD u32 self_ptr() { return selfn ? use(selfn) : node(X_SELF, mk(K_PTR, self)); }

    struct Caps { u32 *what, *type; Val* from; u32 nw, nf; }; // the list of the type, and the fields
    NI void cap_item(Caps& c, u32 tok, u32 kind, u32 n) { if (c.nw >= MAXT) { err(tok, "too many captured variables"); return; } c.what[c.nw++] = mkval(K_ULLONG, (i64)((u64)tok | (u64)kind << 32 | (u64)n << 40)); }
    NI void cap_field(Caps& c, const Val& v, u32 t, u32 at) { if (bad || !t) return; if (is_arr(t)) { err(at, "capturing a copy of an array is not supported yet"); return; } if (c.nf >= MAXT) { err(at, "too many captured variables"); return; } c.type[c.nf] = t; c.from[c.nf++] = v; }
    NI void capture(Caps& c, u32 tok, u32 l, bool ref) { // variable l of the function around the lambda
        for (u32 i = LA_FIRST; i < c.nw; i++) { if (tk((u32)ty(c.what[i]).val).h == tk(tok).h && ty(c.what[i]).a == K_ULLONG) return; if ((ty(c.what[i]).val >> 32 & 3) >= CAP_KNOWN) i++; }
        if (nd(l).op == L_TYPE || nd(l).op == L_USE) { if (nd(l).op == L_USE && en((i32)nd(l).c).kind != E_ENUMR) return; cap_item(c, tok, CAP_TYPE, 0); if (!bad && c.nw < MAXT) c.what[c.nw++] = nd(l).op == L_USE ? mkval(K_UINT, nd(l).c) : nd(l).t; return; }
        if (nd(l).op == L_PACK) { const u32 n = nd(l).c; cap_item(c, tok, (ref ? CAP_REF : CAP_COPY) | CAP_PACK, n); const int pk = packi; for (packi = 0; packi < (int)n && !bad; packi++) { const Val v = local_value(l, tok); cap_field(c, v, ref ? mkref(v.t, false, tok) : nocv(v.t), tok); } packi = pk; return; }
        const Val v = local_value(l, tok); if (bad) return; if (nd(l).c & LF_KNOWN) { cap_item(c, tok, CAP_KNOWN, 0); if (!bad && c.nw < MAXT) c.what[c.nw++] = mkval(nocv(v.t), v.v); return; }
        cap_item(c, tok, ref ? CAP_REF : CAP_COPY, 0); cap_field(c, v, ref ? mkref(v.t, false, tok) : nocv(v.t), tok);
    }
    NI Val lambda_(u32& p, const Scope& s) {
        const u32 at = p; const i32 d = find(mix(h_lambda, at), mix(h_lambda, at)); if (d < 0) { err(at, "expression expected"); return none(); }
        const i32 f = en(en(d).child).sib; const u32 e = tk(at).match, body = en(f).body, z = tk(body).match; p = z + 1; if (s.cls && ty(s.cls).dep) return unknown(); for (u32 i = 0; i < ln(s.ta); i++) if (ty(li(s.ta, i)).dep) return unknown();
        List32 what(*this), type(*this); Room<Val, MAXT> from(*this); Caps c{ what, type, from, LA_FIRST, 0 }; u32 def = 0; bool with_this = false;
        for (u32 q = at + 1; q < e && !bad;) {
            const u32 r = arg_end(q, e); const bool ref = isp(q, '&'); const u32 nm = q + ref;
            if (r == q + 1 && (ref || isp(q, '='))) def = ref ? '&' : '='; else if (isk(q, h_this)) with_this = true; else if (!isid(nm)) err(q, "this capture is not supported yet");
            else if (isp(nm + 1, '=')) { u32 y = nm + 2; const Val v = expr(y, s, 1); if (!bad && y != r) err(y, "',' expected"); if (bad) break; cap_item(c, nm, ref ? CAP_REF : CAP_COPY, 0); cap_field(c, v, ref ? mkref(v.t, false, nm) : nocv(decay(v.t)), nm); }
            else { const u32 l = find_local(tk(nm).h); if (!l || (nd(l).op != L_VAR && nd(l).op != L_PACK) || (r != nm + 1 && !isp(nm + 1, DOTS))) err(nm, "this cannot be captured"); else capture(c, nm, l, ref || (nd(l).c & LF_STATIC && nd(l).op == L_VAR)); }
            q = r + (isp(r, ',') ? 1 : 0);
        }
        for (u32 q = body + 1; q < z && !bad; q++) if (isid(q) && !isp(q - 1, '.') && !isp(q - 1, ARROW) && !isp(q - 1, COLONS) && !isp(q + 1, COLONS)) { // names that are captured because they are used
            const u32 l = find_local(tk(q).h); if (l && (nd(l).op == L_TYPE || nd(l).op == L_USE)) capture(c, q, l, false); if (!l || (nd(l).op != L_VAR && nd(l).op != L_PACK)) continue; const bool var = nd(l).op == L_VAR, st = var && (nd(l).c & LF_STATIC); if (def || st || (var && (nd(l).c & LF_KNOWN))) capture(c, q, l, def == '&' || st);
        }
        if (bad) return none(); const u32 me_ = self && (with_this || def) ? self : 0; if (with_this && !self) { err(at, "`this` outside a member function"); return none(); } if (me_) cap_field(c, made(mk(K_PTR, self), 0, emit ? self_ptr() : 0), mk(K_PTR, self), at);
        const Name ce = in_ns(GLOBAL, H("__gpu2exe_caps"), true); if (ce.kind != N_TMPL || bad) { err(at, "internal error: lambda"); return none(); } const u32 ca = bind(ce.e, mklist(c.type, c.nf), 0, at); if (bad) return none(); const u32 caps = mk(K_CLASS, (u32)ce.e, 0, ca);
        const i64 head[LA_FIRST] = { s.te + 1, s.ta, s.cls, s.ns + 1, me_, caps }; for (u32 i = 0; i < LA_FIRST; i++) c.what[i] = mkval(K_ULLONG, head[i]); const u32 t = mk(K_CLASS, (u32)d, 0, mklist(c.what, c.nw)); if (!emit) return made(t, 0, 0);
        const u32 h = node(X_HOLE, t); u32 code = 0, o = node(X_FIELD, caps, h, (u32)en(d).child), ct = caps;
        for (u32 k = 0; k < c.nf && !bad; k++) { const i32 m = en(def_of(ct)).child; code = comma(code, build(node(X_FIELD, c.type[k], o, (u32)m), c.type[k], c.from + k, 1, 1, at)); if (k + 1 < c.nf) { ct = var_type(field_name(en(m).sib, ct)); o = node(X_FIELD, ct, o, (u32)en(m).sib); } }
        return bad ? none() : made(t, 0, node(X_INIT, t, code, h));
    }
    // The types and constants of the function around it that a lambda or local class uses.
    NI bool captured(u32 cl, u64 h, Name& n) const {
        const u32 L = ty(cl).list, k = ln(L); for (u32 i = LA_FIRST; i < k; i++) { const u64 x = (u64)ty(li(L, i)).val; const u32 kind = (u32)(x >> 32 & 255); if (kind != CAP_KNOWN && kind != CAP_TYPE) continue; const u32 y = li(L, ++i); if (tk((u32)x).h != h) continue; if (kind == CAP_KNOWN) n = { N_VAL, y, -1, 0, 0 }; else if (ty(y).k == K_VALUE) n = { N_ENT, 0, (i32)ty(y).val, 0, 0 }; else n = { N_TYPE, y, -1, 0, 0 }; return true; } return false;
    }
    HD i32 local_def(u32 p) const { u32 q = p + 1; if (isk(q, h_class) || isk(q, h_struct)) q++; if (isp(q, ':')) while (!isp(q, '{') && tk(q).kind != T_EOF) q++; return find(mix(h_local, p), isid(q) ? tk(q).h : mix(0xA0A0, q)); }
    // A class or enum inside a function: makes its type and its name. p ends at its '}'.
    NI u32 local_type(u32& p, const Scope& s, i32 d) {
        const u32 at = p, nm = en(d).name, z = tk(en(d).body).match; p = z;
        if (en(d).kind == E_ENUM) { const u32 t = mk(K_ENUM, (u32)d); if (nm) locals = lnode(L_TYPE, t, nm, locals); if (!(en(d).flags & F_SCOPED)) for (i32 j = d + 1; en(j).kind == E_ENUMR && en(j).aux == (u32)d; j++) locals = lnode(L_USE, 0, en(j).name, locals, (u32)j); return t; }
        if (s.cls && ty(s.cls).dep) return mk(K_DEP); for (u32 i = 0; i < ln(s.ta); i++) if (ty(li(s.ta, i)).dep) return mk(K_DEP);
        List32 what(*this), type(*this); Room<Val, MAXT> from(*this); Caps c{ what, type, from, LA_FIRST, 0 };
        for (u32 q = at + 1; q < z && !bad; q++) if (isid(q) && q != nm && !isp(q - 1, '.') && !isp(q - 1, ARROW) && !isp(q - 1, COLONS)) { const u32 l = find_local(tk(q).h); if (l && (nd(l).op == L_TYPE || nd(l).op == L_USE || (nd(l).op == L_VAR && (nd(l).c & LF_KNOWN)))) capture(c, q, l, false); }
        if (bad) return 0; const i64 head[LA_FIRST] = { s.te + 1, s.ta, s.cls, s.ns + 1, 0, 0 }; for (u32 i = 0; i < LA_FIRST; i++) c.what[i] = mkval(K_ULLONG, head[i]);
        const u32 t = mk(K_CLASS, (u32)d, 0, mklist(c.what, c.nw)); if (nm) locals = lnode(L_TYPE, t, nm, locals); return t;
    }
    // Inside a lambda, each captured name is a reference to its field.
    struct Open { u32 obj, type; };
    NI u32 open_next(Open& w, u32 tok, Chain& c) {
        const i32 m = en(def_of(w.type)).child; const u32 t = var_type(field_name(m, w.type)), f = node(X_FIELD, t, w.obj, (u32)m), ot = isref(t) ? noref(t) : mkcv(t, cvof(self)); const u32 l = local(tok, mkref(ot, false, 1), 0); add(c, node(S_EXPR, 0, assign(use(l), isref(t) ? f : addr(f, ot))));
        if (en(m).sib >= 0) { const u32 n = var_type(field_name(en(m).sib, w.type)); w.obj = node(X_FIELD, n, w.obj, (u32)en(m).sib); w.type = n; } return l;
    }
    NI void open_captures(u32 cl, Chain& c) {
        const u32 L = ty(cl).list, n = ln(L); Open w{ 0, (u32)la(cl, LA_CAPS) }; w.obj = node(X_FIELD, w.type, me(), (u32)en((i32)ty(cl).a).child);
        for (u32 i = LA_FIRST; i < n && !bad; i++) {
            const u64 x = (u64)ty(li(L, i)).val; const u32 tok = (u32)x, kind = (u32)(x >> 32 & 255), cnt = (u32)(x >> 40);
            if (kind == CAP_KNOWN) { const Type v = ty(li(L, ++i)); const u32 l = local(tok, mkcv(v.a, 1), 0); nd(l).c |= LF_KNOWN; const u32 k = lnode(X_INT, v.a, (u32)(u64)v.val, (u32)((u64)v.val >> 32)); nd(l).next = k; add(c, node(S_EXPR, 0, assign(use(l), num(v.a, v.val)))); continue; }
            if (kind == CAP_TYPE) { i++; continue; } if (!(kind & CAP_PACK)) { open_next(w, tok, c); continue; }
            const u32 before = locals; u32 first = 0, last = 0; for (u32 j = 0; j < cnt && !bad; j++) { const u32 l = open_next(w, 0, c); if (last) nd(last).next = l; else first = l; last = l; } (void)before; locals = lnode(L_PACK, 0, tok, locals, cnt, first);
        }
        const u32 th = (u32)la(cl, LA_THIS); if (!th) { self = 0; return; } const i32 m = en(def_of(w.type)).child; const u32 l = hidden(mk(K_PTR, th)); add(c, node(S_EXPR, 0, assign(use(l), node(X_FIELD, mk(K_PTR, th), w.obj, (u32)m)))); selfn = l; self = th;
    }
    // A lambda that captures nothing can become a pointer to a normal function. Returns that function, or 0.
    NI u32 as_pointer(u32 c, u32 to) {
        c = nocv(c); to = nocv(to); if (!is_lambda(c) || is_local(c) || ty(to).k != K_PTR || ty(nocv(ty(to).a)).k != K_FUNC || la(c, LA_THIS) || !is_empty((u32)la(c, LA_CAPS))) return 0; const Type F = ty(nocv(ty(to).a)); const i32 d = (i32)ty(c).a, f = en(en(d).child).sib;
        if ((en(f).flags & F_TEMPLATE) || sig(f, c, 0) != F.list || result(f, c, 0) != F.a || bad) return 0; return mkinst(d, c, SPECIAL + SP_STATIC);
    }
    NI void run_static(Inst& I) {
        begin(I, 0, false); const i32 f = en(en((i32)ty(I.cls).a).child).sib; I.ret = result(f, I.cls, 0); I.sig = sig(f, I.cls, 0); if (bad) return; const bool big = !isref(I.ret) && by_ptr(I.ret); for (u32 k = 0; k < ln(I.sig); k++) local(0, li(I.sig, k), LF_PARAM); I.params = param_nodes(0);
        if (big) { retv = hidden(mkref(nocv(I.ret), false, 1), LF_PARAM); nd(retv).c |= LF_BYPTR; const u32 u = lnode(X_LOCAL, nd(retv).t, retv); nd(u).next = I.params; I.params = u; }
        u32 first = 0, last = 0; auto put = [&](u32 n) { n = arg(n); if (last) nd(last).next = n; else first = n; last = n; }; u32 p = I.params; if (big) { put(node(X_LOCAL, nd(p).t, nd(p).a)); p = nd(p).next; } put(num(mk(K_PTR, I.cls), 0)); for (; p; p = nd(p).next) put(node(X_LOCAL, nd(p).t, nd(p).a));
        const u32 call = node(X_CALL, I.ret, node(X_FN, 0, mkinst(f, I.cls, 0)), first); I.root = node(S_BLOCK, 0, big || I.ret == K_VOID ? node(S_EXPR, 0, call) : node(S_RET, 0, call)); I.vars = vars;
    }
    NI u32 put_auto(u32 t, u32 u) { // t with u in place of `auto`
        if (t == K_AUTO) return u; const Type x = ty(t); if (x.k == K_CV) return mkcv(put_auto(x.a, u), x.n); if (x.k == K_PTR) return mkptr(put_auto(x.a, u), 1); if (x.k == K_LREF || x.k == K_RREF) return mkref(put_auto(x.a, u), x.k == K_RREF, 1); return t;
    }
