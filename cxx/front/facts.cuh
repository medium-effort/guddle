    // Part of struct Sema: facts about types and classes, the compiler's own type checks, and literals.
    u32 stop;
    HD Val val(u32 t, i64 v, bool known = true) const { return { t, 0, known, v }; }
    HD Val none() const { return { 0, 0, false, 0 }; }
    HD Val unknown() const { return { mk(K_DEP), 0, false, 0 }; }

    NI u32 common(u32 a, u32 b) const { // usual arithmetic conversions
        u32 x = ty(nocv(noref(a))).k, y = ty(nocv(noref(b))).k; if (x == K_ENUM) x = K_INT; if (y == K_ENUM) y = K_INT;
        if (x >= K_FLOAT || y >= K_FLOAT) return x > y ? x : y;
        auto up = [](u32 k) -> u32 { return k == K_CHAR32 ? K_UINT : k < K_INT ? K_INT : k; }; x = up(x); y = up(y); if (x < y) { const u32 z = x; x = y; y = z; }
        return x == K_LONG && y == K_UINT ? K_ULONG : x;
    }
    NI int binary(u32 p, u64& op, u32& len) const { // strength of the operator at p, 0 if there is none
        if (p == stop || tk(p).kind != T_P) return 0; op = tk(p).h; len = 1;
        if (op == '>' && isp(p + 1, '>') && (tk(p + 1).adj & 1) && p + 1 != stop) { op = P2('>', '>'); len = 2; return 11; }
        switch (op) {
        case ',': return -1; case '=': case P2('+', '='): case P2('-', '='): case P2('*', '='): case P2('/', '='): case P2('%', '='): case P2('&', '='): case P2('|', '='): case P2('^', '='): case P3('<', '<', '='): return 1;
        case '?': return 2; case P2('|', '|'): return 3; case ANDAND: return 4; case '|': return 5; case '^': return 6; case '&': return 7; case P2('=', '='): case P2('!', '='): return 8;
        case '<': case '>': case P2('<', '='): case P2('>', '='): return 9; case P2('<', '<'): return 11; case '+': case '-': return 12; case '*': case '/': case '%': return 13; case P2('.', '*'): case P3('-', '>', '*'): return 14;
        }
        return 0;
    }
    HD bool is_ptr(u32 t) const { const u32 k = ty(nocv(t)).k; return k == K_PTR || k == K_ARR || k == K_UARR || k == K_FUNC; }
    NI u32 decay(u32 t) { const Type x = ty(t); if (x.k == K_ARR || x.k == K_UARR) return mk(K_PTR, x.a); if (x.k == K_FUNC) return mk(K_PTR, t); return nocv(t); }

    NI u32 sizeof_type(u32 t, u32 at, u32& align) {
        t = nocv(t); const Type x = ty(t); align = 1;
        if (x.k == K_LREF || x.k == K_RREF) return sizeof_type(x.a, at, align); if (x.k == K_ARR) return x.n * sizeof_type(x.a, at, align);
        if (x.k == K_ENUM) return align = bits_of(ty(underlying(t)).k); if (x.k == K_MEMPTR) { if (ty(x.a).k == K_FUNC) return align = 8; return align = 4; }
        if (is_scalar(t)) return align = bits_of(x.k); if (x.k != K_CLASS || !define(t)) return err(at, "size of an incomplete type");
        // Microsoft's layout, for the simple cases; anything else is an error rather than a wrong size
        const i32 d = (i32)D->sel[t] - 1; if (en(d).flags & F_ALIGNED) return err(at, "size of a class with alignas"); if (low()) { return err(at, "nested too deeply"); }
        u32 off = 0, al = 1; const bool un = en(d).flags & F_UNION; u32 b[8]; const u32 nb = bases(t, b); bool any = false, pb = false; for (u32 i = 0; i < nb; i++) pb |= poly(b[i]); if (poly(t) && !pb) { off = al = 8; any = true; }
        for (u32 i = 0; i < nb && !bad; i++) { u32 a = 1; const u32 z = sizeof_type(b[i], at, a); if (is_empty(b[i])) { if (i) err(at, "size of a class with several empty bases"); continue; } if (a > al) al = a; off = (off + a - 1) / a * a + z; any = true; }
        for (i32 m = en(d).child; m >= 0 && !bad; m = en(m).sib) {
            const Ent& e = en(m); if (e.kind != E_VAR || (e.flags & F_STATIC)) continue; if (e.bits || (tk(e.type).adj & 2)) { err(at, "size of a class with bit-fields or alignas"); break; }
            const u32 ft = var_type({ N_ENT, 0, m, t, 0 }); if (!ft) break; u32 a = 1; const u32 z = ty(ft).k == K_LREF || ty(ft).k == K_RREF ? (a = 8) : sizeof_type(ft, at, a); if (a > al) al = a;
            if (un) { if (z > off) off = z; } else off = (off + a - 1) / a * a + z; any = true;
        }
        align = al; return any ? (off + al - 1) / al * al : 1;
    }
    // ------------------------------------------------------------ facts about classes
    HD i32 def_of(u32 t) { t = nocv(t); return ty(t).k == K_CLASS && define(t) ? (i32)D->sel[t] - 1 : -1; }
    NI bool poly(u32 t) { const i32 d = def_of(t); if (d < 0) return false; for (i32 m = en(d).child; m >= 0; m = en(m).sib) if (en(m).kind == E_FUNC && (en(m).flags & F_VIRTUAL)) return true; u32 b[8]; const u32 n = bases(nocv(t), b); for (u32 i = 0; i < n; i++) if (poly(b[i])) return true; return false; }
    NI bool is_empty(u32 t) { const i32 d = def_of(t); if (d < 0 || (en(d).flags & F_UNION) || poly(t)) return false; for (i32 m = en(d).child; m >= 0; m = en(m).sib) if (en(m).kind == E_VAR && !(en(m).flags & F_STATIC)) return false; u32 b[8]; const u32 n = bases(nocv(t), b); for (u32 i = 0; i < n; i++) if (!is_empty(b[i])) return false; return true; }
    NI bool derives(u32 d, u32 b) { d = nocv(d); b = nocv(b); if (ty(d).k != K_CLASS || ty(b).k != K_CLASS || !define(d)) return false; u32 x[8]; const u32 n = bases(d, x); for (u32 i = 0; i < n; i++) if (x[i] == b || derives(x[i], b)) return true; return false; }
    NI bool abstract(u32 t) { const i32 d = def_of(t); if (d < 0) return false; for (i32 m = en(d).child; m >= 0; m = en(m).sib) if (en(m).kind == E_FUNC && (en(m).flags & F_PURE)) return true; u32 b[8]; const u32 n = bases(nocv(t), b); for (u32 i = 0; i < n; i++) if (abstract(b[i])) { if (en(d).child < 0) return true; err(1, "abstract base class: not supported here yet"); return false; } return false; }
    // Only the compiler's own version of this member function, in the class and everything in it? which: F_DTOR, F_CTOR (default) or 0 (copying)
    NI bool trivial(u32 t, u32 which) {
        while (ty(nocv(t)).k == K_ARR) t = ty(nocv(t)).a; if (isref(t)) return which != F_CTOR; if (is_scalar(t)) return true; const i32 d = def_of(t); if (d < 0 || (which != F_DTOR && poly(t))) return false;
        for (i32 m = en(d).child; m >= 0; m = en(m).sib) {
            const Ent& e = en(m); if (e.kind == E_VAR && !(e.flags & F_STATIC)) { if (which == F_CTOR && e.init) return false; const u32 f = var_type({ N_ENT, 0, m, nocv(t), 0 }); if (!f || !trivial(f, which)) return false; continue; }
            if (which == F_DTOR && e.kind == E_FUNC && (e.flags & F_DTOR) && (e.flags & F_VIRTUAL)) return false;
            if (e.kind != E_FUNC || (e.flags & F_DEFAULTED)) continue;
            if (which == F_DTOR && (e.flags & F_DTOR)) return false; if (which == F_CTOR && (e.flags & F_CTOR)) return false;
            if (!which && !(e.flags & F_TEMPLATE) && e.npar >= 1 && ((e.flags & F_CTOR) || e.h == h_oper('=')) && !(e.flags & F_DELETED)) { Scope s{ -1, 0, nocv(t), e.ns }; u32 p = D->par[e.par0].ts, nm = 0; u32 x = specs(p, s); if (x) x = declarator(p, x, s, nm); if (x && nocv(noref(x)) == nocv(t)) return false; }
        }
        u32 b[8]; const u32 n = bases(nocv(t), b); for (u32 i = 0; i < n; i++) if (!trivial(b[i], which)) return false; return true;
    }
    // Does the class have conversion functions (to = false) or constructors that convert to it (to = true)?
    NI bool user_conv(u32 t, bool to) {
        const i32 d = def_of(t); if (d < 0) { err(1, "class without a definition"); return true; } for (i32 m = en(d).child; m >= 0; m = en(m).sib) { const Ent& e = en(m); if (e.kind == E_FUNC && (to ? (e.flags & F_CTOR) && e.npar && !(e.flags & F_EXPLICIT) : (e.flags & F_CONV) != 0)) return true; }
        if (to) return false; u32 b[8]; const u32 n = bases(nocv(t), b); for (u32 i = 0; i < n; i++) if (user_conv(b[i], false)) return true; return false;
    }
    NI u32 common_ptr(u32 x, u32 y) { // the type that both pointers convert to
        x = decay(x); y = decay(y); if (ty(x).k != K_PTR || ty(y).k != K_PTR) return 0; const u32 a = ty(x).a, b = ty(y).a, q = cvof(a) | cvof(b);
        const u32 t = nocv(a) == nocv(b) ? nocv(a) : nocv(a) == K_VOID || nocv(b) == K_VOID ? K_VOID : derives(a, b) ? nocv(b) : derives(b, a) ? nocv(a) : 0; return t ? mk(K_PTR, mkcv(t, q)) : 0;
    }
    NI Val trait(u64 h, u32& p, const Scope& s, bool& found) { // p at the name, followed by '('
        found = true; const u32 at = p, e = tk(p + 1).match; u32 a[MAXT], n = 0; const int pk = packi; const u32 ps = stop; stop = 0;
        auto read = [&]() {
            for (u32 q = p + 2; q < e && !bad;) { const u32 z = arg_end(q, e); if (isp(z - 1, DOTS)) { const int c = pack_len(q, z - 1, s); if (c == -2) a[n++] = mk(K_DEP); for (int i = 0; i < c && !bad && n < MAXT; i++) { packi = i; u32 r = q; a[n++] = ptype(r, s); } packi = pk; } else if (n < MAXT) { u32 r = q; a[n++] = ptype(r, s); if (!bad && r != z) err(r, "type expected"); } q = z + 1; }
            p = e + 1; stop = ps; for (u32 i = 0; i < n; i++) if (a[i] && ty(a[i]).dep) return false; return !bad;
        };
        #define IS(x) if (h == H(x)) { if (!read()) return bad ? none() : unknown();
        #define END(v) return val(K_BOOL, (v) && !bad); }
        const u32 K_NO = 0; (void)K_NO;
        IS("__is_class") const i32 d = ty(nocv(a[0])).k == K_CLASS ? (i32)ty(nocv(a[0])).a : -1; END(d >= 0 && !(en(d).flags & F_UNION))
        IS("__is_union") const i32 d = ty(nocv(a[0])).k == K_CLASS ? (i32)ty(nocv(a[0])).a : -1; END(d >= 0 && (en(d).flags & F_UNION))
        IS("__is_enum") END(is_enum(a[0]))
        IS("__is_same") END(a[0] == a[1])
        IS("__is_base_of") END(is_class(a[0]) && is_class(a[1]) && !(en((i32)ty(nocv(a[0])).a).flags & F_UNION) && (nocv(a[0]) == nocv(a[1]) || derives(a[1], a[0])))
        IS("__is_empty") END(is_empty(a[0]))
        IS("__is_polymorphic") END(poly(a[0]))
        IS("__is_abstract") END(abstract(a[0]))
        IS("__is_final") const i32 d = def_of(a[0]); END(d >= 0 && (en(d).flags & F_FINAL))
        IS("__is_trivially_copyable") u32 x = a[0]; while (ty(nocv(x)).k == K_ARR || ty(nocv(x)).k == K_UARR) x = ty(nocv(x)).a; END(is_scalar(x) || (is_class(x) && trivial(x, 0) && trivial(x, F_DTOR)))
        IS("__is_trivial") u32 x = a[0]; while (ty(nocv(x)).k == K_ARR || ty(nocv(x)).k == K_UARR) x = ty(nocv(x)).a; END(is_scalar(x) || (is_class(x) && trivial(x, 0) && trivial(x, F_DTOR) && trivial(x, F_CTOR)))
        IS("__is_trivially_destructible") END(isref(a[0]) || (nocv(a[0]) != K_VOID && ty(a[0]).k != K_FUNC && ty(nocv(a[0])).k != K_UARR && trivial(a[0], F_DTOR)))
        IS("__has_virtual_destructor") bool v = false; for (u32 x = nocv(a[0]); x && def_of(x) >= 0 && !v;) { for (i32 m = en(def_of(x)).child; m >= 0; m = en(m).sib) v |= en(m).kind == E_FUNC && (en(m).flags & F_DTOR) && (en(m).flags & F_VIRTUAL); u32 b[8]; x = bases(x, b) ? b[0] : 0; } END(v)
        if (h == H("__is_destructible") || h == H("__is_nothrow_destructible")) { if (!read()) return bad ? none() : unknown(); if (isref(a[0])) return val(K_BOOL, 1); if (nocv(a[0]) == K_VOID || ty(a[0]).k == K_FUNC || ty(nocv(a[0])).k == K_UARR) return val(K_BOOL, 0); u32 x = a[0]; while (ty(nocv(x)).k == K_ARR) x = ty(nocv(x)).a; if (is_scalar(x)) return val(K_BOOL, 1); const i32 d = def_of(x); if (d < 0) { err(at, "class without a definition"); return none(); } for (i32 m = en(d).child; m >= 0; m = en(m).sib) if (en(m).kind == E_FUNC && (en(m).flags & F_DTOR)) return val(K_BOOL, !(en(m).flags & F_DELETED)); return val(K_BOOL, 1); }
        if (h == H("__is_constructible") || h == H("__is_trivially_constructible") || h == H("__is_nothrow_constructible")) {
            if (!read()) return bad ? none() : unknown(); if (!n) { err(at, "type expected"); return none(); } bool r = constructible(a[0], a + 1, n - 1, at);
            if (r && is_class(a[0]) && h != H("__is_constructible")) { const bool tr = trivial(a[0], n == 1 ? F_CTOR : 0) && trivial(a[0], F_DTOR); if (h == H("__is_nothrow_constructible") && !tr) err(at, "noexcept of a constructor: not supported here yet"); r = tr; }
            return bad ? none() : val(K_BOOL, r);
        }
        if (h == H("__is_convertible_to")) { if (!read()) return bad ? none() : unknown(); const u32 f = a[0]; if (nocv(a[1]) == K_VOID) return val(K_BOOL, nocv(f) == K_VOID); if (ty(f).k == K_FUNC && !(ty(f).n & (FF_CONST | FF_VOLATILE | FF_LREF | FF_RREF))) return val(K_BOOL, converts(f, 1, a[1], at)); const bool r = converts(f, ty(f).k == K_LREF ? 1 : 2, a[1], at); return bad ? none() : val(K_BOOL, r); }
        if (h == H("__is_assignable") || h == H("__is_trivially_assignable") || h == H("__is_nothrow_assignable") || h == H("__is_assignable_no_precondition_check")) {
            if (!read()) return bad ? none() : unknown(); const u32 t = noref(a[0]); if (is_class(t)) { if (nocv(noref(a[1])) == nocv(t) && !cvof(t) && trivial(t, 0)) return val(K_BOOL, 1); err(at, "assignment of classes is not supported here yet"); return none(); }
            const bool r = ty(a[0]).k == K_LREF && !(cvof(t) & 1) && is_scalar(t) && nocv(a[1]) != K_VOID && (!is_enum(t) || nocv(noref(a[1])) == nocv(t)) && converts(a[1], ty(a[1]).k == K_LREF ? 1 : 2, nocv(t), at); return bad ? none() : val(K_BOOL, r);
        }
        if (h == H("__builtin_is_constant_evaluated")) { p = e + 1; stop = ps; return val(K_BOOL, 1); }
        #undef IS
        #undef END
        found = false; stop = ps; return none();
    }

    NI Val number(u32 p) const {
        const char* c = D->src + tk(p).off; const u32 n = tk(p).len; u64 v = 0; u32 i = 0, base = 10; bool fl = false, fs = false; int lg = 0; bool un = false;
        if (c[0] == '0' && n > 1) { if ((c[1] | 32) == 'x') { base = 16; i = 2; } else if ((c[1] | 32) == 'b') { base = 2; i = 2; } else base = 8; }
        for (; i < n; i++) { const char x = c[i]; if (x == '\'') continue; const u32 g = c_digit(x) ? x - '0' : base == 16 && (x | 32) >= 'a' && (x | 32) <= 'f' ? (x | 32) - 'a' + 10 : 99; if (g < base || (g < 10 && base == 8)) v = v * base + g; else break; }
        for (u32 j = i; j < n; j++) { const char x = c[j]; if (x == '.' || (base != 16 && (x | 32) == 'e') || (x | 32) == 'p') fl = true; if ((x | 32) == 'f') fs = true; if ((x | 32) == 'u') un = true; if ((x | 32) == 'l') lg++; if (x == 'i' && c[j + 1] == '6') lg = 2; }
        if (fl) return val(fs ? K_FLOAT : lg ? K_LDOUBLE : K_DOUBLE, 0, false);
        u32 t; if (lg > 1 || v > 0xFFFFFFFFu) t = un || (base != 10 && v >> 63) ? K_ULLONG : K_LLONG; else if (lg) t = un || (base != 10 && v >> 31) ? K_ULONG : v >> 31 ? K_LLONG : K_LONG; else t = un ? K_UINT : v >> 31 ? (base != 10 ? K_UINT : K_LLONG) : K_INT;
        return val(t, (i64)v);
    }
    NI Val letter(u32 p) const { // 'x'
        const char* c = D->src + tk(p).off; u32 i = 0; while (c[i] != '\'') i++; const bool w = i > 0; i++; i64 v = (i8_t)c[i];
        if (c[i] == '\\') { const char x = c[i + 1]; if (x == 'x') { v = 0; for (u32 j = i + 2; c[j] != '\''; j++) v = v * 16 + (c_digit(c[j]) ? c[j] - '0' : (c[j] | 32) - 'a' + 10); } else if (x >= '0' && x <= '7') { v = 0; for (u32 j = i + 1; c[j] != '\''; j++) v = v * 8 + c[j] - '0'; } else v = x == 'n' ? '\n' : x == 't' ? '\t' : x == 'r' ? '\r' : x == 'a' ? 7 : x == 'b' ? 8 : x == 'f' ? 12 : x == 'v' ? 11 : x; }
        const u32 t = !w ? K_CHAR : tk(p).h == h_L ? K_WCHAR : tk(p).h == h_u ? K_CHAR16 : tk(p).h == h_U ? K_CHAR32 : K_CHAR; return val(t, fit(v, t));
    }
    typedef signed char i8_t;

