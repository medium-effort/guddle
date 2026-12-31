// Virtual base classes: virtual base flags, vbtable/vbptr layout, MSVC-compatible offsets,
// runtime virtual-base address helper and construction helpers.
// Included inside struct Sema at the end, after facts/expr/stmt/print use it.
#pragma once

struct VbSlot { u32 owner; u32 slot; };

NI u32 vb_bases_v(u32 t, u32* b, u8* vf) {
    if (!t || ty(t).k != K_CLASS || !D->sel[t]) return 0;
    const i32 d = (i32)D->sel[t] - 1; u32 p = en(d).init, n = 0; if (!p) return 0;
    if (const Memo* m = recall(d | 0x10000000, t, 0)) {
        n = ln(m->t);
        if (b) for (u32 i = 0; i < n; i++) b[i] = li(m->t, i);
        if (vf) for (u32 i = 0; i < n; i++) vf[i] = (u8)((m->known >> i) & 1u);
        return n;
    }
    if (later(d, t, 0, en(d).name)) return 0;
    if (low()) { err(en(d).name, "nested too deeply"); return 0; }
    Scope s{ en(d).ntp ? d : -1, D->selargs[t], ty(t).own, en(d).ns };
    const u32 e = en(d).body, ib = inbase; if (is_local(t)) { s = { -1, 0, t, outer(t).ns }; inbase = t; }
    const Keep k = outside(true);
    u8 flags[8] = {};
    u32 parsed[8] = {}; u32 pn = 0;
    while (p < e && pn < 8 && !bad) {
        bool virt = false;
        while (isk(p, h_public) || isk(p, h_private) || isk(p, h_protected) || isk(p, h_virtual)) {
            if (isk(p, h_virtual)) virt = true;
            p++;
        }
        u32 q = p; for (; q < e && !isp(q, ',') && !isp(q, DOTS); q++) { const u32 a = isp(q, '<') ? angles(q) : 0; if (a) q = a - 1; }
        if (isp(q, DOTS)) {
            const int c = pack_len(p, q, s);
            for (int i = 0; i < c && pn < 8; i++) {
                packi = i; u32 r = p; u32 bt = nocv(ptype(r, s));
                if (bt) { parsed[pn] = bt; flags[pn] = 0; pn++; }
            }
            packi = -1; p = q + 1;
        } else {
            u32 bt = nocv(ptype(p, s));
            if (bt) { parsed[pn] = bt; flags[pn] = virt ? 1 : 0; pn++; }
            while (p < e && !isp(p, ',') && !isp(p, '{') && !isp(p, ';')) {
                const u32 a = isp(p, '<') ? angles(p) : 0; p = a ? a : p + 1;
            }
            if (isp(p, ',')) p++; else break;
        }
    }
    back(k); inbase = ib;
    u32 fmask = 0; for (u32 i = 0; i < pn; i++) if (flags[i]) fmask |= 1u << i;
    if (!bad && !stopped()) remember({ d | 0x10000000, t, 0, mklist(parsed, pn), 0, fmask, 0 });
    if (b) for (u32 i = 0; i < pn; i++) b[i] = parsed[i];
    if (vf) for (u32 i = 0; i < pn; i++) vf[i] = flags[i];
    return pn;
}

NI u32 vb_bases(u32 t, u32* b) {
    if (!t || ty(t).k != K_CLASS || !D->sel[t]) return 0;
    const i32 d = (i32)D->sel[t] - 1; u32 p = en(d).init;
    if (!p) return 0;
    u8 vf[8];
    return vb_bases_v(t, b, vf);
}

NI u32 vb_base_flags(u32 t, u8* vf) {
    if (!t || ty(t).k != K_CLASS || !D->sel[t]) return 0;
    const i32 d = (i32)D->sel[t] - 1; u32 p = en(d).init; if (!p) return 0;
    u32 b[8];
    return vb_bases_v(t, b, vf);
}

NI bool base_virt(u32 t, u32 i) { u8 vf[8]; u32 n = vb_base_flags(t, vf); return i < n && vf[i]; }

