// Windows ABI helpers: #pragma pack state, __declspec(align/uuid), alignas layout, and __uuidof.
// Included by index.cuh for the token scanner and again inside Sema for layout/expression helpers.
#ifndef GPU2EXE_WIN_ABI_COMMON
#define GPU2EXE_WIN_ABI_COMMON

HD bool win_ws(char c) { return c == ' ' || c == '\t' || c == '\r' || c == '\f' || c == '\v'; }
static constexpr u64 h_fn_name = H("__FUNCTION__"); // MSVC predefined identifier: current function name (emitted as an empty string literal)
HD bool win_word(const char* s, u32 i, u32 b, const char* w) {
    u32 k = 0; while (w[k]) { if (i + k >= b || s[i + k] != w[k]) return false; k++; }
    return i + k >= b || !c_name(s[i + k]);
}
HD u32 win_skip_ws(const char* s, u32 i, u32 b) { while (i < b && win_ws(s[i])) i++; return i; }
HD u8 win_pack_code(u8 v) { return v == 1 ? 1 : v == 2 ? 2 : v == 4 ? 3 : v == 8 ? 4 : v == 16 ? 5 : 0; }
HD u8 win_pack_value(u8 c) { return c == 1 ? 1 : c == 2 ? 2 : c == 3 ? 4 : c == 4 ? 8 : c == 5 ? 16 : 0; }
HD u8 win_pack_norm(u32 v) { return v == 0 ? 0 : v <= 1 ? 1 : v <= 2 ? 2 : v <= 4 ? 4 : v <= 8 ? 8 : 16; }
HD void win_pack_push(u8 pack, u8& pd, u64& pst) { if (pd < 15) { const u64 c = win_pack_code(pack); pst = (pst & ~(0xFULL << (4 * pd))) | (c << (4 * pd)); pd++; } }
HD u8 win_pack_pop(u8& pd, u64& pst) { if (!pd) return 0; pd--; return win_pack_value((u8)((pst >> (4 * pd)) & 0xF)); }
HD u32 win_uint(const char* s, u32 i, u32 b, u32& out) {
    u32 v = 0; bool any = false;
    while (i < b && c_digit(s[i])) { v = v * 10 + (u32)(s[i] - '0'); any = true; i++; }
    out = v; return any ? i : 0;
}
// #pragma pack(push/pop/n) on one line [a, b). Updates the active cap and push/pop stack.
NI void win_pragma_pack(const char* s, u32 a, u32 b, u8& pack, u8& pd, u64& pst) {
    u32 i = a; if (i >= b || s[i] != '#') return; i = win_skip_ws(s, i + 1, b);
    if (!win_word(s, i, b, "pragma")) return; i += 6; i = win_skip_ws(s, i, b);
    if (!win_word(s, i, b, "pack")) return; i += 4; i = win_skip_ws(s, i, b);
    if (i >= b || s[i] != '(') return; i++; i = win_skip_ws(s, i, b);
    if (i >= b || s[i] == ')') { pack = 0; return; }
    if (win_word(s, i, b, "push")) {
        i += 4; win_pack_push(pack, pd, pst); i = win_skip_ws(s, i, b);
        if (i < b && s[i] == ',') {
            i = win_skip_ws(s, i + 1, b);
            if (i < b && c_digit(s[i])) { u32 v; const u32 z = win_uint(s, i, b, v); if (z) pack = win_pack_norm(v); return; }
            while (i < b && c_name(s[i])) i++; i = win_skip_ws(s, i, b);
            if (i < b && s[i] == ',') { i = win_skip_ws(s, i + 1, b); if (i < b && c_digit(s[i])) { u32 v; const u32 z = win_uint(s, i, b, v); if (z) pack = win_pack_norm(v); } }
        }
        return;
    }
    if (win_word(s, i, b, "pop")) {
        i += 3; pack = win_pack_pop(pd, pst); i = win_skip_ws(s, i, b);
        if (i < b && s[i] == ',') { i = win_skip_ws(s, i + 1, b); if (i < b && c_digit(s[i])) { u32 v; const u32 z = win_uint(s, i, b, v); if (z) pack = win_pack_norm(v); } }
        return;
    }
    if (win_word(s, i, b, "show")) return;
    if (c_digit(s[i])) { u32 v; const u32 z = win_uint(s, i, b, v); if (z) pack = win_pack_norm(v); }
}
// __declspec(...) body [a, b): finds align(N), uuid("..."), dllexport (bit 0) and dllimport (bit 1).
NI void win_scan_declspec(const char* s, u32 a, u32 b, u8& align, u32& uuid, u8& dl) {
    for (u32 i = a; i < b;) {
        const char c = s[i];
        if (c == '"') { i++; while (i < b && s[i] != '"') { if (s[i] == '\\' && i + 1 < b) i++; i++; } if (i < b) i++; continue; }
        if (c_name(c)) {
            const u32 j0 = i; while (i < b && c_name(s[i])) i++;
            const u32 n = i - j0;
            if (n == 5 && s[j0] == 'a' && s[j0 + 1] == 'l' && s[j0 + 2] == 'i' && s[j0 + 3] == 'g' && s[j0 + 4] == 'n') {
                u32 k = win_skip_ws(s, i, b);
                if (k < b && s[k] == '(') {
                    k = win_skip_ws(s, k + 1, b); u32 v = 0; bool any = false;
                    while (k < b && c_digit(s[k])) { v = v * 10 + (u32)(s[k] - '0'); any = true; k++; }
                    if (any) { if (v > 255) v = 255; if (v > align) align = (u8)v; }
                }
            } else if (n == 4 && s[j0] == 'u' && s[j0 + 1] == 'u' && s[j0 + 2] == 'i' && s[j0 + 3] == 'd') {
                u32 k = win_skip_ws(s, i, b);
                if (k < b && s[k] == '(') { k = win_skip_ws(s, k + 1, b); if (k < b && s[k] == '"') uuid = k + 1; }
            } else if (n == 9 && s[j0] == 'd' && s[j0 + 1] == 'l' && s[j0 + 2] == 'l' && s[j0 + 3] == 'e' && s[j0 + 4] == 'x' && s[j0 + 5] == 'p' && s[j0 + 6] == 'o' && s[j0 + 7] == 'r' && s[j0 + 8] == 't') {
                dl |= 1;
            } else if (n == 9 && s[j0] == 'd' && s[j0 + 1] == 'l' && s[j0 + 2] == 'l' && s[j0 + 3] == 'i' && s[j0 + 4] == 'm' && s[j0 + 5] == 'p' && s[j0 + 6] == 'o' && s[j0 + 7] == 'r' && s[j0 + 8] == 't') {
                dl |= 2;
            }
            continue;
        }
        i++;
    }
}
HD int win_hex(char c) { return c >= '0' && c <= '9' ? c - '0' : (c | 32) >= 'a' && (c | 32) <= 'f' ? (c | 32) - 'a' + 10 : -1; }
// Canonical 36-character GUID text to 16 MSVC GUID bytes (Data1/2/3 little-endian, Data4 as written).
NI bool win_guid_bytes(const char* s, u8 out[16]) {
    u8 n[32]; u32 k = 0;
    for (u32 i = 0; k < 32 && i < 64; i++) {
        const char c = s[i];
        if (!c || c == '"') break;
        const int v = win_hex(c);
        if (v >= 0) n[k++] = (u8)v;
        else if (c != '-' && !win_ws(c)) return false;
    }
    if (k != 32) return false;
    out[0] = (u8)(n[6] << 4 | n[7]); out[1] = (u8)(n[4] << 4 | n[5]); out[2] = (u8)(n[2] << 4 | n[3]); out[3] = (u8)(n[0] << 4 | n[1]);
    out[4] = (u8)(n[10] << 4 | n[11]); out[5] = (u8)(n[8] << 4 | n[9]);
    out[6] = (u8)(n[14] << 4 | n[15]); out[7] = (u8)(n[12] << 4 | n[13]);
    for (u32 i = 0; i < 8; i++) out[8 + i] = (u8)(n[16 + 2 * i] << 4 | n[17 + 2 * i]);
    return true;
}
#endif

