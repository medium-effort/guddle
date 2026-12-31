    // ------------------------------------------------------------ Microsoft's symbol names (part of Print)
    // Needed for functions and variables that are in Microsoft's libraries, such as ?cout@std@@3V?$basic_ostream@...
    // A name that was used before becomes a digit, and so does the type of an earlier parameter.
    struct Names { u64 name[10]; u32 type[10]; int nn, nt; };
    HD bool again(Names& m, u64 key) { for (int i = 0; i < m.nn; i++) if (m.name[i] == key) { c((char)('0' + i)); return true; } if (m.nn < 10) m.name[m.nn++] = key; return false; }
    NI void m_number(i64 v) { if (v < 0) { c('?'); v = -v; } if (v > 0 && v <= 10) { c((char)('0' + v - 1)); return; } char b[17]; int n = 0; u64 u = (u64)v; do b[n++] = (char)('A' + (u & 15)); while (u >>= 4); while (n) c(b[--n]); c('@'); }
    NI void m_args(u32 l, Names& m) { // template arguments
        for (u32 i = 0; i < ln(l); i++) {
            const u32 t = li(l, i); const Type x = ty(t); if (x.k == K_PACK) { if (!ln(x.list)) s("$$V"); else m_args(x.list, m); continue; } if (x.k == K_VALUE) { s("$0"); m_number(x.val); continue; }
            if (x.k == K_TMPL) { s(en((i32)x.a).kind == E_CLASS ? "V" : "Y"); m_class((i32)x.a, x.own, 0, 0, m); continue; } if (x.k == K_CV) { s("$$C"); c(x.n == 1 ? 'B' : x.n == 2 ? 'C' : 'D'); m_type(x.a, m); continue; } if (x.k == K_FUNC) { s("$$A6A"); m_func(t, m); continue; } if (is_arr(t)) { s("$$B"); m_type(t, m); continue; } m_type(t, m);
        }
    }
    NI void m_class(i32 e, u32 own, u32 list, u32 key, Names& m) { // name and scopes, up to @@
        const Ent& x = en(e); if (x.flags & F_LAMBDA) { err(1, "this lambda needs a name outside this file"); return; }
        if (list) { if (!again(m, mix(0x7E, key))) { s("?$"); Names in{}; again_first(in, x); m_args(list, in); c('@'); } } else m_word(x, m);
        if (own) { const Type o = ty(nocv(own)); m_class((i32)o.a, o.own, o.list, nocv(own), m); return; } if (x.parent >= 0) { m_class(x.parent, 0, 0, 0, m); return; } m_spaces(x.ns, m); c('@');
    }
    HD void again_first(Names& in, const Ent& x) { in.name[in.nn++] = tk(x.name).h; words(tk(x.name)); c('@'); }
    NI void m_word(const Ent& x, Names& m) { if (!again(m, tk(x.name).h)) { words(tk(x.name)); c('@'); } }
    NI void m_spaces(i32 n, Names& m) { for (; n >= 0; n = en(n).ns) m_word(en(n), m); }
    NI void m_type(u32 t, Names& m) {
        if (low()) { err(1, "nested too deeply"); return; } const Type x = ty(t);
        switch (x.k) {
        case K_VOID: c('X'); return; case K_BOOL: s("_N"); return; case K_CHAR: c('D'); return; case K_SCHAR: c('C'); return; case K_UCHAR: c('E'); return; case K_CHAR8: s("_Q"); return; case K_WCHAR: s("_W"); return; case K_CHAR16: s("_S"); return; case K_CHAR32: s("_U"); return;
        case K_SHORT: c('F'); return; case K_USHORT: c('G'); return; case K_INT: c('H'); return; case K_UINT: c('I'); return; case K_LONG: c('J'); return; case K_ULONG: c('K'); return; case K_LLONG: s("_J"); return; case K_ULLONG: s("_K"); return;
        case K_FLOAT: c('M'); return; case K_DOUBLE: c('N'); return; case K_LDOUBLE: c('O'); return; case K_NULLPTR: s("$$T"); return; case K_CV: if ((x.n & 1) && ty(x.a).k == K_PTR) m_ptr(x.a, "Q", m); else m_type(x.a, m); return;
        case K_PTR: case K_LREF: case K_RREF: m_ptr(t, x.k == K_PTR ? "P" : x.k == K_LREF ? "A" : "$$Q", m); return;
        case K_ENUM: s("W4"); m_class((i32)x.a, x.own, 0, 0, m); return;
        case K_CLASS: { const Ent& e = en((i32)x.a); c(e.flags & F_UNION ? 'T' : isk(e.type, h_class) ? 'V' : 'U'); m_class((i32)x.a, x.own, x.list, t, m); return; }
        case K_ARR: s("Y0"); m_number(x.n); m_type(x.a, m); return;
        default: err(1, "a type without a name outside this file"); }
    }
    NI void m_ptr(u32 t, const char* how, Names& m) { const u32 a = ty(t).a; s(how); if (ty(nocv(a)).k == K_FUNC) { s("6A"); m_func(nocv(a), m); return; } c('E'); c((char)('A' + cvof(a))); if (is_arr(a)) { m_type(nocv(a), m); return; } m_type(a, m); }
    NI void m_func(u32 f, Names& m) { const Type x = ty(f); m_result(x.a, m); m_params(x.list, x.n & FF_ELLIPSIS, m); s(x.n & FF_NOEXCEPT ? "_E" : "Z"); }
    NI void m_result(u32 r, Names& m) { const u32 k = ty(nocv(r)).k; if (k == K_CLASS || k == K_ENUM || cvof(r)) { c('?'); c((char)('A' + cvof(r))); } m_type(nocv(r), m); }
    NI void m_params(u32 l, bool dots, Names& m) {
        if (!ln(l)) { s(dots ? "ZZ" : "X"); return; }
        for (u32 i = 0; i < ln(l); i++) { const u32 t = nocv(li(l, i)); bool old = false; for (int j = 0; j < m.nt; j++) if (m.type[j] == t) { c((char)('0' + j)); old = true; break; } if (old) continue; const u32 a = pos; m_type(t, m); if (pos - a > 1 && m.nt < 10) m.type[m.nt++] = t; }
        c(dots ? 'Z' : '@');
    }
    NI u32 access(const Ent& x) const { // 0 private, 1 protected, 2 public
        const Ent& o = en(x.parent); u32 a = isk(o.type, h_class) ? 0 : 2; for (u32 q = o.body + 1; q < x.name && tk(q).kind != T_EOF; q = skip(q)) if (isp(q + 1, ':')) a = isk(q, h_private) ? 0 : isk(q, h_protected) ? 1 : isk(q, h_public) ? 2 : a; return a;
    }
    NI void m_operator(const Ent& x) {
        struct Op { u64 h; const char* n; }; const Op l[] = { { '=', "?4" }, { P2('>', '>'), "?5" }, { P2('<', '<'), "?6" }, { '!', "?7" }, { P2('=', '='), "?8" }, { P2('!', '='), "?9" }, { '[', "?A" }, { ARROW, "?C" }, { '*', "?D" }, { P2('+', '+'), "?E" }, { P2('-', '-'), "?F" }, { '-', "?G" }, { '+', "?H" }, { '&', "?I" }, { '/', "?K" }, { '%', "?L" }, { '<', "?M" }, { P2('<', '='), "?N" }, { '>', "?O" }, { P2('>', '='), "?P" }, { '(', "?R" }, { '~', "?S" }, { '^', "?T" }, { '|', "?U" }, { P2('+', '='), "?Y" }, { P2('-', '='), "?Z" }, { h_new, "?2" }, { mix(h_new, '['), "?_U" }, { h_delete, "?3" }, { mix(h_delete, '['), "?_V" }, { P3('<', '=', '>'), "?__M" } };
        for (const Op& o : l) if (h_oper(o.h) == x.h) { s(o.n); return; } err(x.name, "this operator has no name outside this file yet");
    }
    HD bool m_ok_args(u32 l) const {
        for (u32 i = 0; i < ln(l); i++) {
            const u32 t = li(l, i); const Type x = ty(t);
            if (x.k == K_PACK) { if (ln(x.list) && !m_ok_args(x.list)) return false; continue; }
            if (x.k == K_VALUE) continue;
            if (x.k == K_TMPL) { if (!m_ok_cls((i32)x.a, x.own, 0)) return false; continue; }
            if (x.k == K_CV) { if (!m_ok_type(x.a)) return false; continue; }
            if (x.k == K_FUNC) { if (!m_ok_func(t)) return false; continue; }
            if (is_arr(t)) { if (!m_ok_type(t)) return false; continue; }
            if (!m_ok_type(t)) return false;
        }
        return true;
    }
    HD bool m_ok_cls(i32 e, u32 own, u32 list) const {
        if (e < 0 || (en(e).flags & F_LAMBDA)) return false;
        if (list && !m_ok_args(list)) return false;
        if (own) { const Type o = ty(nocv(own)); return o.k == K_CLASS && m_ok_cls((i32)o.a, o.own, o.list); }
        if (en(e).parent >= 0) return m_ok_cls(en(e).parent, 0, 0);
        return true;
    }
    HD bool m_ok_type(u32 t) const {
        const Type x = ty(t);
        switch (x.k) {
        case K_VOID: case K_BOOL: case K_CHAR: case K_SCHAR: case K_UCHAR: case K_CHAR8: case K_WCHAR: case K_CHAR16: case K_CHAR32:
        case K_SHORT: case K_USHORT: case K_INT: case K_UINT: case K_LONG: case K_ULONG: case K_LLONG: case K_ULLONG:
        case K_FLOAT: case K_DOUBLE: case K_LDOUBLE: case K_NULLPTR: return true;
        case K_CV: if ((x.n & 1) && ty(x.a).k == K_PTR) return m_ok_ptr(x.a); return m_ok_type(x.a);
        case K_PTR: case K_LREF: case K_RREF: return m_ok_ptr(t);
        case K_ENUM: return m_ok_cls((i32)x.a, x.own, 0);
        case K_CLASS: return !(en((i32)x.a).flags & F_LAMBDA) && m_ok_cls((i32)x.a, x.own, x.list);
        case K_ARR: return m_ok_type(x.a);
        default: return false;
        }
    }
    HD bool m_ok_ptr(u32 t) const {
        const u32 a = ty(t).a;
        if (ty(nocv(a)).k == K_FUNC) return m_ok_func(nocv(a));
        if (is_arr(a)) return m_ok_type(nocv(a));
        return m_ok_type(a);
    }
    HD bool m_ok_func(u32 f) const {
        const Type x = ty(f);
        if (!m_ok_type(nocv(x.a))) return false;
        for (u32 i = 0; i < ln(x.list); i++) if (!m_ok_type(nocv(li(x.list, i)))) return false;
        return true;
    }
    HD bool m_ok_operator(const Ent& x) const {
        const u64 hs[] = { '=', P2('>', '>'), P2('<', '<'), '!', P2('=', '='), P2('!', '='), '[', ARROW, '*', P2('+', '+'), P2('-', '-'), '-', '+', '&', '/', '%', '<', P2('<', '='), '>', P2('>', '='), '(', '~', '^', '|', P2('+', '='), P2('-', '='), h_new, mix(h_new, '['), h_delete, mix(h_delete, '['), P3('<', '=', '>') };
        for (u64 h : hs) if (h_oper(h) == x.h) return true;
        return false;
    }
    HD bool m_ok_symbol(const Ent& x, u32 cls, u32 args, u32 ret, u32 sig_, u32 type_) const {
        if (x.flags & F_LAMBDA) return false;
        const bool fn = x.kind == E_FUNC, ctor_ = fn && (x.flags & F_CTOR), dtor_ = fn && (x.flags & F_DTOR);
        if (args && !ctor_ && !dtor_ && !m_ok_args(args)) return false;
        if (fn && isk(x.name, h_operator) && !(x.flags & F_CONV) && !m_ok_operator(x)) return false;
        if (cls) { const Type o = ty(cls); if (!m_ok_cls((i32)o.a, o.own, o.list)) return false; }
        if (fn) {
            if (!ctor_ && !dtor_ && !m_ok_type(nocv(ret))) return false;
            for (u32 i = 0; i < ln(sig_); i++) if (!m_ok_type(nocv(li(sig_, i)))) return false;
        } else if (!m_ok_type(nocv(type_))) return false;
        return true;
    }
    NI void m_symbol(const Ent& x, u32 cls, u32 args, u32 ret, u32 sig_, u32 type_, u32 at) { // the whole name of a function or variable
        Names m{}; c('?'); const bool fn = x.kind == E_FUNC, ctor_ = fn && (x.flags & F_CTOR), dtor_ = fn && (x.flags & F_DTOR);
        if (args && !ctor_ && !dtor_) { s("?$"); if (fn && isk(x.name, h_operator) && !(x.flags & F_CONV)) m_operator(x); else again_first(m, x); m_args(args, m); c('@'); }
        else if (ctor_ || dtor_) s(ctor_ ? "?0" : "?1"); else if (fn && isk(x.name, h_operator)) { if (x.flags & F_CONV) s("?B"); else m_operator(x); } else m_word(x, m);
        if (cls) { const Type o = ty(cls); m_class((i32)o.a, o.own, o.list, cls, m); } else { m_spaces(x.ns, m); c('@'); }
        if (!fn) { c(cls ? (char)('0' + access(x)) : '3'); const u32 k = ty(nocv(type_)).k; m_type(type_, m); const bool p = k == K_PTR || k == K_LREF || k == K_RREF; if (p) c('E'); c((char)('A' + cvof(p ? ty(nocv(type_)).a : type_))); return; }
        const bool virt = (x.flags & F_VIRTUAL) || ((x.flags & F_DTOR) && cls && dtor_slot(cls) >= 0);
        if (!cls) c('Y'); else { const u32 a = access(x), k = x.flags & F_STATIC ? 1 : virt ? 2 : 0; const char* t = "ACEIKMQSU"; c(t[a * 3 + k]); if (k != 1) { c('E'); c(x.flags & F_CONST ? 'B' : 'A'); } } c('A');
        if (ctor_ || dtor_) c('@'); else m_result(ret, m); m_params(sig_, x.flags & F_ELLIPSIS, m); c('Z');
    }