NI u32 vb_virtual_bases(u32 t, u32* out) {
    t = nocv(t);
    if (!t || ty(t).k != K_CLASS || !define(t)) return 0;
    u32 b[8]; u8 vf[8]; u32 nb = vb_bases_v(t, b, vf); u32 n = 0;
    auto add = [&](u32 x) { for (u32 k = 0; k < n; k++) if (nocv(out[k]) == nocv(x)) return; if (n < 16) out[n++] = x; };
    for (u32 i = 0; i < nb; i++) {
        if (vf[i]) { add(b[i]); u32 sub[16]; u32 ns = vb_virtual_bases(b[i], sub); for (u32 k = 0; k < ns; k++) add(sub[k]); }
        else { u32 sub[16]; u32 ns = vb_virtual_bases(b[i], sub); for (u32 k = 0; k < ns; k++) add(sub[k]); }
    }
    return n;
}

NI bool has_vbases(u32 t) { u32 o[16]; return vb_virtual_bases(t, o) > 0; }

NI bool vb_own_vbptr(u32 t) {
    t = nocv(t); if (!has_vbases(t)) return false;
    u32 b[8]; u8 vf[8]; u32 nb = vb_bases_v(t, b, vf);
    for (u32 i = 0; i < nb; i++) if (!vf[i] && has_vbases(b[i])) return false;
    return true;
}

NI void vb_layout_nv(const u32* b, u32 nb, const u8* vf, u32* o) {
    u32 k = 0;
    for (int w = 1; w >= 0; w--) for (u32 i = 0; i < nb; i++)
        if (!vf[i] && poly(b[i]) == (w == 1)) o[k++] = i;
}

NI bool vb_has_empty_base(u32 t) {
    t = nocv(t); if (!t || ty(t).k != K_CLASS || def_of(t) < 0) return false;
    if (is_empty(t)) return true;
    u32 b[8]; u8 vf[8]; const u32 nb = vb_bases_v(t, b, vf);
    for (u32 i = 0; i < nb; i++) if (!vf[i] && vb_has_empty_base(b[i])) return true;
    return false;
}