#ifdef GPU2EXE_WIN_ABI_SEMA
    // Evaluates alignas(...) at token p in the scope of the class being laid out. Returns 0 on failure.
    NI u32 win_alignas_eval(u32 p, const Scope& sc, u32 at, bool report) {
        if (!isk(p, h_alignas) || !isp(p + 1, '(')) return 0;
        const u32 e = tk(p + 1).match;
        const bool em = emit, cs = cst; const int pk = packi; const u32 ps = stop; const u32 sb = bad; const char* sm = msg; const u8 th = throws_;
        const bool w0 = waiting; const u32 on0 = on; const bool f0 = full;
        const u32 lo = locals, self0 = self, sw0 = swtype; const int br0 = branch;
        u32 al = 0;
        bad = 0; msg = nullptr; waiting = false; on = 0; full = false;
        const Keep k1 = outside(false); emit = false; cst = false; stop = 0; packi = -1; branch = 0;
        u32 q = p + 2; const u32 t = ptype(q, sc);
        if (!bad && !waiting && !full && q == e && t && !ty(t).dep) { u32 a = 1; sizeof_type(t, at, a); if (!bad && !waiting && !full && a > 0) al = a; }
        back(k1);
        if (!al) {
            bad = 0; msg = nullptr; waiting = false; on = 0; full = false;
            const Keep k2 = outside(true); emit = false; cst = true; stop = 0; packi = -1; branch = 0;
            q = p + 2; const Val v = constant(q, sc, 1);
            if (!bad && !waiting && !full && q == e && v.known && v.v > 0 && v.v <= 4096) al = (u32)v.v;
            back(k2);
        }
        emit = em; cst = cs; packi = pk; stop = ps; bad = sb; msg = sm; throws_ = th;
        waiting = w0; on = on0; full = f0; locals = lo; self = self0; swtype = sw0; branch = br0;
        if (!al && report && !sb) err(at, "alignas needs a type or a positive constant");
        return al;
    }
    // Explicit alignment on a class or member: __declspec(align) plus any leading alignas clauses.
    NI u32 win_req_align(u32 id, u32 cls, u32 at, bool report = true) {
        const Ent& e = en((i32)id); u32 r = e.align;
        if (e.win) {
            const Scope sc{ -1, 0, cls, e.ns }; u32 p = e.win;
            for (u32 guard = 0; guard < 8 && p && isk(p, h_alignas) && isp(p + 1, '('); guard++) {
                const u32 a = win_alignas_eval(p, sc, at, report);
                if (a > r) r = a;
                p = tk(p + 1).match + 1;
                if (!(isk(p, h_alignas) && isp(p + 1, '('))) break;
            }
        }
        return r;
    }
    // Explicit alignment anywhere in a class or its by-value members; pack does not cap this.
    NI u32 win_xalign_rec(u32 t, u32 at, int depth) {
        if (depth > 12) return 0;
        t = nocv(t); const Type x = ty(t);
        if (x.k == K_ARR || x.k == K_UARR) return win_xalign_rec(x.a, at, depth + 1);
        if (x.k != K_CLASS) return 0;
        const i32 d = def_of(t); if (d < 0) return 0;
        u32 r = win_req_align((u32)d, t, at, false);
        u32 b[8]; const u32 nb = bases(t, b);
        for (u32 i = 0; i < nb; i++) { const u32 z = win_xalign_rec(b[i], at, depth + 1); if (z > r) r = z; }
        for (i32 m = en(d).child; m >= 0; m = en(m).sib) {
            const Ent& e = en(m); if (e.kind != E_VAR || (e.flags & F_STATIC)) continue;
            const u32 rm = win_req_align((u32)m, t, at, false); if (rm > r) r = rm;
            const u32 ft = var_type({ N_ENT, 0, m, t, 0 }); if (!ft) break;
            const u32 z = win_xalign_rec(ft, at, depth + 1); if (z > r) r = z;
        }
        return r;
    }
    NI u32 win_xalign(u32 t, u32 at) {
        const u32 sb = bad; const char* sm = msg; const bool w0 = waiting; const u32 on0 = on; const bool f0 = full;
        const u32 r = win_xalign_rec(t, at, 0);
        bad = sb; msg = sm; waiting = w0; on = on0; full = f0;
        return r;
    }
    HD u32 win_pack_of(i32 d) const { const u32 key = en(d).type; return key ? tk(key).pack : 0; }
    // The uuid string offset from any declaration (or forwarded declaration) of this class type.
    NI u32 win_uuid_offset(u32 t) {
        const Type x = ty(nocv(t)); if (x.k != K_CLASS) return 0;
        const i32 e0 = (i32)x.a;
        for (i32 i = find(en(e0).scope, en(e0).h); i >= 0; i = en(i).next) if ((en(i).kind == E_CLASS || en(i).kind == E_SPEC) && en(i).bits) return en(i).bits;
        const i32 d = def_of(nocv(t));
        if (d >= 0) {
            if (en(d).bits) return en(d).bits;
            for (i32 i = find(en(d).scope, en(d).h); i >= 0; i = en(i).next) if ((en(i).kind == E_CLASS || en(i).kind == E_SPEC) && en(i).bits) return en(i).bits;
        }
        return 0;
    }
    NI Val win_uuidof(u32& p, const Scope& s) {
        const u32 at = p; if (!isp(p + 1, '(')) { err(at, "'(' expected"); return none(); }
        const u32 e = tk(p + 1).match;
        const bool em = emit, cs = cst; const int pk = packi; const u32 ps = stop; const u32 sb = bad; const char* sm = msg; const u8 th = throws_;
        const bool w0 = waiting; const u32 on0 = on; const bool f0 = full;
        const u32 lo = locals, self0 = self, sw0 = swtype; const int br0 = branch;
        u32 t = 0;
        bad = 0; msg = nullptr; waiting = false; on = 0; full = false; emit = false; cst = false; stop = 0; packi = -1; branch = 0;
        u32 q = p + 2; const u32 r1 = ptype(q, s);
        if (!bad && !waiting && !full && q == e && r1) t = r1;
        if (!t) {
            bad = 0; msg = nullptr; waiting = false; on = 0; full = false; emit = false; cst = false; stop = 0; packi = -1; branch = 0;
            q = p + 2; const Val v = expr(q, s, 0);
            if (!bad && !waiting && !full && q == e && v.t) t = v.t;
        }
        emit = em; cst = cs; packi = pk; stop = ps; bad = sb; msg = sm; throws_ = th;
        waiting = w0; on = on0; full = f0; locals = lo; self = self0; swtype = sw0; branch = br0;
        p = e + 1;
        if (bad) return none();
        if (!t) { err(at, "__uuidof needs a type or expression"); return none(); }
        u32 u = t;
        for (int i = 0; i < 8; i++) {
            u = nocv(u); const Type& x = ty(u);
            if (x.k == K_LREF || x.k == K_RREF || x.k == K_PTR) { u = x.a; continue; }
            break;
        }
        if (ty(u).k != K_CLASS) { err(at, "__uuidof needs a class or interface type"); return none(); }
        const u32 off = win_uuid_offset(u);
        if (!off) { err(at, "this type has no uuid"); return none(); }
        Name g = in_ns(GLOBAL, H("_GUID"), true); if (g.kind != N_TYPE) g = in_ns(GLOBAL, H("GUID"), true);
        if (g.kind != N_TYPE) { err(at, "the definition of _GUID is missing"); return none(); }
        const u32 gt = mkcv(g.t, 1);
        Val r{ gt, 1, false, 0 };
        if (emit) r.n = node(X_UUIDOF, gt, off);
        return r;
    }
    // __builtin_offsetof(type, member), used by offsetof macros in layout tests and headers.
    NI Val win_offsetof(u32& p, const Scope& s) {
        const u32 at = p; if (!isp(p + 1, '(')) { err(at, "'(' expected"); return none(); }
        const u32 e = tk(p + 1).match; u32 q = p + 2;
        const bool em = emit; emit = false; const u32 t = ptype(q, s); emit = em;
        if (bad || !t || !isp(q, ',')) { err(at, "offsetof needs a type and a member"); return none(); }
        q++; if (!isid(q)) { err(q, "member name expected"); return none(); }
        p = e + 1; const u32 ct = nocv(t);
        const Name n = member(ct, tk(q).h, false);
        if (n.kind != N_ENT || en(n.e).kind != E_VAR || en(n.e).parent < 0 || (en(n.e).flags & F_STATIC)) { err(q, "this is not a member"); return none(); }
        const u32 owner = n.cls ? nocv(n.cls) : ct;
        i64 o = offset(owner, n.e, at);
        if (!bad && owner != ct) o += base_off(ct, owner, at);
        if (bad) return none();
        return val(K_ULLONG, o);
    }
#endif
