// Writes function trees as C. Every piece of the output (a type, a prototype, a function) is written by its own thread:
// once to count its length and to mark what else it needs, and once more, at its place in the output.
// Names in the output: C12 struct, t12 other type, f12 function, g12 variable, m12 field, b0 base, v3 local.
#pragma once
#include <unordered_set>
#include "sema.cuh"

struct Out { char* text; u32 *ref, *used, *tag, *depth, *info, *main_ent; };
// text: null while counting. ref: per instance; per type: used: must be defined, tag: is named, depth: comes after types of lower depth, info: typeid needs its name
enum PieceKind : u32 { P_TAG, P_TYPE, P_INFO, P_PROTO, P_BODY, P_START };

struct Print : Sema {
    Out O; u32 pos, cur; // cur: the instance that is being written
    HD void c(char x) { if (O.text) O.text[pos] = x; pos++; }
    NI void s(const char* x) { while (*x) c(*x++); }
    NI void num_(u64 v) { char b[20]; int n = 0; do b[n++] = (char)('0' + v % 10); while (v /= 10); while (n) c(b[--n]); }
    HD void id(char k, u32 n) { c(k); num_(n); }
    HD void src(u32 from, u32 n) { for (u32 i = 0; i < n; i++) c(D->src[from + i]); }
    HD void mark(u32* p, u32 i) { if (!O.text && !a_load(p + i)) a_cas(p + i, 0, 1); }