NI u32 vb_layout_class(u32 t, u32 at, bool complete, u32& align, u64* base_off, u64* vb_off, u64* own_vb_off, u32* raw_end = nullptr, u32* empty_slots = nullptr, u32* n_empty = nullptr) {
    t = nocv(t); align = 1;
    if (n_empty) *n_empty = 0;
    const i32 d = (i32)D->sel[t] - 1; if (low()) { err(at, "nested too deeply"); return 0; }
    const u32 pk = win_pack_of(d); const u32 req = win_req_align((u32)d, t, en(d).name ? en(d).name : 1);
    if (bad) return 0;
    u32 b[8]; u8 vf[8]; const u32 nb = vb_bases_v(t, b, vf);
    u64 boff[8] = {};
    auto align_up = [](u64 v, u64 a) -> u64 { return a <= 1 ? v : (v + a - 1) / a * a; };
    u32 off = 0, al = 1; const bool un = en(d).flags & F_UNION;
    bool any = false, pb = false; for (u32 i = 0; i < nb; i++) pb |= poly(b[i]);
    (void)pb;
    if (vb_need_vfptr(t)) { off = al = 8; any = true; }
    u32 o[8] = {}; vb_layout_nv(b, nb, vf, o);
    u32 nv = 0; for (u32 i = 0; i < nb; i++) if (!vf[i]) nv++;
    bool inherited_vb = false; for (u32 j = 0; j < nv; j++) { const u32 i = o[j]; if (has_vbases(b[i])) inherited_vb = true; }
    const bool own_vb = has_vbases(t) && !inherited_vb;
    u32 used[32] = {}; u32 nu = 0, max_slot = 0;
    auto slot_find = [&](u32 x) -> bool { for (u32 k = 0; k < nu; k++) if (used[k] == x) return true; return false; };
    auto slot_add = [&](u32 x) { if (slot_find(x) || nu >= 32) return; used[nu++] = x; if (x > max_slot) max_slot = x; };
    bool prev_has = false;
    for (u32 j = 0; j < nv && !bad; j++) {
        const u32 i = o[j]; const u32 bt = b[i]; u32 a = 1;
        const u32 z = has_vbases(bt) ? sizeof_type(bt, at, a, false) : sizeof_type(bt, at, a);
        u32 ea = a; if (pk) { const u32 c = a > pk ? pk : a; const u32 xa = win_xalign(bt, at); ea = xa > c ? xa : c; }
        const bool emp = is_empty(bt);
        const bool cur_has = vb_has_empty_base(bt);
        u32 pos = (u32)align_up(off + ((prev_has && cur_has) ? 1u : 0u), ea);
        u32 bslots[32]; u32 bn = 0;
        if (cur_has) {
            u32 a2 = 1;
            vb_layout_class(bt, at, false, a2, nullptr, nullptr, nullptr, nullptr, bslots, &bn);
            while (!bad) {
                bool hit = false;
                for (u32 k = 0; k < bn; k++) if (slot_find(pos + bslots[k])) { hit = true; break; }
                if (!hit) break;
                pos += ea ? ea : 1;
            }
        }
        boff[i] = pos;
        if (t == w_cls && w_mem == -2 - (i32)i) w_off = pos;
        if (cur_has) for (u32 k = 0; k < bn; k++) slot_add(pos + bslots[k]);
        if (ea > al) al = ea;
        if (emp) off = pos; else { off = (u32)(pos + z); any = true; }
        prev_has = cur_has;
    }
    if (own_vb) {
        const u32 pos = (u32)align_up(off, 8);
        if (own_vb_off) *own_vb_off = pos;
        off = pos + 8; if (al < 8) al = 8; any = true;
    } else if (own_vb_off) *own_vb_off = 0;
    u32 unit = 0, filled = 0;
    for (i32 m = en(d).child; m >= 0 && !bad; m = en(m).sib) {
        const Ent& e = en(m); if (e.kind != E_VAR || (e.flags & F_STATIC)) continue;
        const u32 ft = var_type({ N_ENT, 0, m, t, 0 }); if (!ft) break;
        u32 a = 1; const u32 z = ty(ft).k == K_LREF || ty(ft).k == K_RREF ? (a = 8) : sizeof_type(ft, at, a);
        const u32 reqm = win_req_align((u32)m, t, at); if (bad) break;
        u32 ea = a;
        if (reqm) { if (reqm > ea) ea = reqm; }
        else if (pk) { const u32 c = a > pk ? pk : a; const u32 xa = win_xalign(ft, at); ea = xa > c ? xa : c; }
        if (e.bits) {
            const u32 w = bit_width(m, t); if (bad) break; if (!w) { unit = 0; continue; }
            any = true; if (ea > al) al = ea;
            if (un) { if (z > off) off = z; continue; }
            if (unit == z && filled + w <= 8 * z) { filled += w; continue; }
            unit = z; filled = w; off = (u32)(align_up(off, ea) + z); continue;
        }
        unit = 0; if (ea > al) al = ea;
        if (t == w_cls && w_mem == m) w_off = un ? 0 : (i64)align_up(off, ea);
        if (un) { if (z > off) off = z; }
        else off = (u32)(align_up(off, ea) + z);
        any = true;
    }
    if (req > al) al = req;
    if (raw_end) *raw_end = off;
    const u32 empty_span = max_slot > 1 ? max_slot : 1;
    u32 res = any ? (u32)align_up(off, al) : (u32)align_up(empty_span, al);
    if (complete) {
        if (any) off = (u32)align_up(off, al);
        u32 vb[16]; const u32 nvb = vb_virtual_bases(t, vb);
        u64 vo[16] = {};
        for (u32 k = 0; k < nvb && !bad; k++) {
            const u32 V = vb[k]; u32 a = 1;
            const bool emp = is_empty(nocv(V));
            const u32 z = emp ? 0 : sizeof_type(V, at, a, false);
            const u32 pos = (u32)align_up(off, a);
            vo[k] = pos;
            if (t == w_cls) for (u32 i = 0; i < nb; i++) if (vf[i] && nocv(b[i]) == nocv(V) && w_mem == -2 - (i32)i) w_off = pos;
            if (!emp) { off = pos + z; any = true; }
            if (a > al) al = a;
        }
        if (vb_off) for (u32 k = 0; k < nvb; k++) vb_off[k] = vo[k];
        res = any ? (u32)align_up(off, al) : (u32)align_up(empty_span, al);
    }
    if (base_off) for (u32 i = 0; i < nb; i++) base_off[i] = boff[i];
    if (empty_slots && n_empty) {
        u32 k = 0; if (is_empty(t)) empty_slots[k++] = 0;
        for (u32 q = 0; q < nu && k < 32; q++) { bool dup = false; for (u32 z = 0; z < k; z++) if (empty_slots[z] == used[q]) dup = true; if (!dup) empty_slots[k++] = used[q]; }
        *n_empty = k;
    }
    align = al;
    return res;
}

