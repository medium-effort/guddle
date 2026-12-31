// The tokenizer and the declaration reader. The reader only records where things are; what a name
// means is worked out later, when something uses it. That is why declarations can be read in any order.
#pragma once
#include "core.cuh"

HD bool c_digit(char c) { return c >= '0' && c <= '9'; }
HD bool c_name(char c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || c == '$' || c_digit(c); }
#include "win_abi.cuh"

struct LexState { u32 pos, end, al, attr; u8 alv, pack, pd, dl; u64 pst; }; // between two pieces of text: where to go on, where the last token ended, and pending attributes / #pragma pack state
struct Lexer : Core {
    // Reads the text from in.pos to `to` and returns how many tokens it has. They are written from tok[k] on if `write`.
    // The last one may go on after `to`; `out` says where the next piece really begins.
    NI u32 piece(const LexState& in, u32 to, LexState& out, u32 k, bool write) const {
        const char* s = D->src; const u32 n = D->nsrc, k0 = k; u32 i = in.pos, end = in.end; u8 al = (u8)in.al, alv = in.alv, pack = in.pack, pd = in.pd, dl = in.dl; u32 attr = in.attr; u64 pst = in.pst;
        auto put = [&](u8 kind, u32 off, u32 len, u64 h) { if (write) { Tok& t = D->tok[k]; t.kind = kind; t.off = off; t.len = len; t.h = h; t.match = t.encl = 0; t.adj = (u8)((off == end) | al | ((dl & 1) ? 4 : 0) | ((dl & 2) ? 8 : 0)); t.pack = pack; t.align = alv; t.attr = attr; } al = 0; alv = 0; attr = 0; dl = 0; end = off + len; };
        while (i < to) {
            char c = s[i];
            if (c == ' ' || c == '\n' || c == '\t' || c == '\r' || c == '\f' || c == '\v') { i++; continue; }
            if (c == '/' && s[i + 1] == '/') { while (i < n && s[i] != '\n') i++; continue; }
            if (c == '/' && s[i + 1] == '*') { i += 2; while (i < n && !(s[i] == '*' && s[i + 1] == '/')) i++; i += 2; continue; }
            if (c == '#') { u32 e = i; while (e < n && s[e] != '\n') e++; win_pragma_pack(s, i, e, pack, pd, pst); i = e < n ? e + 1 : n; continue; } // #line and #pragma left by the preprocessor
            const u32 b = i;
            if (c_digit(c) || (c == '.' && c_digit(s[i + 1]))) {
                while (c_name(s[i]) || s[i] == '.' || (s[i] == '\'' && c_name(s[i + 1])) || ((s[i] == '+' || s[i] == '-') && (s[i - 1] == 'e' || s[i - 1] == 'E' || s[i - 1] == 'p') && !(s[b] == '0' && (s[b + 1] | 32) == 'x' && s[i - 1] != 'p'))) i++;
                put(T_NUM, b, i - b, 0); k++; continue;
            }
            u64 h = 0;
            if (c_name(c)) {
                h = FNV0; while (c_name(s[i])) { h ^= (u8)s[i++]; h *= FNV1; }
                if (s[i] == '"' && (h == h_R || h == h_LR || h == h_u8R || h == h_uR || h == h_UR)) {
                    u32 d = i + 1, e = d; while (s[e] != '(') e++;
                    const u32 dl = e - d;
                    for (i = e + 1; i < n; i++) if (s[i] == ')') { u32 q = 0; while (q < dl && s[i + 1 + q] == s[d + q]) q++; if (q == dl && s[i + 1 + q] == '"') { i += dl + 2; break; } }
                    put(T_STR, b, i - b, h); k++; continue;
                }
                const bool prefix = (s[i] == '"' || s[i] == '\'') && (h == h_L || h == h_u8 || h == h_u || h == h_U);
                if (!prefix) {
                    if (h == h___declspec) { // keep align(N), uuid("...") and dllexport for the next token
                        u32 q = i; while (q < n && (s[q] == ' ' || s[q] == '\t')) q++;
                        u32 e = q; if (q < n && s[q] == '(') { u32 d = 0; for (; e < n; e++) { if (s[e] == '(') d++; else if (s[e] == ')' && !--d) { e++; break; } } } else e = i;
                        u8 av = 0; u32 uu = 0; win_scan_declspec(s, b, e, av, uu, dl);
                        if (av) { if (av > alv) alv = av; al = 2; } if (uu) attr = uu;
                        i = e; continue;
                    }
                    if (h == h___pragma || h == h___attribute__ || h == h__Pragma) { // carries no meaning here
                        u32 d = 0; for (; i < n; i++) { if (s[i] == '(') d++; else if (s[i] == ')' && !--d) { i++; break; } } continue;
                    }
                    if (h == h___cdecl || h == h___stdcall || h == h___fastcall || h == h___vectorcall || h == h___thiscall || h == h___clrcall || h == h___ptr64 || h == h___ptr32 || h == h___unaligned || h == h___restrict || h == h___w64 || h == h___extension__) continue;
                    if (h == h___forceinline || h == h___inline) h = h_inline;
                    if (h == h___alignof) h = h_alignof;
                    if (h == h___nullptr) h = h_nullptr;
                    put(T_ID, b, i - b, h); k++; continue;
                }
                c = s[i];
            }
            if (c == '"' || c == '\'') { i++; while (i < n && s[i] != c) { if (s[i] == '\\') i++; i++; } i++; put(c == '"' ? T_STR : T_CHR, b, i - b, h); k++; continue; }
            const char d = s[i + 1]; h = (u8)c; u32 l = 1;
            if (c == '[' && d == '[') { u32 q = 0; for (; i < n; i++) { if (s[i] == '[') q++; else if (s[i] == ']' && !--q) { i++; break; } } continue; } // [[attribute]]
            if (c == '.' && d == '.' && s[i + 2] == '.') { h = DOTS; l = 3; }
            else if (c == '-' && d == '>' && s[i + 2] == '*') { h = P3('-', '>', '*'); l = 3; }
            else if (c == '<' && d == '=' && s[i + 2] == '>') { h = P3('<', '=', '>'); l = 3; }
            else if (c == '<' && d == '<' && s[i + 2] == '=') { h = P3('<', '<', '='); l = 3; }
            else if ((d == '=' && (c == '=' || c == '!' || c == '<' || c == '>' || c == '+' || c == '-' || c == '*' || c == '/' || c == '%' || c == '&' || c == '|' || c == '^')) ||
                     (d == c && (c == '+' || c == '-' || c == '&' || c == '|' || c == '<' || c == ':')) || (c == '-' && d == '>') || (c == '.' && d == '*')) { h = P2(c, d); l = 2; }
            i += l; put(T_P, b, l, h);
            k++;
        }
        out = LexState{ i, end, (u32)al, attr, alv, pack, pd, dl, pst }; return k - k0;
    }
};

