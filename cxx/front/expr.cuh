    // Part of struct Sema: expressions. For now their type and, when it is a constant, their value.
    // `stop`: the token where the expression must end (needed for `>` in template arguments).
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
    NI Val expr(u32& p, const Scope& s, int min) {
        if (low()) { err(p, "nested too deeply"); return none(); }
        Val l = unary(p, s);
        while (!bad) {
            u64 op = 0; u32 len = 0; int pr = binary(p, op, len); if (!pr || pr < min || (pr == -1 && min > 0)) break; const u32 at = p; p += len;
            if (pr == 2) {
                Val a = expr(p, s, 1); if (!isp(p, ':')) { err(p, "':' expected"); break; } p++; Val b = expr(p, s, 1); if (bad) break;
                if (ty(l.t).dep || ty(a.t).dep || ty(b.t).dep) { l = unknown(); continue; }
                const u32 x = noref(a.t), y = noref(b.t); u32 t; u8 c = 0; if (x == y && a.cat == b.cat) { t = x; c = a.cat; } else if (nocv(x) == nocv(y)) t = nocv(x); else if ((is_arith(x) || is_enum(x)) && (is_arith(y) || is_enum(y))) t = common(x, y); else if (ty(nocv(y)).k == K_NULLPTR) t = nocv(x); else if (ty(nocv(x)).k == K_NULLPTR) t = nocv(y); else if ((t = common_ptr(x, y)) == 0) { err(at, "operands of ?: differ"); break; }
                const Val r = l.v ? a : b; l = { t, c, l.known && r.known, r.v }; continue;
            }
            Val r = expr(p, s, pr == 1 ? 1 : pr == -1 ? 1 : pr + 1); if (bad) break;
            if (pr == -1) { l = r; continue; } if (ty(l.t).dep || ty(r.t).dep) { l = unknown(); continue; }
            if (is_class(noref(l.t)) || is_class(noref(r.t)) || pr == 14) { err(at, "operators on classes are not supported here yet"); break; }
            if (pr == 1) { l.cat = 1; l.known = false; continue; }
            const u32 a = nocv(noref(l.t)), b = nocv(noref(r.t)); const bool pa = is_ptr(a), pb = is_ptr(b);
            if (pr == 3 || pr == 4) { l = val(K_BOOL, pr == 3 ? (l.v || r.v) : (l.v && r.v), (l.known && r.known) || (l.known && (pr == 3 ? l.v != 0 : l.v == 0))); continue; }
            if (pa || pb) { if (pr == 12) { if (pa && pb) l = val(K_LLONG, 0, false); else l = val(decay(pa ? a : b), 0, false); continue; } if (pr == 8 || pr == 9) { l = val(K_BOOL, 0, false); continue; } err(at, "operator on a pointer"); break; }
            if (!(is_arith(a) || is_enum(a) || ty(a).k == K_NULLPTR) || !(is_arith(b) || is_enum(b) || ty(b).k == K_NULLPTR)) { err(at, "operator on this type"); break; }
            const u32 t = pr == 11 ? common(a, K_INT) : common(a, b); const bool u = is_unsigned(t); bool k = l.known && r.known && !is_float(t); const i64 x = pr == 11 ? l.v : fit(l.v, t), y = pr == 11 ? r.v : fit(r.v, t); i64 v = 0; bool cmp = false;
            switch (op) {
            case '*': v = (i64)((u64)x * (u64)y); break; case '+': v = (i64)((u64)x + (u64)y); break; case '-': v = (i64)((u64)x - (u64)y); break;
            case '/': case '%': if (k && !y) { err(at, "division by zero in a constant"); break; } if (k) v = op == '/' ? (u ? (i64)((u64)x / (u64)y) : y == -1 ? (i64)(0 - (u64)x) : x / y) : (u ? (i64)((u64)x % (u64)y) : y == -1 ? 0 : x % y); break;
            case P2('<', '<'): v = (i64)((u64)x << (y & 63)); break; case P2('>', '>'): v = u ? (i64)((u64)x >> (y & 63)) : x >> (y & 63); break;
            case '&': v = x & y; break; case '|': v = x | y; break; case '^': v = x ^ y; break;
            case P2('=', '='): v = x == y; cmp = true; break; case P2('!', '='): v = x != y; cmp = true; break;
            case '<': v = u ? (u64)x < (u64)y : x < y; cmp = true; break; case '>': v = u ? (u64)x > (u64)y : x > y; cmp = true; break;
            case P2('<', '='): v = u ? (u64)x <= (u64)y : x <= y; cmp = true; break; case P2('>', '='): v = u ? (u64)x >= (u64)y : x >= y; cmp = true; break;
            }
            l = cmp ? val(K_BOOL, v, k) : val(t, fit(v, t), k);
        }
        return bad ? none() : l;
    }
    HD bool is_ptr(u32 t) const { const u32 k = ty(nocv(t)).k; return k == K_PTR || k == K_ARR || k == K_UARR || k == K_FUNC; }
    NI u32 decay(u32 t) { const Type x = ty(t); if (x.k == K_ARR || x.k == K_UARR) return mk(K_PTR, x.a); if (x.k == K_FUNC) return mk(K_PTR, t); return nocv(t); }

    NI Val cast(u32 t, Val v, u32 at) { // an explicit conversion
        if (ty(t).dep || (v.t && ty(v.t).dep)) return unknown(); const u32 n = nocv(t);
        if (isref(t)) return { ty(t).a, (u8)(ty(t).k == K_LREF ? 1 : 2), v.known, v.v };
        if (is_int(n) || ty(n).k == K_ENUM) { if (is_float(noref(v.t))) return val(n, 0, false); return val(n, fit(v.v, ty(n).k == K_ENUM ? underlying(n) : n), v.known && !is_ptr(noref(v.t))); }
        (void)at; return val(n, 0, false);
    }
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
    // Can a value of type `from` (cat as in Val) become `to` without a cast? For types that are not classes.
    NI bool converts(u32 from, u8 cat, u32 to, u32 at) {
        if (nocv(to) == K_VOID) return nocv(from) == K_VOID; if (nocv(from) == K_VOID) return false; const Type T = ty(to); const u32 f = noref(from);
        if (T.k == K_LREF || T.k == K_RREF) {
            const u32 x = nocv(T.a), y = nocv(f); const bool same = x == y || derives(y, x);
            if (same && (cvof(f) & ~cvof(T.a))) return false; if (same) return T.k == K_LREF ? cat == 1 || ((cvof(T.a) == 1) && cat != 1) : cat != 1 || ty(f).k == K_FUNC;
            if (T.k == K_LREF && cvof(T.a) != 1) return false; return converts(from, cat, x, at);
        }
        if (T.k == K_ARR || T.k == K_UARR || T.k == K_FUNC) return false; const u32 a = decay(f), b = nocv(to); if (a == b) return !is_class(a) || trivial(a, 0) || (err(at, "copying this class: not supported here yet"), false);
        if (is_class(a) || is_class(b)) { if (derives(a, b)) return true; if ((is_class(a) && user_conv(a, false)) || (is_class(b) && user_conv(b, true))) err(at, "conversions of classes are not supported here yet"); return false; }
        if (a == K_NULLPTR && b == K_BOOL) return true; // Microsoft's compiler allows this and the next one, the standard does not
        if (is_arith(b)) return is_arith(a) || (is_enum(a) && !(en((i32)ty(a).a).flags & F_SCOPED)) || (b == K_BOOL && (ty(a).k == K_PTR || ty(a).k == K_MEMPTR));
        if (ty(b).k == K_PTR) { if (a == K_NULLPTR) return true; if (ty(a).k != K_PTR) return false; const u32 x = ty(a).a, y = ty(b).a; if (cvof(x) & ~cvof(y)) return false; if (nocv(y) == K_VOID) return true; /* also from a function pointer */ if (ty(nocv(x)).k == K_FUNC && ty(nocv(y)).k == K_FUNC) { Type z = ty(nocv(x)); z.n &= ~FF_NOEXCEPT; return mk(z) == nocv(y); } return nocv(x) == nocv(y) || derives(x, y); }
        if (ty(b).k == K_MEMPTR) return a == K_NULLPTR; return false;
    }
    NI bool constructible(u32 t, const u32* a, u32 n, u32 at) {
        if (ty(nocv(t)).k == K_ARR) { while (ty(nocv(t)).k == K_ARR) t = ty(nocv(t)).a; return n == 0 && constructible(t, a, 0, at); } if (nocv(t) == K_VOID || ty(t).k == K_FUNC || ty(nocv(t)).k == K_UARR) return false;
        if (n == 0) { if (isref(t)) return false; if (!is_class(t)) return true; if (abstract(t)) return false; if (trivial(t, F_CTOR)) return true; const i32 d = def_of(t); bool any = false; for (i32 m = d < 0 ? -1 : en(d).child; m >= 0; m = en(m).sib) if (en(m).kind == E_FUNC && (en(m).flags & F_CTOR)) { any = true; if (en(m).npar == 0) return !(en(m).flags & F_DELETED); } if (d < 0) { err(at, "class without a definition"); return false; } if (!any) return true; err(at, "constructors are not supported here yet"); return false; }
        if (n > 1) { if (is_class(t)) err(at, "constructors are not supported here yet"); return false; }
        const u32 f = a[0]; const u8 cat = ty(f).k == K_LREF ? 1 : 2; if (ty(nocv(f)).k == K_VOID) return false; if (ty(t).k == K_FUNC) return false;
        if (is_class(t)) { if (nocv(noref(f)) == nocv(t) || derives(noref(f), t)) { if (!abstract(t) && trivial(t, 0) && !(cvof(noref(f)) & 2)) return true; } err(at, "constructors are not supported here yet"); return false; }
        if (ty(nocv(t)).k == K_ENUM) return nocv(noref(f)) == nocv(t); if (ty(t).k == K_RREF && cat == 1 && nocv(noref(f)) == nocv(ty(t).a) && ty(noref(f)).k != K_FUNC) return false; return converts(f, cat, t, at);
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

    NI Val unary(u32& p, const Scope& s) {
        const u32 at = p; const Tok& T = tk(p);
        if (T.kind == T_NUM) { p++; return number(at); } if (T.kind == T_CHR) { p++; return letter(at); }
        if (T.kind == T_STR) { while (tk(p).kind == T_STR) p++; return { mk(K_UARR, mkcv(T.h == h_L ? K_WCHAR : K_CHAR, 1)), 1, false, 0 }; }
        if (T.kind == T_P) {
            if (T.h == '!' || T.h == '-' || T.h == '~' || T.h == '+') { p++; Val v = unary(p, s); if (bad || ty(v.t).dep) return bad ? none() : unknown(); if (is_class(noref(v.t))) { err(at, "operators on classes are not supported here yet"); return none(); } if (T.h == '!') return val(K_BOOL, !v.v, v.known); const u32 t = common(v.t, K_INT); return val(t, fit(T.h == '-' ? (i64)(0 - (u64)v.v) : T.h == '~' ? ~v.v : v.v, t), v.known); }
            if (T.h == '*') { p++; Val v = unary(p, s); if (bad || ty(v.t).dep) return bad ? none() : unknown(); const u32 t = decay(nocv(noref(v.t))); if (ty(t).k != K_PTR) { err(at, "not a pointer"); return none(); } return { ty(t).a, 1, false, 0 }; }
            if (T.h == '&') { p++; Val v = unary(p, s); if (bad || ty(v.t).dep) return bad ? none() : unknown(); if (v.cat != 1) { err(at, "address of a temporary"); return none(); } return val(mk(K_PTR, noref(v.t)), 0, false); }
            if (T.h == '(') {
                const u32 e = T.match, sb = bad; const char* sm = msg; u32 q = p + 1; const u32 ps = stop; stop = 0; u32 t = fold(p, s) ? 0 : ptype(q, s);
                if (!bad && t && q == e && e + 1 != ps && !isp(e + 1, ')') && !isp(e + 1, ',') && (tk(e + 1).kind != T_P || isp(e + 1, '(') || isp(e + 1, '!') || isp(e + 1, '-') || isp(e + 1, '~') || isp(e + 1, '*') || isp(e + 1, '&'))) { p = e + 1; stop = ps; Val v = unary(p, s); return bad ? none() : cast(t, v, at); } // (T)x
                bad = sb; msg = sm; Val v = none(); if (fold(p, s)) v = folded(p, s); else { q = p + 1; v = expr(q, s, 0); if (!bad && q != e) err(q, "')' expected"); }
                stop = ps; p = e + 1; return bad ? none() : postfix(p, s, v);
            }
            if (T.h != COLONS) { err(p, "expression expected"); return none(); }
        }
        if (T.h == h_true || T.h == h_false) { p++; return val(K_BOOL, T.h == h_true); } if (T.h == h_nullptr) { p++; return val(K_NULLPTR, 0); }
        if (T.h == h_sizeof || T.h == h_alignof) {
            p++; if (isp(p, DOTS)) { const int n = pack_len(p + 2, p + 3, s); if (n == -1) { err(p + 2, "not a parameter pack"); return none(); } p += 4; return n < 0 ? unknown() : val(K_ULLONG, n); }
            u32 t = 0; if (isp(p, '(')) { const u32 e = tk(p).match, sb = bad, ps = stop; const char* sm = msg; stop = 0; u32 q = p + 1; bad = 0; t = ptype(q, s); if (bad || q != e) { bad = sb; msg = sm; q = p + 1; Val v = expr(q, s, 0); t = bad ? 0 : noref(v.t); } else bad = sb; stop = ps; p = e + 1; } else { Val v = unary(p, s); t = bad ? 0 : noref(v.t); }
            if (!t) return none(); if (ty(t).dep) return unknown(); u32 al = 1; const u32 z = sizeof_type(t, at, al); return bad ? none() : val(K_ULLONG, T.h == h_sizeof ? z : al);
        }
        if (T.h == h_noexcept) { err(p, "noexcept(...) is not supported here yet"); return none(); }
        if (T.h == h_static_cast || T.h == h_const_cast || T.h == h_reinterpret_cast) { const u32 e = angles(p + 1); u32 q = p + 2; const u32 t = ptype(q, s); if (!t) return none(); if (!e || !isp(e, '(')) { err(p, "'(' expected"); return none(); } const u32 ps = stop; stop = 0; u32 r = e + 1; Val v = expr(r, s, 0); stop = ps; p = tk(e).match + 1; return bad ? none() : postfix(p, s, cast(t, v, at)); }
        if (isid(p) && isp(p + 1, '(') && D->src[T.off] == '_' && D->src[T.off + 1] == '_') { bool f; Val v = trait(T.h, p, s, f); if (f || bad) return v; }
        // T(x), T{x}, or a name
        { const u32 sb = bad; const char* sm = msg; bad = 0; u32 q = p; const u32 t = specs(q, s); if (!bad && t && (isp(q, '(') || isp(q, '{'))) { bad = sb; msg = sm; const u32 e = tk(q).match; p = e + 1; Val v = val(t, 0); if (q + 1 < e) { const u32 ps = stop; stop = 0; u32 r = q + 1; v = expr(r, s, 1); stop = ps; if (!bad && r != e) err(r, "constructors are not supported here yet"); if (bad) return none(); v = cast(t, v, at); } else if (is_class(t)) v.known = false; return postfix(p, s, ty(t).dep ? unknown() : v); } bad = sb; msg = sm; }
        Name n = name(p, s); if (bad) return none();
        if (n.kind == N_DEP) { while (isp(p, '(') && p != stop) p = tk(p).match + 1; return unknown(); }
        if (n.kind == N_VAL) { if (ty(n.t).k == K_TPARAM) return { n.t, 3, false, 0 }; if (ty(n.t).k != K_VALUE) return unknown(); return postfix(p, s, val(ty(n.t).a, ty(n.t).val)); }
        if (n.kind == N_ENT && en(n.e).kind == E_FUNC) return postfix(p, s, call(n, p, s, at));
        if (n.kind != N_ENT) { err(at, "this name is not a value"); return none(); }
        Val v = var_value(n, at); return bad ? none() : postfix(p, s, v);
    }
    NI Val postfix(u32& p, const Scope&, Val v) { if (!bad && p != stop && (isp(p, '.') || isp(p, ARROW) || isp(p, '[') || isp(p, '('))) { if (v.t && ty(v.t).dep) { while (isp(p, '.') || isp(p, ARROW) || isp(p, '[') || isp(p, '(')) p = isp(p, '[') || isp(p, '(') ? tk(p).match + 1 : p + 2; return unknown(); } err(p, "this kind of expression is not supported here yet"); } return v; }
    // The result of calling a function whose result type is written down and that needs no choice between overloads.
    NI Val call(const Name& n, u32& p, const Scope& s, u32 at) {
        if (!isp(p, '(')) { err(at, "functions as values are not supported here yet"); return none(); } (void)s; const u32 e = tk(p).match; i32 f = -1; u32 c = 0;
        for (i32 i = find(en(n.e).scope, en(n.e).h); i >= 0; i = en(i).next) if (en(i).kind == E_FUNC) { f = i; c++; }
        if (c != 1 || e != p + 1 || en(f).npar) { err(at, "calls are not supported here yet"); return none(); }
        u32 a = 0; if (en(f).flags & F_TEMPLATE) { a = bind(f, n.args, n.cls, at); if (!a) return none(); } Scope q = scope_of(f, n.cls, a); u32 r = en(f).type, nm = 0; const int pk = packi; packi = -1; u32 t = specs(r, q); if (t) t = declarator_result(r, t, q); packi = pk; (void)nm; p = e + 1; if (!t) return none(); if (ty(t).dep) return unknown();
        return { noref(t), (u8)(ty(t).k == K_LREF ? 1 : ty(t).k == K_RREF ? 2 : 0), false, 0 };
    }
    NI u32 declarator_result(u32& p, u32 t, const Scope&) { for (;; p++) { if (isp(p, '*')) t = mkptr(t, p); else if (isp(p, '&')) t = mkref(t, false, p); else if (isp(p, ANDAND)) t = mkref(t, true, p); else if (isk(p, h_const)) t = mkcv(t, 1); else if (isk(p, h_volatile)) t = mkcv(t, 2); else return t; if (!t) return 0; } }
    NI bool fold(u32 p, const Scope&) const { const u32 e = tk(p).match; if (isp(p + 1, DOTS)) return true; for (u32 q = p + 1; q < e; q = skip(q)) if (isp(q, DOTS) && !isp(q - 1, h_sizeof) && !isk(q - 1, h_sizeof)) return true; return false; }
    NI Val folded(u32 p, const Scope& s) { // (... op pack), (pack op ...), (first op ... op pack)
        const u32 e = tk(p).match; u32 d = p + 1; while (!isp(d, DOTS)) d = skip(d); const bool left = d == p + 1; u32 a, b; u64 op; bool two = !left && d + 1 < e;
        if (left) { op = tk(d + 1).h; a = d + 2; b = e; } else { op = tk(d - 1).h; a = p + 1; b = d - 1; } if (two) { if (pack_len(a, b, s) == -1) { a = d + 2; b = e; } }
        const int n = pack_len(a, b, s), pk = packi; if (n == -2) return unknown(); if (n < 0) { err(p, "no parameter pack here"); return none(); }
        if (op != ANDAND && op != P2('|', '|') && op != '+') { err(p, "this fold is not supported here yet"); return none(); }
        Val r = val(op == '+' ? K_INT : K_BOOL, op == ANDAND); if (two) { u32 q = a == p + 1 ? d + 2 : p + 1; r = unary(q, s); }
        for (int i = 0; i < n && !bad; i++) { packi = i; const u32 ps = stop; stop = b; u32 q = a; Val v = expr(q, s, 1); stop = ps; if (bad) break; if (ty(v.t).dep) { packi = pk; return unknown(); } r.known &= v.known; r.v = op == ANDAND ? r.v && v.v : op == '+' ? r.v + v.v : r.v || v.v; if (op == '+') r.t = common(r.t, v.t); }
        packi = pk; return r;
    }