NI u64 vb_vbptr_offset(u32 t, u32 at) {
    t = nocv(t); if (!has_vbases(t)) return 0;
    u32 al = 1; u64 own = 0; u32 b[8];
    if (vb_own_vbptr(t)) {
        vb_layout_class(t, at, false, al, nullptr, nullptr, &own);
        return own;
    }
    u8 vf[8]; u32 nb = vb_bases_v(t, b, vf); u32 o[8]; vb_layout_nv(b, nb, vf, o); u32 nv = 0; for (u32 i = 0; i < nb; i++) if (!vf[i]) nv++;
    for (u32 j = 0; j < nv; j++) { const u32 i = o[j]; if (has_vbases(b[i])) return (u64)offset(t, -2 - (i32)i, at) + vb_vbptr_offset(b[i], at); }
    return 0;
}

NI u32 vb_vbase_entry(u32 from, u32 target) {
    u32 vb[16]; u32 n = vb_virtual_bases(from, vb); target = nocv(target);
    for (u32 k = 0; k < n; k++) if (nocv(vb[k]) == target) return k + 1;
    return 0;
}

NI bool vb_contains(const u32* a, u32 n, u32 x) { x = nocv(x); for (u32 i = 0; i < n; i++) if (nocv(a[i]) == x) return true; return false; }

NI i64 vb_vbase_complete_offset(u32 t, u32 V, u32 at) {
    u32 vb[16]; u32 n = vb_virtual_bases(t, vb); u32 al = 1; u64 vo[16] = {};
    vb_layout_class(t, at, true, al, nullptr, vo, nullptr);
    for (u32 k = 0; k < n; k++) if (nocv(vb[k]) == nocv(V)) return (i64)vo[k];
    err(at, "not a virtual base"); return 0;
}

// virtual base lvalue of type V at fixed offset off within object `obj` (type cls)
NI u32 vb_at_obj(u32 obj, u32 cls, u32 V, u32 off) {
    if (!emit) return 0;
    const u32 cp = mk(K_PTR, K_CHAR), pt = mk(K_PTR, V);
    u32 p = node(X_CAST, cp, addr(obj, cls));
    p = node(X_BIN, cp, p, num(K_LLONG, (i64)off), '+');
    return node(X_DEREF, V, node(X_CAST, pt, p));
}

NI u32 vb_vbase_node(u32 n, u32 from, u32 to) {
    from = nocv(from); to = nocv(to);
    const u32 e = vb_vbase_entry(from, to);
    const u64 po = vb_vbptr_offset(from, 1);
    return node(X_VBASE, to, n, e, (u32)po);
}

// ---- vbtables for complete class t
NI void vb_collect_nv(u32 cls, u64 baseOff, u64 rootP, VbSlot* slots, u32& n, u32 at) {
    cls = nocv(cls); if (!has_vbases(cls)) return;
    u32 b[8]; u8 vf[8]; u32 nb = vb_bases_v(cls, b, vf); u32 o[8]; vb_layout_nv(b, nb, vf, o);
    u32 nv = 0; for (u32 i = 0; i < nb; i++) if (!vf[i]) nv++;
    for (u32 j = 0; j < nv; j++) {
        const u32 i = o[j]; const u32 bt = b[i]; if (!has_vbases(bt)) continue;
        const u64 boff = (u64)offset(cls, -2 - (i32)i, at);
        const u64 childBase = baseOff + boff;
        const u64 cp = childBase + vb_vbptr_offset(bt, at);
        if (cp != rootP) {
            bool exists = false; for (u32 k = 0; k < n; k++) if (slots[k].slot == (u32)cp) exists = true;
            if (!exists && n < 32) { slots[n].owner = nocv(bt); slots[n].slot = (u32)cp; n++; }
        }
        vb_collect_nv(bt, childBase, rootP, slots, n, at);
    }
}