struct Where { u64 scope; i32 parent, ns; u32 flags; u64 cls; i32 last; }; // where a declaration stands; last: previous member

struct Index : Core {
    bool dry; u32 bad; u32 ne, nt, np; // dry: only count, so that every thread knows where its records go
    HD void init(Db* d, bool dr) { D = d; dry = dr; bad = 0; ne = nt = np = 0; }
    HD void fail(u32 p) { if (!bad) bad = p; }
    HD u32 ent(const Ent& e, Where& w, bool named = true) {
        const u32 id = ne++;
        if (dry) return id;
        if (id >= D->cap_ent) { full(C_ENT); return 0; }
        Ent& x = D->ent[id]; x = e; x.scope = e.scope ? e.scope : w.scope; x.parent = w.parent; x.ns = w.ns; x.next = -1; x.child = -1; x.sib = -1;
        if (w.parent >= 0) { if (w.last >= 0) D->ent[w.last].sib = (i32)id; else D->ent[w.parent].child = (i32)id; w.last = (i32)id; }
        if (named) link(id);
        return id;
    }
    // p at '<'. Returns the token after the matching '>', or 0 if this is a less-than sign.
    NI u32 angles(u32 p) const {
        const u32 e = tk(p).encl; int d = 0;
        for (u32 q = p; tk(q).kind != T_EOF && tk(q).encl == e; q++) {
            if (tk(q).kind != T_P) continue;
            const u64 c = tk(q).h;
            if (c == '<') { if (q == p || isid(q - 1)) d++; }
            else if (c == '>') { if (!--d) { const u8 k = tk(q + 1).kind; return k == T_NUM || k == T_STR || k == T_CHR ? 0 : q + 1; } } // `a < b, c > 0` compares
            else if (c == '(' || c == '[' || c == '{') q = tk(q).match;
            else if (c == ';' || c == ')' || c == '}') return 0;
        }
        return 0;
    }
    HD u32 skip(u32 p) const { return (isp(p, '(') || isp(p, '{') || isp(p, '[')) ? tk(p).match + 1 : p + 1; }
    HD u32 past(u32 p, u64 c) const { while (tk(p).kind != T_EOF && !isp(p, c)) p = skip(p); return p; } // finds c at this level