    // ------------------------------------------------------------ types
    NI void need(u32 t) { // t is used by value: its definition must come before
        for (;;) { const Type& x = ty(t); switch (x.k) {
            case K_CV: t = x.a; continue; case K_CLASS: mark(O.tag, t); mark(O.used, t); return; case K_ARR: case K_UARR: case K_FUNC: mark(O.used, t); return;
            case K_PTR: case K_LREF: case K_RREF: { t = nocv(x.a); if (ty(t).k == K_CLASS) { mark(O.tag, t); return; } continue; }
            default: return; } }
    }
    NI void type(u32 t) {
        need(t); u32 stars = 0; bool vol[8] = {}; for (;;) { const Type& x = ty(t); if (x.k == K_CV) { if ((x.n & 2) && stars < 8) vol[stars] = true; t = x.a; } else if (x.k == K_PTR || x.k == K_LREF || x.k == K_RREF) { stars++; t = x.a; } else break; }
        const Type& x = ty(t);
        switch (x.k) {
        case K_VOID: case K_NULLPTR: s("void"); break; case K_BOOL: s("_Bool"); break; case K_CHAR: s("char"); break; case K_SCHAR: s("signed char"); break; case K_UCHAR: case K_CHAR8: s("unsigned char"); break;
        case K_WCHAR: case K_CHAR16: case K_USHORT: s("unsigned short"); break; case K_SHORT: s("short"); break; case K_INT: s("int"); break; case K_CHAR32: case K_UINT: s("unsigned int"); break; case K_LONG: s("long"); break; case K_ULONG: s("unsigned long"); break;
        case K_LLONG: s("long long"); break; case K_ULLONG: s("unsigned long long"); break; case K_FLOAT: s("float"); break; case K_DOUBLE: case K_LDOUBLE: s("double"); break;
        case K_CLASS: tagname(t); break; case K_ENUM: type(underlying(t)); break; case K_ARR: case K_UARR: case K_FUNC: id('t', t); break;
        case K_MEMPTR: s(ty(x.a).k == K_FUNC ? "void*" : "int"); break;
        default: err(1, "a type that cannot be written yet"); }
        if (x.k == K_NULLPTR) c('*'); for (u32 i = stars;; i--) { if (i < 8 && vol[i]) s(" volatile"); if (!i) break; c('*'); }
    }
    HD void tagname(u32 t) { s(en((i32)ty(t).a).flags & F_UNION ? "union " : "struct "); id('C', t); }
    HD void param(u32 t) { type(t); if (!isref(t) && by_ptr(t)) c('*'); }
    NI void signature(u32 r, u32 self_, u32 list, u32 flags) { // (parameters) without names, as in a prototype
        bool any = false; auto sep = [&]() { if (any) s(", "); any = true; }; c('('); if (self_) { sep(); if (self_ == K_VOID) s("void*"); else { type(self_); c('*'); } }
        if (!isref(r) && sret_type(r)) { sep(); type(r); c('*'); }
        for (u32 i = 0; i < ln(list); i++) { sep(); param(li(list, i)); } if (flags & FF_ELLIPSIS) { if (any) s(", ..."); } else if (!any) s("void"); c(')');
    }
    HD void rtype_(u32 r) { if (!isref(r) && sret_type(r)) { type(r); c('*'); } else type(r); }
    NI u32 depth_of(u32 t) const { // a type that contains t comes after types of this depth
        for (;;) { const Type& x = ty(t); switch (x.k) { case K_CV: t = x.a; continue; case K_CLASS: case K_ARR: case K_UARR: case K_FUNC: return O.depth[t]; case K_PTR: case K_LREF: case K_RREF: t = nocv(x.a); if (ty(t).k == K_CLASS) return 0; continue; default: return 0; } }
    }
    template <class F> HD void parts(u32 t, F f) { // the types that a struct, array or function type is made of
        const Type x = ty(t); if (x.k == K_ARR || x.k == K_UARR) { f(x.a, 0, 0); return; } if (x.k == K_FUNC) { if (is_class(x.a)) mark(O.tag, nocv(x.a)); else f(x.a, 0, 0); for (u32 i = 0; i < ln(x.list); i++) { const u32 p = li(x.list, i); if (is_class(p)) mark(O.tag, nocv(p)); else f(p, 0, 0); } return; }
        const i32 d = def_of(t); if (d < 0) return; u32 b[8]; const u32 n = bases(t, b); u32 o[8]; layout(b, n, o); for (u32 i = 0; i < n; i++) if (!is_empty(b[o[i]])) f(b[o[i]], 1, o[i]); for (i32 m = next_field(en(d).child); m >= 0; m = next_field(en(m).sib)) { const u32 ft = var_type(field_name(m, t)); if (!ft) return; f(ft, 2, (u32)m); }
    }
    NI void expand(u32 t) { a_store(O.used + t, 2); parts(t, [&](u32 p, u32, u32) { need(p); }); }
    NI bool deeper(u32 t) { u32 d = 0; parts(t, [&](u32 p, u32, u32) { const u32 k = depth_of(p); if (k > d) d = k; }); if (d + 1 <= O.depth[t]) return false; O.depth[t] = d + 1; return true; }
    NI void emit_members(u32 t, u32 d, bool& any) {
        for (i32 m = next_field(en(d).child); m >= 0 && !bad; m = next_field(en(m).sib)) {
            const Ent& x = en(m); const u32 ft = var_type(field_name(m, t)); if (!ft) return;
            const u32 reqm = win_req_align((u32)m, t, x.name); if (bad) return;
            any = true;
            if (reqm) { s("_Alignas("); num_(reqm); s(") "); }
            type(ft); c(' ');
            if (x.bits) { const u32 w = bit_width(m, t); if (w) id('m', m); s(" : "); num_(w); } else id('m', m);
            s("; ");
        }
    }
    // ------------------------------------------------------------ MSVC RTTI for classes defined in this file
    NI void rtti_m_class(u32 t) { Names m{}; const Type o = ty(nocv(t)); m_class((i32)o.a, o.own, o.list, nocv(t), m); }
    NI void rtti_m_type(u32 t) { Names m{}; m_type(nocv(t), m); }
    NI void rtti_sym_bcd(u32 t) { s("??_R1A@?0A@EA@"); rtti_m_class(t); s("8"); }
    NI void rtti_sym_bca(u32 t) { s("??_R2"); rtti_m_class(t); s("8"); }
    NI void rtti_sym_chd(u32 t) { s("??_R3"); rtti_m_class(t); s("8"); }
    NI void rtti_sym_col(u32 t) { s("??_R4"); rtti_m_class(t); s("6B@"); }
    NI void rtti_sym_td(u32 t) { s("??_R0?A"); rtti_m_type(t); s("@8"); }
    NI void rtti_collect_bases(u32 t, u32* out, u32& n) {
        u32 b[8]; u8 vf[8]; const u32 nb = vb_bases_v(nocv(t), b, vf);
        for (u32 i = 0; i < nb; i++) {
            const u32 c = nocv(b[i]); if (!poly(c)) continue;
            const Type o = ty(c); if (!m_ok_cls((i32)o.a, o.own, o.list)) continue;
            bool seen = false; for (u32 k = 0; k < n; k++) if (out[k] == c) seen = true;
            if (!seen && n < 64) out[n++] = c;
            rtti_collect_bases(c, out, n);
        }
    }
    NI void rtti_emit(u32 t) {
        const u32 cl = nocv(t); if (t != cl) return; const i32 d = def_of(cl);
        if (d < 0 || !poly(cl) || !O.main_ent || !O.main_ent[d]) return;
        { const Type o = ty(cl); if (!m_ok_cls((i32)o.a, o.own, o.list)) return; }
        u32 bl[64]; u32 nb = 0; rtti_collect_bases(cl, bl, nb);
        // forward declarations for the COMDAT symbols of this class
        s("extern struct __gpu2exe_rtti_bcd __rtti_bcd_"); num_(cl); c(' '); s("__asm__(\""); rtti_sym_bcd(cl); s("\");\n");
        s("extern struct __gpu2exe_rtti_chd __rtti_chd_"); num_(cl); c(' '); s("__asm__(\""); rtti_sym_chd(cl); s("\");\n");
        s("extern struct __gpu2exe_rtti_col __rtti_col_"); num_(cl); c(' '); s("__asm__(\""); rtti_sym_col(cl); s("\");\n");
        s("extern unsigned int __rtti_bca_"); num_(cl); s("[] __asm__(\""); rtti_sym_bca(cl); s("\");\n");
        for (u32 k = 0; k < nb; k++) {
            s("extern char __rtti_base_"); num_(cl); c('_'); num_(k); s("[] __asm__(\""); rtti_sym_bcd(bl[k]); s("\");\n");
        }
        // type descriptor
        s("struct __gpu2exe_rtti_td __rtti_td_"); num_(cl); c(' '); s("__asm__(\""); rtti_sym_td(cl); s("\") __attribute__((weak, section(\".data$rs\"))) = { &__gpu2exe_ti_vft, 0, \".?A");
        rtti_m_type(cl);
        s("\" };\n");
        // base class descriptor (self)
        s("struct __gpu2exe_rtti_bcd __rtti_bcd_"); num_(cl); c(' '); s("__asm__(\""); rtti_sym_bcd(cl); s("\") __attribute__((weak, section(\".rdata$r\"))) = { (unsigned int)(unsigned long long)&__rtti_td_");
        num_(cl); s(", "); num_(nb); s("u, 0u, 0xffffffffu, 0u, 0x40u, (unsigned int)(unsigned long long)&__rtti_chd_"); num_(cl); s(" };\n");
        // class hierarchy descriptor
        s("struct __gpu2exe_rtti_chd __rtti_chd_"); num_(cl); c(' '); s("__asm__(\""); rtti_sym_chd(cl); s("\") __attribute__((weak, section(\".rdata$r\"))) = { 0u, 0u, "); num_(nb + 1); s("u, (unsigned int)(unsigned long long)&__rtti_bca_"); num_(cl); s(" };\n");
        // base class array: self, bases, terminator
        s("unsigned int __rtti_bca_"); num_(cl); c('['); num_(nb + 2); s("] __asm__(\""); rtti_sym_bca(cl); s("\") __attribute__((weak, section(\".rdata$r\"))) = { (unsigned int)(unsigned long long)&__rtti_bcd_"); num_(cl);
        for (u32 k = 0; k < nb; k++) { s(", (unsigned int)(unsigned long long)&__rtti_base_"); num_(cl); c('_'); num_(k); }
        s(", 0u };\n");
        // complete object locator
        s("struct __gpu2exe_rtti_col __rtti_col_"); num_(cl); c(' '); s("__asm__(\""); rtti_sym_col(cl); s("\") __attribute__((weak, section(\".rdata$r\"))) = { 1u, 0u, 0u, (unsigned int)(unsigned long long)&__rtti_td_");
        num_(cl); s(", (unsigned int)(unsigned long long)&__rtti_chd_"); num_(cl); s(", (unsigned int)(unsigned long long)&__rtti_col_"); num_(cl); s(" };\n");
    }
    NI void define_type(u32 t) {
        const Type x = ty(t); if (x.k == K_ARR || x.k == K_UARR) { s("typedef "); type(x.a); c(' '); id('t', t); c('['); if (x.k == K_ARR) num_(x.n); s("];\n"); return; }
        if (x.k == K_FUNC) { s("typedef "); rtype_(x.a); c(' '); id('t', t); signature(x.a, 0, x.list, x.n); s(";\n"); return; }
        const i32 d = def_of(t); if (d < 0) return;
        const u32 pk = win_pack_of(d); const u32 req = win_req_align((u32)d, t, en(d).name ? en(d).name : 1); if (bad) return;
        u32 b[8]; u8 vf[8]; const u32 n = vb_bases_v(nocv(t), b, vf);
        bool pb = false; for (u32 i = 0; i < n; i++) pb |= poly(b[i]);
        if (pk && pk < 8) { s("#pragma pack(push, "); num_(pk); s(")\n"); }
        if (!has_vbases(t)) {
            s(en(d).flags & F_UNION ? "union " : "struct "); if (req) { s("_Alignas("); num_(req); s(") "); } id('C', t); s(" { "); bool any = false; if (poly(t) && !pb) { s("void** vp; "); any = true; }
            parts(t, [&](u32 p, u32 what, u32 k) {
                any = true; if (what == 1) { type(p); c(' '); id('b', k); s("; "); return; } const Ent& m = en((i32)k);
                const u32 reqm = win_req_align((u32)k, t, m.name); if (bad) return;
                if (reqm) { s("_Alignas("); num_(reqm); s(") "); } type(p); c(' ');
                if (m.bits) { const u32 w = bit_width((i32)k, t); if (w) id('m', k); s(" : "); num_(w); } else id('m', k); s("; "); });
            if (!any) s("char e; "); s("};\n"); if (pk && pk < 8) s("#pragma pack(pop)\n");
            rtti_emit(t);
            return;
        }
        u32 o[8]; vb_layout_nv(b, n, vf, o); u32 nv = 0; for (u32 i = 0; i < n; i++) if (!vf[i]) nv++;
        const bool own_vb = vb_own_vbptr(t);
        u32 vball[16]; const u32 nvball = vb_virtual_bases(t, vball);
        u64 voff[16] = {}; u32 vbal = 1, vbal2 = 1; u64 ownoff = 0; u32 rawend = 0;
        const u32 nsz = vb_layout_class(t, 1, false, vbal, nullptr, nullptr, &ownoff, &rawend);
        (void)nsz;
        (void)vb_layout_class(t, 1, true, vbal2, nullptr, voff, nullptr);
        auto emit_struct = [&](char kind, bool complete) {
            s("struct "); id(kind, t); s(" { "); bool any = false;
            if (vb_need_vfptr(t)) { s("void** vp; "); any = true; }
            for (u32 j = 0; j < nv; j++) {
                const u32 bi = o[j]; any = true;
                if (has_vbases(b[bi])) { s("struct "); id('P', b[bi]); } else type(b[bi]);
                c(' '); id('b', bi); s("; ");
            }
            if (own_vb) { s("void** vbp; "); any = true; }
            emit_members(t, d, any);
            if (complete) {
                u64 cur = rawend;
                for (u32 k = 0; k < nvball; k++) {
                    const u32 V = nocv(vball[k]); if (is_empty(V)) continue;
                    u32 a = 1; const u32 z = sizeof_type(V, 1, a, has_vbases(V) ? false : true);
                    if (voff[k] > cur) { s("char p"); num_(k); c('['); num_(voff[k] - cur); s("]; "); any = true; }
                    any = true; if (has_vbases(V)) { s("struct "); id('P', V); } else type(V); s(" vb"); num_(k); s("; ");
                    cur = voff[k] + z;
                }
            }
            if (!any) s("char e; "); s("};\n");
        };
        emit_struct('P', false);
        emit_struct('C', true);
        if (pk && pk < 8) s("#pragma pack(pop)\n");
        VbSlot slots[32]; u32 ns = 0; vb_collect_slots(nocv(t), slots, ns, 1);
        for (u32 k = 0; k < ns; k++) {
            int ent[32]; u32 ne = 0; vb_table_entries(nocv(t), slots[k].owner, slots[k].slot, ent, ne, 1);
            s("static int vt_"); num_(t); c('_'); num_(slots[k].slot); s("[] = { ");
            for (u32 q = 0; q < ne; q++) { if (q) s(", "); if (ent[q] < 0) c('-'); num_(ent[q] < 0 ? (u64)(-(i64)ent[q]) : (u64)ent[q]); }
            s(" };\n");
        }
        rtti_emit(t);
    }