NI void vb_collect_slots(u32 T, VbSlot* slots, u32& n, u32 at) {
    n = 0; T = nocv(T); if (!has_vbases(T)) return;
    const u64 rootP = vb_vbptr_offset(T, at);
    if (n < 32) { slots[n].owner = T; slots[n].slot = (u32)rootP; n++; }
    vb_collect_nv(T, 0, rootP, slots, n, at);
    u32 vb[16]; const u32 nvb = vb_virtual_bases(T, vb); u64 vo[16] = {}; u32 al = 1;
    vb_layout_class(T, at, true, al, nullptr, vo, nullptr);
    for (u32 k = 0; k < nvb; k++) {
        const u32 V = vb[k]; if (!has_vbases(V)) continue;
        const u64 p = vo[k] + vb_vbptr_offset(V, at);
        if (p != rootP) {
            bool exists = false; for (u32 q = 0; q < n; q++) if (slots[q].slot == (u32)p) exists = true;
            if (!exists && n < 32) { slots[n].owner = nocv(V); slots[n].slot = (u32)p; n++; }
        }
        vb_collect_nv(V, vo[k], rootP, slots, n, at);
    }
}

NI void vb_table_entries(u32 T, u32 owner, u64 slot, int* out, u32& n, u32 at) {
    T = nocv(T); owner = nocv(owner);
    u32 vbT[16]; const u32 nT = vb_virtual_bases(T, vbT); u64 voT[16] = {}; u32 al = 1;
    vb_layout_class(T, at, true, al, nullptr, voT, nullptr);
    u32 vbO[16]; const u32 nO = vb_virtual_bases(owner, vbO);
    out[0] = 0; n = 1;
    for (u32 k = 0; k < nO; k++) {
        const u32 V = nocv(vbO[k]); i64 off = 0; bool found = false;
        for (u32 q = 0; q < nT; q++) if (nocv(vbT[q]) == V) { off = (i64)voT[q] - (i64)slot; found = true; break; }
        if (found && n < 32) out[n++] = (int)off;
    }
}

NI void vb_set_vbptr(Chain& c, u32 cls) {
    if (!emit || !has_vbases(cls)) return;
    cls = nocv(cls);
    VbSlot slots[32]; u32 n = 0; vb_collect_slots(cls, slots, n, 1);
    for (u32 k = 0; k < n; k++) add(c, node(S_EXPR, 0, node(X_VBSET, cls, slots[k].slot)));
}

NI u32 vb_busy_node(u32 which) { return node(X_VBGLOBAL, K_INT, which); }
NI u32 vb_busy_set(u32 which, u32 val) { return assign(vb_busy_node(which), num(K_INT, (i64)val)); }
NI u32 vb_wrap_call(u32 code, u32 which) { if (!code) return 0; return comma(vb_busy_set(which, 1), comma(code, vb_busy_set(which, 0))); }
NI u32 vb_begin_skip(Chain& c, u32 which) {
    const u32 v = local(0, K_INT, 0);
    add(c, node(S_EXPR, 0, comma(assign(use(v), vb_busy_node(which)), vb_busy_set(which, 0))));
    return v;
}
NI u32 vb_not(u32 v) { return node(X_UN, K_BOOL, use(v), 0, '!'); }
NI void vb_add_stmt(Chain& c, u32 expr) { if (expr) add(c, node(S_EXPR, 0, expr)); }

NI bool vb_has_own_vfunc(u32 t) {
    t = nocv(t); const i32 d = def_of(t); if (d < 0) return false;
    for (i32 m = en(d).child; m >= 0; m = en(m).sib) if (en(m).kind == E_FUNC && (en(m).flags & F_VIRTUAL)) return true;
    return false;
}
NI bool vb_has_nv_vfptr(u32 t) {
    t = nocv(t); if (!t || def_of(t) < 0) return false;
    if (vb_has_own_vfunc(t)) return true;
    u32 b[8]; u8 vf[8]; u32 n = vb_bases_v(t, b, vf);
    for (u32 i = 0; i < n; i++) if (!vf[i] && vb_has_nv_vfptr(b[i])) return true;
    return false;
}
NI u32 vb_vfptr_owner(u32 t) {
    t = nocv(t); if (vb_has_nv_vfptr(t)) return t;
    u32 vb[16]; u32 n = vb_virtual_bases(t, vb);
    for (u32 k = 0; k < n; k++) if (vb_has_nv_vfptr(vb[k])) return nocv(vb[k]);
    return 0;
}
NI bool vb_need_vfptr(u32 t) {
    t = nocv(t); if (!vb_has_nv_vfptr(t)) return false;
    u32 b[8]; u8 vf[8]; u32 nb = vb_bases_v(t, b, vf);
    for (u32 i = 0; i < nb; i++) if (!vf[i] && vb_has_nv_vfptr(b[i])) return false;
    return true;
}