    NI u32 tparams(u32 p, u32& t0, u32& n) { // p at '<'
        const u32 end = angles(p); t0 = nt; n = 0;
        if (!end) { fail(p); return p + 1; }
        for (p++; p + 1 < end;) {
            TPar t{}; u32 q = p;
            if (isk(q, h_template)) { t.kind = 2; q = angles(q + 1); if (!q) { fail(p); return end; } q++; }
            else if ((isk(q, h_class) || isk(q, h_typename)) && !isp(q + 1, COLONS) && !(isid(q + 1) && (isp(q + 2, COLONS) || isp(q + 2, '<')))) { t.kind = 0; q++; }
            else { t.kind = 1; t.type = q; }
            // up to the comma; the name is the last word before it or before '='
            u32 last = 0, stop = q;
            for (; stop + 1 < end && !isp(stop, ',') && !isp(stop, '=');) {
                if (isp(stop, DOTS)) t.pack = 1;
                if (isid(stop)) last = stop;
                if (isp(stop, '<')) { const u32 a = angles(stop); if (a) { stop = a; last = 0; continue; } }
                stop = skip(stop); if (isp(stop - 1, ')')) last = 0;
            }
            if (last && last + 1 == stop && !(t.kind == 1 && (last == t.type || isp(last - 1, COLONS)))) t.h = tk(last).h;
            if (isp(stop, '=')) { t.def = stop + 1; while (stop + 1 < end && !isp(stop, ',')) { const u32 a = isp(stop, '<') && isid(stop - 1) ? angles(stop) : 0; stop = a ? a : skip(stop); } }
            if (!dry) { if (nt < D->cap_tpar) D->tpar[nt] = t; else full(C_TPAR); }
            nt++; n++; p = stop + (isp(stop, ',') ? 1 : 0);
        }
        return end;
    }
    NI u32 params(u32 p, Ent& f) { // p at '('
        const u32 end = tk(p).match; f.par0 = np; f.npar = 0;
        if (isk(p + 1, h_void) && p + 2 == end) return end + 1;
        for (p++; p < end;) {
            Par x{ p, p, 0 };
            if (isp(p, DOTS)) { f.flags |= F_ELLIPSIS; break; }
            while (p < end && !isp(p, ',') && !isp(p, '=')) { const u32 a = isp(p, '<') ? angles(p) : 0; p = a ? a : skip(p); if (isp(p, DOTS) && p + 1 == end && !isp(p - 1, ',') && isp(p - 1, ')')) { f.flags |= F_ELLIPSIS; } }
            x.te = p;
            if (isp(p, '=')) { x.def = ++p; while (p < end && !isp(p, ',')) { const u32 a = isp(p, '<') && isid(p - 1) ? angles(p) : 0; p = a ? a : skip(p); } }
            if (!dry) { if (np < D->cap_par) D->par[np] = x; else full(C_PAR); }
            np++; f.npar++; if (p < end) p++;
        }
        return end + 1;
    }
    // T x(1): do these parentheses hold values, so that x is a variable? A name alone could be a type; then it is a function.
    NI bool holds_values(u32 p) const {
        const u32 r = p + 1; const Tok& t = tk(r); if (t.kind == T_NUM || t.kind == T_STR || t.kind == T_CHR) return true;
        if (t.kind == T_P) return isp(r, '&') || isp(r, '-') || isp(r, '!') || isp(r, '~') || isp(r, '+') || isp(r, '*') || isp(r, '(');
        if (!isid(r) || isk(r, h_decltype)) return false; const u64 h = t.h; if (h == h_true || h == h_false || h == h_nullptr || h == h___nullptr || h == h_fn_name || h == h_new || h == h_sizeof || h == h_static_cast || h == h_reinterpret_cast || h == h_const_cast) return true; if (is_builtin_type(r)) return false;
        u32 q = r + 1; while (isp(q, COLONS) && isid(q + 1)) q += 2; if (isp(q, '(')) return !isp(q + 1, '*') && !isp(q + 1, '&') && !isp(q + 1, ANDAND) && holds_values(q);
        return isp(q, '.') || isp(q, ARROW) || isp(q, '+') || isp(q, '-') || isp(q, '/') || isp(q, '%') || isp(q, '[') || isp(q, '?') || isp(q, '|') || isp(q, P2('=', '='));
    }
    NI u32 function(u32 p, Ent& f, Where& w) { // p at the '(' of the parameters
        if (f.kind != E_OUTDEF) f.kind = E_FUNC; p = params(p, f);
        for (;; p++) {
            if (isk(p, h_const)) f.flags |= F_CONST; else if (isk(p, h_volatile)) f.flags |= F_VOLATILE; else if (isp(p, '&')) f.flags |= F_LREF; else if (isp(p, ANDAND)) f.flags |= F_RREF;
            else if (isk(p, h_override)) f.flags |= F_VIRTUAL; else if (isk(p, h_final)) f.flags |= F_VIRTUAL;
            else if (isk(p, h_noexcept)) { if (isp(p + 1, '(')) { f.bits = p + 2; p = tk(p + 1).match; } else f.flags |= F_NOEXCEPT; }
            else if (isk(p, h_throw)) { p = tk(p + 1).match; f.flags |= F_NOEXCEPT; }
            else if (isk(p, h_requires)) { p = cx_skip_clause(*this, p + 1); if (tk(p).kind == T_EOF || isp(p, '{') || isp(p, ';') || isp(p, '=') || isp(p, ':') || isp(p, ARROW)) break; p--; }
            else break;
        }
        if (isp(p, ARROW)) { f.type = f.decl = p + 1; f.flags |= F_TRAILING; for (p++; tk(p).kind != T_EOF && !isp(p, '{') && !isp(p, ';') && !isp(p, '=');) { const u32 a = isp(p, '<') ? angles(p) : 0; p = a ? a : skip(p); } }
        if (isk(p, h_requires)) p = cx_skip_clause(*this, p + 1);
        if (isp(p, '=')) { p++; if (isk(p, h_default)) f.flags |= F_DEFAULTED; else if (isk(p, h_delete)) f.flags |= F_DELETED; else f.flags |= F_PURE; p++; }
        if (isp(p, ':')) { f.init = ++p; for (;;) { while (tk(p).kind != T_EOF && !isp(p, '(') && !isp(p, '{')) { const u32 a = isp(p, '<') ? angles(p) : 0; p = a ? a : p + 1; } p = skip(p); if (isp(p, DOTS)) p++; if (isp(p, ',')) p++; else break; } }
        while (isp(p, ')')) { // function returning a pointer or pointer to member: `void (*f())(int)`
            p++; while (isp(p, '(') || isp(p, '[')) p = skip(p);
            for (;; p++) { if (isk(p, h_const) || isk(p, h_volatile) || isp(p, '&') || isp(p, ANDAND)) continue; if (isk(p, h_noexcept)) { if (isp(p + 1, '(')) p = tk(p + 1).match; continue; } if (isk(p, h_throw) && isp(p + 1, '(')) { p = tk(p + 1).match; continue; } break; }
        }
        if (isp(p, '{')) { f.body = p; p = tk(p).match + 1; } else if (isp(p, ';')) p++; else fail(p);
        ent(f, w); return p;
    }
    NI u32 klass(u32 p, Ent c, Where& w, bool& defined, u32 alias = 0) { // p at class, struct or union
        const u32 key = p; defined = false; c.kind = E_CLASS; c.type = key; if (isk(p, h_union)) c.flags |= F_UNION;
        if (tk(key).adj & 2) c.flags |= F_ALIGNED; if (tk(key).align > c.align) c.align = tk(key).align; if (tk(key).attr) c.bits = tk(key).attr;
        p++;
        while (isk(p, h_alignas) && isp(p + 1, '(')) {
            if (tk(p).adj & 2) c.flags |= F_ALIGNED; if (tk(p).align > c.align) c.align = tk(p).align; if (tk(p).attr) c.bits = tk(p).attr;
            if (!c.win) c.win = p; p = tk(p + 1).match + 1;
        }
        if (isp(p, '{')) { c.name = alias; c.h = mix(0xA0A0, p); if (tk(p).attr) c.bits = tk(p).attr; if (tk(p).align > c.align) c.align = tk(p).align; }
        else {
            i32 owner = -1; bool ns_owner = false; u64 ns_scope = w.scope;
            while (isid(p) && isp(p + 1, COLONS)) {
                const u64 sc = owner >= 0 ? en(owner).sub : ns_scope;
                i32 f = -1; for (i32 i = find(sc, tk(p).h); i >= 0; i = en(i).next) if (en(i).kind == E_CLASS || en(i).kind == E_NS) { f = i; break; }
                if (f >= 0) { owner = f; ns_owner = en(f).kind == E_NS; ns_scope = en(f).sub; }
                else { owner = -1; ns_owner = true; ns_scope = mix(sc, tk(p).h); }
                p += 2;
            }
            if (!isid(p)) return key;
            if (tk(p).adj & 2) c.flags |= F_ALIGNED; if (tk(p).align > c.align) c.align = tk(p).align; if (tk(p).attr) c.bits = tk(p).attr;
            c.name = p; c.h = tk(p).h; p++;
            if (isp(p, '<')) { const u32 a = angles(p); if (!a) return key; c.kind = E_SPEC; c.decl = p; p = a; }
            if (isk(p, h_final) && !isp(p + 1, ';')) { c.flags |= F_FINAL; p++; }
            if (ns_owner) { w.scope = ns_scope; w.parent = -1; if (owner >= 0) w.ns = owner; w.last = -1; }
            else if (owner >= 0) {
                w.scope = en(owner).sub; w.parent = owner; i32 last = -1;
                for (i32 ch = en(owner).child; ch >= 0; ch = en(ch).sib) last = ch;
                w.last = last;
            }
        }
        if (!isp(p, '{') && !isp(p, ':') && !isp(p, ';')) {
            if (c.name) { // an elaborated type specifier is an implicit forward declaration of its tag
                bool have = false; for (i32 i = find(w.scope, c.h); i >= 0; i = en(i).next) if (en(i).kind == E_CLASS || en(i).kind == E_ENUM || en(i).kind == E_TYPEDEF) { have = true; break; }
                if (!have) { Ent t{}; t.kind = E_CLASS; t.name = c.name; t.h = c.h; t.type = key; t.flags = c.flags & (F_UNION | F_TEMPLATE); ent(t, w); }
            }
            return key; // `struct X* p`: only names a type
        }
        if (isp(p, ';') && c.flags & F_FRIEND) return key;
        defined = true;
        if (isp(p, ':')) { c.init = p + 1; for (p++; tk(p).kind != T_EOF && !isp(p, '{');) { const u32 a = isp(p, '<') ? angles(p) : 0; p = a ? a : skip(p); } }
        if (isp(p, ';')) { ent(c, w); return p; }
        c.body = p; const u32 end = tk(p).match; const u32 id = ne; c.sub = mix(0xC1A55, p); ent(c, w);
        Where in{ c.sub, (i32)id, w.ns, w.flags & F_EXTC, c.h, -1 };
        for (p++; p < end && !bad;) p = item(p, in);
        return end + 1;
    }
    NI u32 enumeration(u32 p, Ent e, Where& w, bool& defined, u32 alias = 0) {
        const u32 key = p; e.kind = E_ENUM; e.type = key; defined = false; p++;
        if (isk(p, h_class) || isk(p, h_struct)) { e.flags |= F_SCOPED; p++; }
        if (isid(p)) { e.name = p; e.h = tk(p).h; p++; } else { e.name = alias; e.h = 0; }
        if (isp(p, ':')) { e.init = p + 1; while (!isp(p, '{') && !isp(p, ';')) p++; }
        if (!isp(p, '{') && !(isp(p, ';') && e.init)) return key;
        defined = true; if (isp(p, ';')) { ent(e, w); return p; }
        if (!e.h) e.h = mix(0xA0A0, p);
        e.body = p; e.sub = mix(0xE101, p); const u32 end = tk(p).match, id = ent(e, w);
        u32 base = 0, delta = 0;
        for (p++; p < end;) {
            Ent v{}; v.kind = E_ENUMR; v.name = p; v.h = tk(p).h; v.aux = id; if (e.flags & F_SCOPED) v.scope = e.sub; p++;
            if (isp(p, '=')) { base = p + 1; delta = 0; p = past(p, ','); if (p > end) p = end; }
            v.init = base; v.npar = delta++; ent(v, w); if (p < end) p++;
        }
        return end + 1;
    }
    HD bool is_spec(u32 p) const { return isk(p, h_static) || isk(p, h_extern) || isk(p, h_inline) || isk(p, h_virtual) || isk(p, h_explicit) || isk(p, h_constexpr) || isk(p, h_consteval) || isk(p, h_constinit) || isk(p, h_mutable) || isk(p, h_thread_local) || isk(p, h_register); }
    HD bool is_builtin_type(u32 p) const { const u64 h = tk(p).h; return isid(p) && (h == h_int || h == h_char || h == h_void || h == h_bool || h == h_long || h == h_short || h == h_unsigned || h == h_signed || h == h_float || h == h_double || h == h_auto || h == h_wchar_t || h == h_char8_t || h == h_char16_t || h == h_char32_t || h == h___int8 || h == h___int16 || h == h___int32 || h == h___int64 || h == h_const || h == h_volatile); }