    // ------------------------------------------------------------ expressions
    NI void oper(u32 o) { for (; o; o >>= 8) c((char)(o & 255)); }
    HD i64 value_of(const Node& x) const { return (i64)((u64)x.a | (u64)x.b << 32); }
    NI void integer(u32 t, i64 v) {
        const u32 k = ty(nocv(t)).k; if (k == K_PTR || k == K_NULLPTR) { s("(("); type(t); c(')'); num_((u64)v); s("ULL)"); return; } if (is_float(t)) { s(k == K_FLOAT ? "0.0f" : "0.0"); return; }
        const u32 u = k == K_ENUM ? underlying(t) : nocv(t); const bool us = u == K_UINT || u == K_ULONG || u == K_ULLONG || u == K_CHAR32; const char* end = u == K_ULLONG ? "ULL" : u == K_LLONG ? "LL" : u == K_ULONG ? "UL" : u == K_LONG ? "L" : us ? "U" : "";
        if (us || v >= 0) { num_((u64)v); s(end); return; } const bool low_ = u == K_LLONG ? v == INT64_MIN : v == -2147483647LL - 1; s("(-"); num_(low_ ? 0 - (u64)(v + 1) : 0 - (u64)v); s(end); if (low_) s("-1"); c(')');
    }
    NI void u32_string(u32 p, u32 n) { // char32_t literals are not known to gpu2exe C: emit an array compound literal
        s("((unsigned int[]){"); bool first = true;
        auto sep = [&]() { if (!first) c(','); first = false; };
        for (u32 i = 0; i < n; i++, p++) {
            const Tok& t = tk(p); const char* x = D->src + t.off; u32 len = t.len, k = 0;
            while (k < len && x[k] != '"') k++; if (k >= len) continue; k++;
            while (k < len && x[k] != '"') {
                u32 ch = (u8)x[k++], v = ch;
                if (ch == '\\' && k < len) {
                    const char e = x[k++];
                    switch (e) {
                    case 'n': v = '\n'; break; case 't': v = '\t'; break; case 'r': v = '\r'; break; case 'a': v = '\a'; break;
                    case 'b': v = '\b'; break; case 'f': v = '\f'; break; case 'v': v = '\v'; break;
                    case '\\': case '\'': case '"': case '?': v = (u8)e; break;
                    case 'x': { v = 0; for (int q = 0; q < 2 && k < len; q++) { const char h = x[k]; int d = h >= '0' && h <= '9' ? h - '0' : (h | 32) >= 'a' && (h | 32) <= 'f' ? (h | 32) - 'a' + 10 : -1; if (d < 0) break; v = v * 16 + (u32)d; k++; } break; }
                    case 'u': case 'U': { const int want = e == 'u' ? 4 : 8; v = 0; for (int q = 0; q < want && k < len; q++) { const char h = x[k]; int d = h >= '0' && h <= '9' ? h - '0' : (h | 32) >= 'a' && (h | 32) <= 'f' ? (h | 32) - 'a' + 10 : -1; if (d < 0) break; v = v * 16 + (u32)d; k++; } break; }
                    default: if (e >= '0' && e <= '7') { v = (u32)(e - '0'); for (int q = 0; q < 2 && k < len && x[k] >= '0' && x[k] <= '7'; q++) v = v * 8 + (u32)(x[k++] - '0'); } else v = (u8)e; break;
                    }
                } else if (ch >= 0x80) {
                    const int extra = ch >= 0xF0 ? 3 : ch >= 0xE0 ? 2 : ch >= 0xC0 ? 1 : 0;
                    v = ch & (0x3F >> extra);
                    for (int q = 0; q < extra && k < len; q++) v = (v << 6) | ((u8)x[k++] & 0x3F);
                }
                sep(); num_(v);
            }
        }
        sep(); num_(0); s("})");
    }
    NI void string(u32 p, u32 n) { // neighbouring strings are one string
        if (!p) { s("\"\""); return; }
        { const Tok& t = tk(p); const char* x = D->src + t.off; u32 k = 0; while (k < t.len && x[k] != '"') k++; if (k == 1 && x[0] == 'U') { u32_string(p, n); return; } }
        for (u32 i = 0; i < n; i++, p++) {
            const Tok& t = tk(p); if (i) c(' '); const char* x = D->src + t.off; u32 k = 0; while (x[k] != '"') { if (x[k] == 'u' && x[k + 1] == '"') { c('L'); k++; continue; } if (x[k] != 'R' && x[k] != '8' && !(x[k] == 'u' && x[k + 1] == '8')) c(x[k]); k++; } const bool raw = k && x[k - 1] == 'R';
            if (!raw) { src(t.off + k, t.len - k); continue; } u32 a = k + 1, z = t.len - 1; while (x[a] != '(') a++, z--; a++; z--; c('"'); // R"d(...)d"
            for (; a < z; a++) { const u8 y = (u8)x[a]; if (y == '\r') continue; if (y == '"' || y == '\\' || y < 32 || y == '?') { c('\\'); c((char)('0' + (y >> 6))); c((char)('0' + (y >> 3 & 7))); c((char)('0' + (y & 7))); } else c((char)y); } c('"');
        }
    }
    HD void list_(u32 n) { for (; n; n = nd(n).next) { expr_(n); if (nd(n).next) s(", "); } }
    HD void fname(u32 i) { mark(O.ref, i); const Inst& I = D->inst[i]; if (I.args < SPECIAL && en(I.ent).h == h_main && en(I.ent).scope == GLOBAL) s("main"); else if (helper(I)) src(tk(en(I.ent).name).off, tk(en(I.ent).name).len); else id('f', i); }
    HD void target(u32 n) { if (nd(n).op == X_DEREF) expr_(nd(n).a); else { c('&'); expr_(n); } } // the address of n
    NI void library(u32 w) { const char* n[] = { "malloc", "free", "memcpy", "memset", "strlen", "gx_wcslen", "memcmp", "memchr", "gx_wmemchr", "gx_wmemcmp", "gx_inf", "gx_inff", "gx_nan", "gx_nanf", "gx_nans", "gx_nansf" }; s(n[w]); } // gx_: see helpers() in main.cuh
    // Functions that Microsoft's compiler replaces by an instruction. helpers() in main.cuh has them as C, under their own names.
    NI bool helper(const Inst& I) const {
        if (I.root || I.args || I.cls || (I.ent & EMIT)) return false; const Ent& x = en(I.ent); if (x.kind != E_FUNC || !(x.flags & F_EXTC)) return false; const char* a[] = { "_Interlocked", "__iso_volatile_", "_BitScan", "_ReadWriteBarrier", "_byteswap_" }; const char* p = D->src + tk(x.name).off;
        for (const char* q : a) { u32 i = 0; while (q[i] && q[i] == p[i]) i++; if (!q[i]) return true; } return false;
    }
#ifndef __CUDA_ARCH__
    static std::unordered_set<u32>& once_() { static thread_local std::unordered_set<u32> s; return s; } // a check in the CPU version: an expression with an effect must not be written twice in one function
    void twice(u32 n) { const Node& x = nd(n); if ((x.op == X_ASSIGN || x.op == X_POST || x.op == X_CALL || (x.op == X_UN && (x.c == P2('+', '+') || x.c == P2('-', '-')))) && !once_().insert(n).second) err(1, "mistake in the compiler: an expression would run twice"); }
#endif
    NI void expr_(u32 n) {
        if (low()) { err(1, "nested too deeply"); return; } if (!n) { c('0'); return; } const Node& x = nd(n);
#ifndef __CUDA_ARCH__
        twice(n);
#endif
        if (x.t && !O.text) need(x.t);
        switch (x.op) {
        case X_ICE: c('0'); return;
        case X_TYPEID: mark(O.info, x.a); s("(("); type(x.t); s(")&r"); num_(x.a); c(')'); return;
        case X_UUIDOF: { u8 g[16]; if (!win_guid_bytes(D->src + x.a, g)) { err(1, "mistake in the compiler: a bad uuid"); return; }
            s("(("); type(x.t); s("){ "); num_((u64)((u32)g[0] | (u32)g[1] << 8 | (u32)g[2] << 16 | (u32)g[3] << 24)); s("UL, "); num_((u64)((u32)g[4] | (u32)g[5] << 8)); s(", "); num_((u64)((u32)g[6] | (u32)g[7] << 8)); s(", { ");
            for (u32 i = 0; i < 8; i++) { if (i) s(", "); num_(g[8 + i]); } s(" } })"); return; }
        case X_INT: integer(x.t, value_of(x)); return;
        case X_TOK: { const Tok& t = tk(x.a); for (u32 i = 0; i < t.len; i++) if (D->src[t.off + i] != '\'') c(D->src[t.off + i]); return; }
        case X_STR: string(x.a, x.b); return;
        case X_LOCAL: vname(x.b ? 'o' : 'v', x.a); return;
        case X_GLOBAL: mark(O.ref, x.a); id('g', x.a); return;
        case X_FN: fname(x.a); return;
        case X_SELF: s("self"); return;
        case X_UN: c('('); oper(x.c); c(' '); expr_(x.a); c(')'); return;
        case X_POST: c('('); expr_(x.a); oper(x.c); c(')'); return;
        case X_BIN: if (x.c == '-' && nd(x.a).t && nd(x.b).t && is_ptr(nd(x.a).t) && is_ptr(nd(x.b).t)) {
                u32 al = 1; const u32 esz = sizeof_type(ty(decay(nd(x.a).t)).a, 1, al);
                if (bad) return;
                if (esz > 1) {
                    const u32 cp = mk(K_PTR, K_CHAR);
                    s("((("); type(cp); c(')'); c('('); expr_(x.a); s(") - ("); type(cp); c(')'); c('('); expr_(x.b); s(")) / "); num_(esz); c(')');
                    return;
                }
            }
            // fall through
        case X_ASSIGN: c('('); expr_(x.a); c(' '); oper(x.c); c(' '); expr_(x.b); c(')'); return;
        case X_COND: c('('); expr_(x.a); s(" ? "); expr_(x.b); s(" : "); expr_(x.c); c(')'); return;
        case X_COMMA: c('('); expr_(x.a); s(", "); expr_(x.b); c(')'); return;
        case X_CALL:
            if (x.a) expr_(x.a); else library(x.c - 1); c('('); list_(x.b); c(')'); return;
        case X_FIELD: expr_(x.a); s(".m"); num_(x.b); return;
        case X_BASE: if (x.c) { s("(*("); type(nocv(x.t)); s("*)"); target(x.a); c(')'); } else if (has_vbases(x.t)) { s("(*( "); type(nocv(x.t)); s("*)&("); expr_(x.a); s(").b"); num_(x.b); s(")"); } else { expr_(x.a); s(".b"); num_(x.b); } return;
        case X_VBASE: s("(*( "); type(nocv(x.t)); s("*)vb_("); target(x.a); c(','); num_(x.c); c(','); num_(x.b); s("))"); return;
        case X_VBGLOBAL: s(x.a ? "__vb_dbusy_" : "__vb_cbusy_"); return;
        case X_VBSET: s("(*(void***)((char*)self + "); num_(x.a); s(") = (void**)vt_"); num_(x.t); c('_'); num_(x.a); c(')'); return;
        case X_DEREF: if (nd(x.a).op == X_ADDR) { expr_(nd(x.a).a); return; } s("(*"); expr_(x.a); c(')'); return;
        case X_ADDR: if (nd(x.a).op == X_DEREF) { expr_(nd(x.a).a); return; } s("(&"); expr_(x.a); c(')'); return;
        case X_CAST: if (!x.t) { expr_(x.a); return; } if (nocv(x.t) == K_BOOL) { s("(("); expr_(x.a); s(") != 0)"); return; } s("(("); type(x.t); c(')'); expr_(x.a); c(')'); return;
        case X_ZERO: s("memset("); target(x.a); s(", 0, sizeof("); type(nocv(x.t)); s("))"); return;
        case X_COPYSTR: { const Type& A = ty(nocv(x.t)); const u32 have = ty(nocv(nd(x.b).t)).n; s("(memset("); target(x.a); s(", 0, sizeof("); type(nocv(x.t)); s(")), memcpy("); target(x.a); s(", "); expr_(x.b); s(", "); num_((u64)(have < A.n ? have : A.n) * bits_of(ty(nocv(A.a)).k)); s("))"); return; }
        case X_HOLE: if (!x.a) err(1, "internal error: a value without a place"); else expr_(x.a); return;
        case X_VPTR: s("(*(void***)"); target(x.a); c(')'); return;
        case X_VTABLE: mark(O.ref, x.a); if (vtable_has_col(D->inst[x.a])) { c('('); id('g', x.a); s(" + 1)"); } else id('g', x.a); return;
        case X_SLOT: s("(("); rtype_(x.t); s("(*)"); signature(x.t, K_VOID, x.c, 0); s(")(*(void***)"); target(x.a); s(")["); num_(x.b); s("])"); return;
        }
        err(1, "internal error: this expression cannot be written");
    }

    // ------------------------------------------------------------ statements and functions
    HD void vname(char k, u32 l) { if (nd(l).c & LF_STATIC) { c('s'); num_(cur); c('_'); } id(k, nd(l).d); } // static variables stand outside the function, for the code that destroys them
    NI void stmts(u32 n) {
        for (; n && !bad; n = nd(n).next) {
            if (low()) { err(1, "nested too deeply"); return; } const Node& x = nd(n);
            switch (x.op) {
            case S_EXPR: if (x.a) { expr_(x.a); s(";\n"); } break;
            case S_IF: s("if ("); expr_(x.a); s(") {\n"); stmts(x.b); c('}'); if (x.c) { s(" else {\n"); stmts(x.c); c('}'); } c('\n'); break;
            case S_WHILE: s("while ("); expr_(x.a); s(") {\n"); stmts(x.b); s("}\n"); break;
            case S_DO: s("do {\n"); stmts(x.b); s("} while ("); expr_(x.a); s(");\n"); break;
            case S_FOR: s("for (; "); if (x.b) expr_(x.b); s("; "); if (x.c) expr_(x.c); s(") {\n"); stmts(x.d); s("}\n"); break;
            case S_RET: s("return"); if (x.a) { c(' '); expr_(x.a); } else if (cur && D->inst[cur].args < SPECIAL && (en(D->inst[cur].ent).flags & F_CTOR)) s(" self"); s(";\n"); break;
            case S_BREAK: s("break;\n"); break; case S_CONT: s("continue;\n"); break;
            case S_BLOCK: s("{\n"); stmts(x.a); s("}\n"); break;
            case S_SWITCH: s("switch ("); expr_(x.a); s(") {\n"); stmts(x.b); s("}\n"); break;
            case S_CASE: s("case "); expr_(x.a); s(":;\n"); break; case S_DEFAULT: s("default:;\n"); break;
            case S_LABEL: s("L"); num_(x.a); s(":;\n"); break;
            case S_GOTO: s("goto L"); num_(x.c); s(";\n"); break;
            case S_ONCE: s("if (!"); vname('o', x.a); s(") { "); vname('o', x.a); s(" = 1;\n"); stmts(x.b); if (nd(x.a).c & LF_DTOR) { s("atexit("); vname('d', x.a); s(");\n"); } s("}\n"); break;
            default: err(1, "internal error: this statement cannot be written"); return;
            }
        }
    }
    NI void var_decl(u32 l) { const Node& v = nd(l); type(v.t); if ((v.c & LF_BYPTR) && !isref(v.t)) c('*'); c(' '); vname('v', l); }
    NI void locals_(u32 l) {
        for (; l; l = nd(l).e) { const u32 f = nd(l).c; if (f & (LF_PARAM | LF_STATIC)) continue; var_decl(l); s(";\n"); if (f & LF_MAYBE) { s("char "); id('o', nd(l).d); s(" = 0;\n"); } }
    }
    NI void statics(u32 l) { for (; l; l = nd(l).e) if (nd(l).c & LF_STATIC) { s("static "); var_decl(l); s("; static char "); vname('o', l); s(";\n"); if (nd(l).c & LF_DTOR) { s("static void "); vname('d', l); s("(void);\n"); } } }
    NI void static_ends(u32 l) { for (; l; l = nd(l).e) if ((nd(l).c & (LF_STATIC | LF_DTOR)) == (LF_STATIC | LF_DTOR)) { s("static void "); vname('d', l); s("(void) {\n"); stmts(nd(l).next); s("}\n"); } }
    HD bool is_var(const Inst& I) const { return !I.args || I.args < SPECIAL ? (I.ent & EMIT) != 0 : false; }
    HD bool is_vtable(const Inst& I) const { return I.args >= SPECIAL && (I.args & 15) == SP_VTABLE; }
    HD bool main_class(u32 t) { t = nocv(t); const i32 d = def_of(t); if (d < 0 || !O.main_ent || !O.main_ent[d] || !poly(t)) return false; const Type o = ty(t); return m_ok_cls((i32)o.a, o.own, o.list); }
    HD bool vtable_has_col(const Inst& I) { return is_vtable(I) && I.cls && main_class(I.cls); }
    HD bool ctor_fn(const Inst& I) const { return I.args < SPECIAL && (en(I.ent).flags & F_CTOR) != 0; }
    HD u32 self_of(const Inst& I) const { if (I.args >= SPECIAL) return (I.args & 15) == SP_STATIC ? 0 : I.cls; return I.cls && !(en(I.ent).flags & (F_STATIC | F_FRIEND)) ? I.cls : 0; }
    HD bool is_main(const Inst& I) const { return I.args < SPECIAL && !(I.ent & EMIT) && en(I.ent).h == h_main && en(I.ent).scope == GLOBAL; }
    HD bool lib_mode() const { return find(GLOBAL, h_main) < 0; }
    HD bool internal_scope(const Ent& x) const {
        if (x.flags & F_ANON) return true;
        for (i32 ns = x.ns; ns >= 0; ns = en(ns).ns) if (en(ns).flags & F_ANON) return true;
        for (i32 p = x.parent; p >= 0; p = en(p).parent) { if (en(p).flags & F_ANON) return true; for (i32 ns = en(p).ns; ns >= 0; ns = en(ns).ns) if (en(ns).flags & F_ANON) return true; }
        return false;
    }
    HD bool weak_def(const Inst& I) const {
        if (I.args >= SPECIAL) return false;
        const Ent& x = en(I.ent & ~(i32)(EMIT | RESULT | PICK));
        if (x.flags & (F_INLINE | F_CONSTEXPR | F_TEMPLATE)) return true;
        if (x.parent >= 0 && x.kind == E_FUNC) return true;
        if (I.cls) { const Type& ct = ty(I.cls); if (ct.list || (ct.own && ty(nocv(ct.own)).list)) return true; }
        return I.args != 0;
    }
    HD bool export_fn(const Inst& I) const {
        if (!lib_mode() || I.args >= SPECIAL || ((u32)I.ent & (u32)EMIT)) return false;
        const Ent& x = en(I.ent & ~(i32)(EMIT | RESULT | PICK));
        if (x.kind != E_FUNC || helper(I) || internal_scope(x)) return false;
        if ((x.flags & F_TEMPLATE) && !I.args) return false;
        const bool member = x.parent >= 0;
        if (!member && (x.flags & F_STATIC)) return false;
        if (!m_ok_symbol(x, I.cls, I.args, I.ret, I.sig, 0)) return false;
        return true;
    }
    HD bool export_var(const Inst& I) const {
        if (!lib_mode() || I.args >= SPECIAL || I.args || !((u32)I.ent & (u32)EMIT) || I.params == 2) return false;
        const Ent& x = en(I.ent & ~(i32)(EMIT | RESULT | PICK));
        if (x.kind != E_VAR || internal_scope(x) || (x.flags & F_TEMPLATE)) return false;
        if ((x.flags & F_CONSTEXPR) && I.params == 3 && (I.root || I.fini)) return false; // writable per-TU copy; never let an MSVC constexpr .rdata COMDAT win
        const bool member = x.parent >= 0;
        if (!member && (x.flags & F_STATIC)) return false;
        if (!m_ok_symbol(x, I.cls, I.args, 0, 0, I.sig)) return false;
        return true;
    }
#include "mangle.cuh"
    NI void extern_name(const Ent& x, const Inst& I, bool imp = false) { // what a function or variable that is defined elsewhere is called there
        const u64 nw = h_oper(h_new), dl = h_oper(h_delete);
        if ((x.h == nw || x.h == h_oper(mix(h_new, '['))) && x.npar == 1) { s(" __asm__(\"malloc\")"); return; }
        if ((x.h == dl || x.h == h_oper(mix(h_delete, '['))) && x.npar == 1) { s(" __asm__(\"free\")"); return; }
        if (!(x.flags & F_EXTC) && !m_ok_symbol(x, I.cls, I.args, I.ret, I.sig, x.kind == E_VAR ? I.sig : 0)) return;
        s(" __asm__(\""); if (imp) s("__imp_"); if (x.flags & F_EXTC) src(tk(x.name).off, tk(x.name).len); else m_symbol(x, I.cls, I.args, I.ret, I.sig, x.kind == E_VAR ? I.sig : 0, x.name); s("\")");
    }
    // The name of a type as Microsoft's typeid(T).name() gives it.
    NI void words(const Tok& t) { src(t.off, t.len); }
    NI void path(i32 e, u32 own) { const Ent& x = en(e); if (own) { class_name(own, false); s("::"); } else if (x.ns >= 0 && x.parent < 0) { path_ns(x.ns); } else if (x.parent >= 0) { path(x.parent, 0); s("::"); } if ((x.flags & F_LAMBDA) && !x.type) { s("<lambda_"); num_((u32)e); c('>'); } else words(tk(x.name)); }
    NI void path_ns(i32 n) { const Ent& x = en(n); if (x.ns >= 0) path_ns(x.ns); words(tk(x.name)); s("::"); }
    NI void class_name(u32 t, bool key) {
        const Type x = ty(t); const Ent& e = en((i32)x.a); if (key) s(x.k == K_ENUM ? "enum " : (e.flags & F_UNION) ? "union " : (e.flags & F_LAMBDA) || isk(e.type, h_class) ? "class " : "struct "); path((i32)x.a, x.own); if (x.k != K_CLASS || !x.list || (e.flags & F_LAMBDA)) return; c('<'); bool any = false; type_list(x.list, any); if (D_last == '>') c(' '); c('>');
    }
    char D_last;
    NI void type_list(u32 l, bool& any) { for (u32 i = 0; i < ln(l); i++) { const u32 t = li(l, i); if (ty(t).k == K_PACK) { type_list(ty(t).list, any); continue; } if (any) c(','); any = true; type_name(t); } }
    NI void params_(const Type& f) { bool any = false; if (ln(f.list)) type_list(f.list, any); else if (!(f.n & FF_ELLIPSIS)) s("void"); if (f.n & FF_ELLIPSIS) s(any ? ",..." : "..."); c(')'); }
    NI void type_name(u32 t) {
        if (low()) { err(1, "nested too deeply"); return; } const Type x = ty(t); D_last = 0;
        switch (x.k) {
        case K_VOID: s("void"); return; case K_BOOL: s("bool"); return; case K_CHAR: s("char"); return; case K_SCHAR: s("signed char"); return; case K_UCHAR: s("unsigned char"); return; case K_CHAR8: s("char8_t"); return; case K_WCHAR: s("wchar_t"); return; case K_CHAR16: s("char16_t"); return; case K_CHAR32: s("char32_t"); return;
        case K_SHORT: s("short"); return; case K_USHORT: s("unsigned short"); return; case K_INT: s("int"); return; case K_UINT: s("unsigned int"); return; case K_LONG: s("long"); return; case K_ULONG: s("unsigned long"); return; case K_LLONG: s("__int64"); return; case K_ULLONG: s("unsigned __int64"); return;
        case K_FLOAT: s("float"); return; case K_DOUBLE: s("double"); return; case K_LDOUBLE: s("long double"); return; case K_NULLPTR: s("std::nullptr_t"); return;
        case K_CV: type_name(x.a); if (x.n & 1) s(" const"); if (x.n & 2) s(" volatile"); return;
        case K_PTR: case K_LREF: case K_RREF: if (x.k == K_PTR && ty(nocv(x.a)).k == K_FUNC) { const Type f = ty(nocv(x.a)); type_name(f.a); s(" (__cdecl*)("); params_(f); if (f.n & FF_NOEXCEPT) s(" noexcept"); D_last = 0; return; } if (ty(nocv(x.a)).k == K_FUNC || is_arr(x.a)) break; type_name(x.a); s(x.k == K_PTR ? " * __ptr64" : x.k == K_LREF ? " & __ptr64" : " && __ptr64"); return;
        case K_MEMPTR: { // int (__cdecl C::*)(int)const __ptr64, int C::* __ptr64
            const Type f = ty(x.a); if (f.k != K_FUNC) { type_name(x.a); c(' '); class_name(x.own, false); s("::* __ptr64"); D_last = 0; return; }
            type_name(f.a); s(" (__cdecl "); class_name(x.own, false); s("::*)("); params_(f); if (f.n & FF_CONST) s("const"); if (f.n & FF_VOLATILE) s(f.n & FF_CONST ? " volatile" : "volatile"); s(" __ptr64"); if (f.n & FF_LREF) c('&'); if (f.n & FF_RREF) s("&&"); if (f.n & FF_NOEXCEPT) s(" noexcept"); D_last = 0; return; }
        case K_VALUE: if (x.val < 0) c('-'); num_(x.val < 0 ? 0 - (u64)x.val : (u64)x.val); return;
        case K_CLASS: case K_ENUM: class_name(t, true); D_last = x.k == K_CLASS && x.list && !(en((i32)x.a).flags & F_LAMBDA) ? '>' : 0; return;
        case K_FUNC: { type_name(x.a); s(" __cdecl("); params_(x); if (x.n & FF_NOEXCEPT) s(" noexcept"); D_last = 0; return; }
        default: break; }
        err(1, "typeid of this type is not supported yet");
    }
    NI void info(u32 t) { // what std::type_info looks like: a table of virtual functions (never used), the name, and a text to compare
        u32 a = pos; s("static char n"); num_(t); s("[] = \""); a = pos; type_name(t); const u32 n = pos - a; s("\"; static struct { void* v; char* n; char d["); num_(n + 2); s("]; } r"); num_(t); s(" = { 0, n"); num_(t); s(", \"."); type_name(t); s("\" };\n");
    }
    HD void attrs(bool weak, bool dll, bool data_sec) {
        if (!weak && !dll && !data_sec) return;
        s(" __attribute__(("); bool any = false;
        if (weak) { s("weak"); any = true; }
        if (dll) { if (any) s(", "); s("dllexport"); any = true; }
        if (data_sec) { if (any) s(", "); s("section(\".data\")"); }
        s("))");
    }
    HD bool skip_tls_body(const Inst& I) const {
        if (I.args >= SPECIAL || !I.root || !O.main_ent) return false;
        const u32 ei = (u32)I.ent & ~(u32)(EMIT | RESULT | PICK);
        const Ent& x = en((i32)ei); if (!x.body || O.main_ent[ei]) return false;
        if ((x.flags & (F_EXTC | F_INLINE)) == (F_EXTC | F_INLINE) && x.h == H("wmemcmp")) return true; // UCRT's AVX2 inline uses unsupported SIMD intrinsics; use the CRT export
        bool tls = false; for (u32 l = I.vars; l; l = nd(l).e) if (nd(l).op == L_VAR && (nd(l).c & LF_TLS)) { tls = true; break; }
        if (!tls) return false;
        return export_fn(I);
    }
    NI void proto(u32 i) {
        const Inst& I = D->inst[i]; cur = i; const bool skip = skip_tls_body(I); if (!skip) statics(I.vars); if (is_main(I) || helper(I)) return;
        if (is_vtable(I)) { u32 k = 1; for (u32 n = I.root; n; n = nd(n).next) k++; s("static void* g"); num_(i); c('['); num_(k + (vtable_has_col(I) ? 1u : 0u)); s("];\n"); return; }
        if (is_var(I)) { const Ent& x = en(I.ent & ~EMIT); if (I.params == 2) s("extern "); else if (!export_var(I)) s("static "); type(I.sig); s(" "); id('g', i); if (I.params == 2 || export_var(I)) extern_name(x, I); attrs(export_var(I) && weak_def(I), x.dll & 1, I.params == 3 && (I.root || I.fini)); if (I.params == 1) { s(" = "); expr_(I.root); } s(";\n"); if (I.params == 3 && I.root) { s("static void i"); num_(i); s("(void);\n"); } if (I.fini) { s("static void d"); num_(i); s("(void);\n"); } return; }
        // Only functions defined in this TU may carry weak; a declaration-only member function is a normal external reference that must pull archive members.
        const Ent& x = en(I.ent); const bool ext = !I.root || skip; const bool exp = export_fn(I); const u32 sf = self_of(I); const bool ctor = ctor_fn(I);
        if (!ctor && (x.dll & 2)) { s("extern "); rtype_(I.ret); s(" (__cdecl *"); id('f', i); c(')'); signature(I.ret, sf, I.sig, I.args < SPECIAL && (x.flags & F_ELLIPSIS) ? FF_ELLIPSIS : 0); extern_name(x, I, true); s(";\n"); return; }
        s(ext || exp ? "extern " : "static "); if (ctor) { type(sf); c('*'); } else rtype_(I.ret); c(' '); id('f', i); signature(I.ret, sf, I.sig, I.args < SPECIAL && (x.flags & F_ELLIPSIS) ? FF_ELLIPSIS : 0); if (ext || exp) extern_name(x, I); attrs(!skip && exp && I.root && weak_def(I), x.dll & 1, false); s(";\n");
    }
    NI void body(u32 i) {
        const Inst& I = D->inst[i]; cur = i; if (skip_tls_body(I)) return; static_ends(I.vars);
        if (is_vtable(I)) { u32 k = 1; for (u32 n = I.root; n; n = nd(n).next) k++; const bool col = vtable_has_col(I); s("static void* g"); num_(i); c('['); num_(k + (col ? 1u : 0u)); s("] = { "); if (col) { s("(void*)&__rtti_col_"); num_(nocv(I.cls)); s(", "); } for (u32 n = I.root; n; n = nd(n).next) { s("(void*)"); expr_(n); s(", "); } s("0 };\n"); return; }
        if (is_var(I)) { if (I.params == 3 && I.root) { s("static void i"); num_(i); s("(void) {\n"); locals_(I.vars); stmts(I.root); s("}\n"); } if (I.fini) { s("static void d"); num_(i); s("(void) {\n"); stmts(I.fini); s("}\n"); } return; }
        if (!I.root) return; const bool mn = is_main(I); if (!mn && !export_fn(I)) s("static "); const u32 sf = self_of(I); const bool ctor = ctor_fn(I); if (ctor) { type(sf); c('*'); } else rtype_(I.ret); c(' '); fname(i); c('('); bool any = false; auto sep = [&]() { if (any) s(", "); any = true; }; u32 p = I.params;
        if (sf) { sep(); type(sf); s("* self"); } if (p && !isref(I.ret) && sret_type(I.ret)) { sep(); var_decl(nd(p).a); p = nd(p).next; } for (; p; p = nd(p).next) { sep(); var_decl(nd(p).a); } if (I.args < SPECIAL && (en(I.ent).flags & F_ELLIPSIS)) s(", ..."); else if (!any) s("void"); s(") {\n");
        locals_(I.vars); if (mn) s("start_();\n"); stmts(I.root); if (mn) s("return 0;\n"); if (ctor) s("return self;\n"); s("}\n");
    }
    NI void start_line(u32 i) { const Inst& I = D->inst[i]; if (!is_var(I) || I.params != 3) return; if (I.root) { id('i', i); s("();\n"); } if (I.fini) { s("atexit("); id('d', i); s(");\n"); } } // global variables, in the order of the file
    HD void piece(u32 kind, u32 n) {
#ifndef __CUDA_ARCH__
        once_().clear();
#endif
        switch (kind) { case P_TAG: if (has_vbases(n)) { s("struct "); id('P', n); s(";\n"); } tagname(n); s(";\n"); break; case P_TYPE: define_type(n); break; case P_INFO: info(n); break; case P_PROTO: proto(n); break; case P_BODY: body(n); break; case P_START: start_line(n); break; } }
};