    // One declaration. Returns the token after it.
    NI u32 item(u32 p, Where& w) {
        const u32 first = p;
        if (isp(p, ';')) return p + 1;
        if ((isk(p, h_public) || isk(p, h_private) || isk(p, h_protected)) && isp(p + 1, ':')) return p + 2;
        if (isk(p, h_static_assert)) { Ent a{}; a.kind = E_ASSERT; a.name = p; a.init = p + 2; ent(a, w, false); return past(p, ';') + 1; }
        Ent e{}; e.flags = w.flags;
        if (isk(p, h_inline) && isk(p + 1, h_namespace)) { p++; e.flags |= F_INLINE; }
        if (isk(p, h_namespace)) {
            e.kind = E_NS; p++;
            if (isid(p) && isp(p + 1, '=')) { e.kind = E_NSALIAS; e.name = p; e.h = tk(p).h; e.type = p + 2; ent(e, w); return past(p, ';') + 1; }
            e.scope = w.scope; e.sub = w.scope;
            Where in = w; while (isid(p)) { e.name = p; e.h = tk(p).h; e.scope = e.sub; e.sub = mix(e.sub, e.h); p++; if (isp(p, COLONS)) { p++; in.ns = (i32)ent(e, in); } } // A::B::C { }: also A and B
            if (!isp(p, '{')) { fail(p); return p + 1; }
            e.body = p; if (!e.name) { e.flags |= F_ANON; e.h = mix(0xA0A0, p); }
            ent(e, in);
            if (e.flags & F_INLINE) { Ent u{}; u.kind = E_USINGDIR; u.h = H("using namespace"); u.sub = e.sub; u.scope = e.scope; ent(u, w); }
            return tk(p).match + 1;
        }
        if (isk(p, h_extern) && tk(p + 1).kind == T_STR) {
            const bool c = tk(p + 1).len == 3; e.flags = c ? e.flags | F_EXTC : e.flags & ~F_EXTC; p += 2;
            if (isp(p, '{')) { e.kind = E_NS; e.transparent = 1; e.sub = w.scope; e.body = p; e.h = mix(0xA0A0, p); ent(e, w); return tk(p).match + 1; }
        }
        if (isk(p, h_template)) {
            if (!isp(p + 1, '<')) return past(p, ';') + 1; // explicit instantiation
            p = tparams(p + 1, e.tp0, e.ntp);
            if (isk(p, h_requires)) { if (!e.req) e.req = p + 1; p = cx_skip_clause(*this, p + 1); }
            if (isk(p, h_template)) { // member template of a class template defined outside its class: outer and inner template headers
                if (!isp(p + 1, '<')) return past(p, ';') + 1;
                u32 t0 = 0, n = 0; p = tparams(p + 1, t0, n); e.ntp += n;
                if (isk(p, h_requires)) { if (!e.req) e.req = p + 1; p = cx_skip_clause(*this, p + 1); }
            }
            e.flags |= e.ntp ? F_TEMPLATE : F_FULLSPEC;
        }
        if (isk(p, h_concept)) return cx_concept_decl(*this, p, e, w);
        if (isk(p, h_using)) {
            p++; if (isk(p, h_namespace)) { e.kind = E_USINGDIR; e.h = H("using namespace"); e.type = p + 1; ent(e, w); return past(p, ';') + 1; }
            if (isid(p) && isp(p + 1, '=')) { e.kind = E_TYPEDEF; e.flags |= F_ALIAS; e.name = p; e.h = tk(p).h; e.type = p + 2; ent(e, w); return past(p, ';') + 1; }
            for (;;) {
                if (isk(p, h_typename)) p++;
                Ent u = e; u.kind = E_USING; u.type = p; u32 last = p;
                while (tk(p).kind != T_EOF && !isp(p, ',') && !isp(p, ';')) { if (isid(p)) last = p; if (isk(p, h_operator)) { last = p; p++; if (isp(p, '(') || isp(p, '[')) p++; } const u32 a = isp(p, '<') ? angles(p) : 0; p = a ? a : p + 1; }
                u.name = last; u.h = isk(last, h_operator) ? h_oper(tk(last + 1).h) : tk(last).h; if (w.parent >= 0 && isp(last - 1, COLONS)) { u32 q = last - 2; if (isp(q, '>')) { int k = 0; for (;; q--) { if (isp(q, '>')) k++; else if (isp(q, '<') && !--k) { q--; break; } } } if (isid(q) && tk(q).h == u.h) u.h = h_inherit; } // using Base::Base;
                ent(u, w); if (!isp(p, ',')) break; p++;
            }
            return p + 1;
        }
        bool td = false;
        if (isk(p, h_typedef)) { td = true; p++; }
        if (isk(p, h_friend)) {
            e.flags |= F_FRIEND; p++; u32 q = p; while (tk(q).kind != T_EOF && !isp(q, ';') && !isp(q, '{')) q = skip(q);
            if (!isp(q, '{')) return q + 1; // only gives access, which is not checked
        }
        for (;;) {
            if (tk(p).adj & 4) e.dll |= 1;
            if (tk(p).adj & 8) e.dll |= 2;
            if (isk(p, h_alignas) && isp(p + 1, '(')) {
                if (!e.win) e.win = p; if (tk(p).align > e.align) e.align = tk(p).align;
                p = tk(p + 1).match + 1; continue;
            }
            if (!is_spec(p)) break;
            if (tk(p).align > e.align) e.align = tk(p).align;
            const u64 h = tk(p).h;
            e.flags |= h == h_static ? F_STATIC : h == h_extern ? F_EXTERN : h == h_virtual ? F_VIRTUAL : h == h_explicit ? F_EXPLICIT : (h == h_constexpr || h == h_consteval) ? F_CONSTEXPR | F_INLINE : h == h_inline ? F_INLINE : h == h_mutable ? F_MUTABLE : 0;
            if (h == h_consteval) e.ceval = 1;
            if (h == h_explicit && isp(p + 1, '(')) { e.flags &= ~F_EXPLICIT; e.aux = p + 2; p = tk(p + 1).match; } // explicit(condition)
            p++;
        }
        e.type = p; bool defined = false;
        if (tk(e.type).align > e.align) e.align = tk(e.type).align;
        u32 q = p; while (isk(q, h_const) || isk(q, h_volatile)) q++;
        u32 tag_alias = 0;
        if (td) {
            u32 b = q; while (b < (u32)D->ntok && !isp(b, '{') && !isp(b, ';')) { const u32 a = isp(b, '<') ? angles(b) : 0; b = a ? a : b + 1; }
            if (isp(b, '{')) { const u32 after = tk(b).match + 1; if (isid(after)) tag_alias = after; }
        }
        if (isk(q, h_class) || isk(q, h_struct) || isk(q, h_union)) { Ent c = e; if (td) c.flags &= ~F_ALIAS; const u32 r = klass(q, c, w, defined, tag_alias); if (defined) p = r; }
        else if (isk(q, h_enum)) { const u32 r = enumeration(q, e, w, defined, tag_alias); if (defined) p = r; }
        if (defined) {
            if (isp(p, ';')) {
                if (w.parent >= 0 && isp(q + 1, '{') && !isk(q, h_enum)) { Ent a = e; a.kind = E_VAR; a.flags |= F_ANON; a.h = mix(0xA1A1, q); a.decl = p; ent(a, w); } // anonymous union
                return p + 1;
            }
            e.tp0 = e.ntp = 0;
        }
        // constructor, destructor, conversion
        if (w.parent >= 0 && !td) {
            u32 n = p; if (isp(n, '~')) { Ent f = e; f.name = n + 1; f.h = h_dtor; f.flags |= F_DTOR; return function(n + 2, f, w); }
            if (isid(n) && tk(n).h == w.cls && isp(n + 1, '(') && !isp(tk(n + 1).match + 1, '(')) { Ent f = e; f.name = n; f.h = h_ctor; f.flags |= F_CTOR; f.type = 0; return function(n + 1, f, w); } // T(min)() is a method, not a constructor
        }
        if (!defined) e.decl = 0;
        return declarators(p, e, w, td, first);
    }
    NI u32 declarators(u32 p, Ent e, Where& w, bool td, u32 first) {
        (void)first; bool more = false; if (e.type != p) e.decl = p;
        for (;;) {
            u32 name = 0, q = p; bool inner = false, fn_ptr = false; u32 fn_at = 0;
            // The name is the last word before one of ( ; = { , : [
            for (; tk(q).kind != T_EOF; q++) {
                if (tk(q).adj & 4) e.dll |= 1;
                if (tk(q).adj & 8) e.dll |= 2;
                if (isid(q)) {
                    if (isk(q, h_alignas) && isp(q + 1, '(')) { if (!e.win) e.win = q; if (tk(q).align > e.align) e.align = tk(q).align; q = tk(q + 1).match; continue; }
                    const u64 h = tk(q).h;
                    if (h == h_operator) {
                        Ent f = e; f.name = q; q++;
                        if (tk(q).kind == T_STR) { while (!isp(q, ';') && !isp(q, '{')) q = skip(q); return isp(q, '{') ? tk(q).match + 1 : q + 1; } // operator""_x
                        const bool named = isid(q) && !isk(q, h_new) && !isk(q, h_delete);
                        if (named || isp(q, COLONS)) { f.h = h_conv; f.flags |= F_CONV; f.type = q; while (tk(q).kind != T_EOF && !isp(q, '(')) { const u32 a = isp(q, '<') ? angles(q) : 0; q = a ? a : q + 1; } f.decl = f.type; }
                        else {
                            u64 op = tk(q).h; if (isp(q, '(') || isp(q, '[')) q++; // operator() and operator[]
                            if (isid(q) && isp(q + 1, '[')) { op = mix(op, '['); q += 2; }
                            if (isp(q, '>') && isp(q + 1, '>') && (tk(q + 1).adj & 1)) { op = P2('>', '>'); q++; } else if (isp(q, '>') && isp(q + 1, P2('>', '=')) && (tk(q + 1).adj & 1)) { op = P3('>', '>', '='); q++; }
                            f.h = h_oper(op); q++;
                        }
                        if (isp(q, '<')) { const u32 a = angles(q); if (a) q = a; }
                        if (!isp(q, '(')) { fail(q); return q + 1; }
                        if (name && isp(f.name - 1, COLONS)) { f.kind = E_OUTDEF; }
                        if (e.flags & F_FRIEND) { Where o{ w.ns >= 0 ? en(w.ns).sub : GLOBAL, w.parent, w.ns, w.flags, 0, w.last }; f.scope = o.scope; const u32 r = function(q, f, w); return r; }
                        return function(q, f, w);
                    }
                    if ((h == h_decltype || h == h_noexcept || h == h_alignof || h == h___underlying_type) && isp(q + 1, '(')) { q = tk(q + 1).match; name = 0; continue; }
                    if (h == h_const || h == h_volatile || h == h_typename || h == h_final) continue;
                    if (isp(q + 1, '<')) { const u32 a = angles(q + 1); if (a) { name = 0; if ((isp(a, '(') && !isp(a + 1, '*')) || isp(a, '=') || isp(a, ';') || isp(a, '{') || isp(a, '[')) { name = q; e.aux = q + 1; } q = a - 1; continue; } }
                    name = q; continue;
                }
                if (isp(q, '(')) {
                    if (isid(q + 1) && isp(q + 2, ')') && isp(q + 3, '(')) { name = q + 1; q += 3; break; } // (max)(a, b)
                    // T (*name)(...), T (&name)[N], T (C::*name)(...) and typedefs with arbitrary return types
                    bool ptr = false; u32 z = q + 1;
                    if (isp(z, '*') || isp(z, '&') || isp(z, ANDAND)) ptr = true;
                    else while (isid(z) || isp(z, COLONS)) {
                        if (isp(z, COLONS)) { z++; if (isp(z, '*')) { ptr = true; break; } continue; }
                        z++; if (isp(z, '<')) { const u32 a = angles(z); if (!a) break; z = a; } if (!isp(z, COLONS)) break;
                    }
                    if (ptr) {
                        u32 r = q + 1; while (isp(r, '*') || isp(r, '&') || isp(r, ANDAND) || isk(r, h_const) || isp(r, '(') || (isid(r) && isp(r + 1, COLONS)) || isp(r, COLONS)) r++;
                        if (isid(r)) { name = r; inner = true; if (isp(r + 1, '(')) { fn_ptr = true; fn_at = r + 1; } q = skip(q); for (;;) { if (isp(q, '(') || isp(q, '[')) { q = skip(q); continue; } if (isk(q, h_const) || isk(q, h_volatile) || isp(q, '&') || isp(q, ANDAND) || isk(q, h_override) || isk(q, h_final)) { q++; continue; } if (isk(q, h_noexcept)) { q++; if (isp(q, '(')) q = skip(q); continue; } if (isk(q, h_throw) && isp(q + 1, '(')) { q = skip(q + 1); continue; } break; } break; }
                    }
                    if (name && (name + 1 == q || isp(q - 1, '>')) && !is_builtin_type(name)) break;
                    fail(q); return past(q, ';') + 1;
                }
                if (isp(q, '~') && isp(q - 1, COLONS) && isid(q + 1)) { e.flags |= F_DTOR; name = ++q; continue; } // A::~A()
                if (isp(q, COLONS) || isp(q, '*') || isp(q, '&') || isp(q, ANDAND) || isp(q, DOTS)) continue;
                break;
            }
            if (fn_ptr) { Ent f = e; f.name = name; f.h = tk(name).h; return function(fn_at, f, w); }
            Ent v = e; v.name = name; v.h = name ? tk(name).h : 0; if (more) v.decl = p;
            const bool vals = isp(q, '(') && !inner && !td && name && w.parent < 0 && (isp(tk(q).match + 1, ';') || isp(tk(q).match + 1, ',')) && holds_values(q);
            if (isp(q, '(') && !inner && !td && !vals) {
                const u32 r = tk(q).match + 1; // T x(1) is a variable when it stands in a function; here it is a function
                (void)r; if (name && (isp(name - 1, COLONS) || (isp(name - 1, '~') && isp(name - 2, COLONS)))) { v.kind = E_OUTDEF; }
                if (v.kind == E_OUTDEF) { Where o = w; const u32 save = np; Ent x = v; u32 z = function(q, x, o); (void)save; return z; }
                if (!w.scope) return past(q, ';') + 1; if (isp(r, ARROW) && name == e.type) v.h = mix(h_guide, v.h); // deduction guide
                if (e.flags & F_FRIEND) v.scope = w.ns >= 0 ? en(w.ns).sub : GLOBAL;
                return function(q, v, w);
            }
            if (!name && !isp(q, ':')) { fail(q); return past(q, ';') + 1; }
            v.kind = td ? E_TYPEDEF : name && isp(name - 1, COLONS) ? E_OUTDEF : e.aux ? E_VARSPEC : E_VAR;
            if (vals) { v.init = q; q = skip(q); }
            while (isp(q, '[') || (td && isp(q, '('))) q = skip(q);
            if (isp(q, ':')) { v.bits = q + 1; while (tk(q).kind != T_EOF && !isp(q, ',') && !isp(q, ';') && !isp(q, '=')) q = skip(q); }
            if (isp(q, '=') || isp(q, '{')) {
                if (isp(q, '{')) v.flags |= F_BRACE;
                v.init = isp(q, '{') ? q : q + 1;
                while (tk(q).kind != T_EOF && !isp(q, ',') && !isp(q, ';')) { const u32 a = isp(q, '<') && isid(q - 1) ? angles(q) : 0; q = a ? a : skip(q); }
            }
            ent(v, w, v.h != 0);
            if (isp(q, ',')) { p = q + 1; more = true; continue; }
            if (!isp(q, ';')) { fail(q); return q + 1; }
            return q + 1;
        }
    }
    // Is token i the '[' of a lambda?
    NI bool lambda_at(u32 i) const {
        if (!isp(i, '[') || isp(i + 1, '[')) return false; const u32 q = i - 1, e = tk(i).match + 1; if (!isp(e, '(') && !isp(e, '{')) return false;
        if (tk(q).kind == T_STR || tk(q).kind == T_NUM || isp(q, ')') || isp(q, ']')) return false; return !isid(q) || isk(q, h_return) || isk(q, h_else) || isk(q, h_do);
    }
    NI bool in_code(u32 i) const { // does token i stand in the body of a function?
        const u32 e = tk(i).encl; if (!e || !isp(e, '{')) return false; u32 p = e - 1; if (tk(p).kind == T_STR) return false;
        if (isp(p, ')') || isp(p, ']') || isp(p, '}') || isp(p, '{') || isp(p, ';') || isp(p, ':') || isp(p, '&') || isp(p, ANDAND) || isp(p, '*') || isk(p, h_const) || isk(p, h_noexcept) || isk(p, h_override) || isk(p, h_else) || isk(p, h_do) || isk(p, H("mutable")) || isk(p, H("try"))) return true;
        if (isk(p, h_final) && (isp(p - 1, ')') || isk(p - 1, h_const) || isk(p - 1, h_noexcept) || isk(p - 1, h_override))) return true;
        for (const u32 o = tk(e).encl; p > o && !isp(p, ';') && !isp(p, '{') && !isp(p, '}'); p--) { if (isp(p, ARROW)) return true; if (isp(p, ')') || isp(p, ']')) p = tk(p).match; } return false; // `-> T {`, or the head of a class or namespace
    }
    // Is token i the first word of a class or enum that is defined inside a function?
    NI bool local_at(u32 i) const {
        if (!isk(i, h_struct) && !isk(i, h_class) && !isk(i, h_union) && !isk(i, h_enum)) return false; if (isk(i - 1, h_enum) || isp(i - 1, ARROW) || isp(i - 1, '<') || isp(i - 1, ',')) return false;
        u32 q = i + 1; if (isk(i, h_enum) && (isk(q, h_class) || isk(q, h_struct))) q++; if (isid(q)) q++; if (isk(q, h_final)) q++; return (isp(q, '{') || isp(q, ':')) && in_code(i);
    }
    NI void local(u32 i) { Ent c{}; Where w{ mix(h_local, i), -1, -1, 0, 0, -1 }; bool defined; if (isk(i, h_enum)) enumeration(i, c, w, defined); else { c.flags = F_LAMBDA; klass(i, c, w, defined); } if (!defined) fail(i); }
    NI void lambda(u32 i) { // records a class with one field, for what is captured, and operator()
        const u64 u = mix(h_lambda, i); Ent c{}; c.kind = E_CLASS; c.flags = F_LAMBDA; c.h = u; c.sub = mix(u, 1); c.name = c.body = i; Where w{ u, -1, -1, 0, 0, -1 }; const i32 id = (i32)ent(c, w);
        Where in{ c.sub, id, -1, 0, 0, -1 }; Ent v{}; v.kind = E_VAR; v.flags = F_LAMBDA; v.h = mix(u, 2); v.name = i; ent(v, in);
        Ent f{}; f.kind = E_FUNC; f.flags = F_LAMBDA | F_CONST; f.h = h_oper('('); f.name = i; u32 p = tk(i).match + 1; f.tp0 = nt;
        if (isp(p, '(')) {
            const u32 e = tk(p).match; for (u32 q = p + 1; q < e; q++) if (isk(q, h_auto)) { TPar t{}; t.h = mix(H("(auto)"), q); u32 r = q + 1; while (isp(r, '&') || isp(r, ANDAND) || isk(r, h_const)) r++; if (isp(r, DOTS)) t.pack = 1; if (!dry) { if (nt < D->cap_tpar) D->tpar[nt] = t; else full(C_TPAR); } nt++; f.ntp++; }
            if (f.ntp) f.flags |= F_TEMPLATE; p = params(p, f);
        }
        for (;; p++) { if (isk(p, H("mutable"))) f.flags &= ~(u32)F_CONST; else if (isk(p, h_noexcept)) { if (isp(p + 1, '(')) { f.bits = p + 2; p = tk(p + 1).match; } else f.flags |= F_NOEXCEPT; } else if (isk(p, h_constexpr) || isk(p, h_static)) continue; else break; }
        if (isp(p, ARROW)) { f.flags |= F_TRAILING; f.type = ++p; while (tk(p).kind != T_EOF && !isp(p, '{')) { const u32 a = isp(p, '<') ? angles(p) : 0; p = a ? a : skip(p); } }
        if (!isp(p, '{')) { fail(i); return; } f.body = p; ent(f, in);
    }
    // Can token i be the start of a declaration? Decided from the tokens around it, so all tokens can be tested at once.
    NI bool starts(u32 i) const {
        if (tk(i).kind == T_EOF || isp(i, ';') || isp(i, ',') || isp(i, ')') || isp(i, ']') || isp(i, '}') || isp(i, '(') || isp(i, '[') || isp(i, '{')) return false;
        const u32 e = tk(i).encl; if (i == e + 1 || i == 1) return true;
        if (isp(i - 1, ';')) return true;
        if (!isp(i - 1, '}')) return false;
        // After '}': not when it closed a class, an enum, an initializer, or a requires-expression.
        const u32 open = tk(i - 1).match;
        u32 q = open - 1;
        if (isk(q, h_requires)) return false;
        if (isp(q, ')')) { const u32 po = tk(q).match; if (po > 0 && isk(po - 1, h_requires)) return false; }
        if (isp(q, ')') || isk(q, h_const) || isk(q, h_noexcept) || isk(q, h_override)) return true;
        for (; q > e; q--) {
            if (isp(q, ')') || isp(q, ']')) { q = tk(q).match; continue; }
            if (isp(q, ';') || isp(q, '}')) return true;
            if (isp(q, '=')) { if (!isp(q - 1, '>') && !isid(q - 1)) continue; return false; }
            if ((isk(q, h_class) || isk(q, h_struct) || isk(q, h_union) || isk(q, h_enum)) && !isp(q - 1, '<') && !isp(q - 1, ',')) return false;
        }
        return true;
    }
};
