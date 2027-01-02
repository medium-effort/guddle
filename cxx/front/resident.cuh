// Resident CPU-front support: cached decoded PCH prefix state and a per-request
// working DB path that matches one-shot pch_use output. The cache is immutable
// once loaded; each TU copies cached prefix tables into freshly allocated
// working memory and relocates source offsets for leading preludes.
#pragma once
#include "pch.cuh"

#if defined(_WIN32) && !defined(NOMINMAX)
#define NOMINMAX
#endif
#if defined(_WIN32) && !defined(WIN32_LEAN_AND_MEAN)
#define WIN32_LEAN_AND_MEAN
#endif
#if defined(_WIN32)
#include <windows.h>
#endif
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <functional>
#include <memory>
#include <string>
#include <utility>
#include <vector>

struct PchFileIdentity {
    unsigned long long size = 0;
    unsigned long long mtime = 0;
    unsigned long long file_index = 0;
    unsigned long long volume = 0;
    bool valid = false;
    bool same(const PchFileIdentity& o) const {
        return valid && o.valid && size == o.size && mtime == o.mtime &&
               file_index == o.file_index && volume == o.volume;
    }
};

static bool pch_io_file_identity(const char* path, PchFileIdentity& out) {
    out = PchFileIdentity{};
    if (!path || !*path) return false;
#if defined(_WIN32)
    HANDLE h = CreateFileA(path, 0, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (h == INVALID_HANDLE_VALUE) return false;
    BY_HANDLE_FILE_INFORMATION fi{};
    const bool ok = GetFileInformationByHandle(h, &fi) != 0;
    CloseHandle(h);
    if (!ok) return false;
    out.size = (static_cast<unsigned long long>(fi.nFileSizeHigh) << 32) | fi.nFileSizeLow;
    out.mtime = (static_cast<unsigned long long>(fi.ftLastWriteTime.dwHighDateTime) << 32) |
                fi.ftLastWriteTime.dwLowDateTime;
    out.file_index = (static_cast<unsigned long long>(fi.nFileIndexHigh) << 32) | fi.nFileIndexLow;
    out.volume = fi.dwVolumeSerialNumber;
    out.valid = true;
    return true;
#else
    FILE* f = std::fopen(path, "rb");
    if (!f) return false;
    std::fseek(f, 0, SEEK_END);
    const long sz = std::ftell(f);
    std::fclose(f);
    if (sz < 0) return false;
    out.size = static_cast<unsigned long long>(sz);
    out.file_index = static_cast<unsigned long long>(std::hash<std::string>{}(std::string(path)));
    out.mtime = 0;
    out.volume = 0;
    out.valid = true;
    return true;
#endif
}

struct ResidentPch {
    std::string path;
    PchFileIdentity id;
    std::string bytes;
    pch_io::Header h;
    std::vector<Tok> pref_tok;
    std::vector<Ent> ent;
    std::vector<TPar> tpar;
    std::vector<Par> par;
    std::vector<Type> type;
    std::vector<u32> list;
    std::vector<Inst> inst;
    std::vector<Memo> memo;
    std::vector<Node> node;
    std::vector<u32> sel;
    std::vector<u32> selargs;

    size_t memory_bytes() const {
        return bytes.size() + pref_tok.size() * sizeof(Tok) + ent.size() * sizeof(Ent) +
               tpar.size() * sizeof(TPar) + par.size() * sizeof(Par) +
               type.size() * sizeof(Type) + list.size() * sizeof(u32) +
               inst.size() * sizeof(Inst) + memo.size() * sizeof(Memo) +
               node.size() * sizeof(Node) + sel.size() * sizeof(u32) +
               selargs.size() * sizeof(u32);
    }
};

struct ResidentPchCache {
    struct Entry {
        std::unique_ptr<ResidentPch> snap;
        unsigned long long last_use = 0;
    };
    std::vector<Entry> entries;
    size_t max_bytes = 0;
    size_t max_entries = 16;
    unsigned long long clock = 0;
    size_t total_bytes = 0;

    void configure(size_t max_bytes_in, size_t max_entries_in = 16) {
        max_bytes = max_bytes_in;
        max_entries = max_entries_in ? max_entries_in : 1;
        evict();
    }

    void clear() {
        entries.clear();
        total_bytes = 0;
    }

    void evict_path(const char* path) {
        if (!path) return;
        const std::string p(path);
        for (auto it = entries.begin(); it != entries.end();) {
            if (it->snap->path == p) {
                total_bytes -= it->snap->memory_bytes();
                it = entries.erase(it);
            } else {
                ++it;
            }
        }
    }

    ResidentPch* lookup(const char* path, const PchFileIdentity& id) {
        if (!path) return nullptr;
        const std::string p(path);
        for (auto it = entries.begin(); it != entries.end();) {
            if (it->snap->path != p) {
                ++it;
                continue;
            }
            if (!it->snap->id.same(id)) {
                total_bytes -= it->snap->memory_bytes();
                it = entries.erase(it);
                continue;
            }
            it->last_use = ++clock;
            return it->snap.get();
        }
        return nullptr;
    }

    ResidentPch* store_if_fits(std::unique_ptr<ResidentPch>& snap) {
        if (!snap) return nullptr;
        const size_t bytes = snap->memory_bytes();
        if (max_bytes && bytes > max_bytes) return nullptr;
        while (!entries.empty() && ((max_bytes && total_bytes + bytes > max_bytes) ||
                                    entries.size() >= max_entries)) {
            evict_lru();
        }
        ResidentPch* ptr = snap.get();
        total_bytes += bytes;
        entries.push_back(Entry{ std::move(snap), ++clock });
        return ptr;
    }

    void evict() {
        while (!entries.empty() && ((max_bytes && total_bytes > max_bytes) ||
                                    entries.size() > max_entries)) {
            evict_lru();
        }
    }

    void evict_lru() {
        if (entries.empty()) return;
        size_t best = 0;
        for (size_t i = 1; i < entries.size(); i++) {
            if (entries[i].last_use < entries[best].last_use) best = i;
        }
        total_bytes -= entries[best].snap->memory_bytes();
        entries.erase(entries.begin() + static_cast<std::ptrdiff_t>(best));
    }
};

static bool resident_pch_decode(ResidentPch& r, std::string& err) {
    const pch_io::Header& h = r.h;
    const u32 nent = h.cnts[C_ENT];
    r.ent.resize(nent);
    if (nent) memcpy(r.ent.data(), h.payload + h.off_ent, (size_t)nent * sizeof(Ent));
    r.tpar.resize(h.cnts[C_TPAR]);
    if (r.tpar.size()) memcpy(r.tpar.data(), h.payload + h.off_tpar, r.tpar.size() * sizeof(TPar));
    r.par.resize(h.cnts[C_PAR]);
    if (r.par.size()) memcpy(r.par.data(), h.payload + h.off_par, r.par.size() * sizeof(Par));
    r.type.resize(h.cnts[C_TYPE]);
    if (r.type.size()) memcpy(r.type.data(), h.payload + h.off_type, r.type.size() * sizeof(Type));
    r.list.resize(h.cnts[C_LIST]);
    if (r.list.size()) memcpy(r.list.data(), h.payload + h.off_list, r.list.size() * sizeof(u32));
    r.inst.resize(h.cnts[C_INST]);
    if (r.inst.size()) memcpy(r.inst.data(), h.payload + h.off_inst, r.inst.size() * sizeof(Inst));
    r.memo.resize(h.cnts[C_MEMO]);
    if (r.memo.size()) memcpy(r.memo.data(), h.payload + h.off_memo, r.memo.size() * sizeof(Memo));
    r.node.resize(h.cnts[C_NODE]);
    if (r.node.size()) memcpy(r.node.data(), h.payload + h.off_node, r.node.size() * sizeof(Node));
    r.sel.resize(h.cnts[C_TYPE]);
    if (r.sel.size()) memcpy(r.sel.data(), h.payload + h.off_sel, r.sel.size() * sizeof(u32));
    r.selargs.resize(h.cnts[C_TYPE]);
    if (r.selargs.size()) memcpy(r.selargs.data(), h.payload + h.off_selargs, r.selargs.size() * sizeof(u32));

    r.pref_tok.resize(h.saved_ntok);
    const u8* tp = h.payload + h.off_tok;
    const u8* te = tp + (size_t)h.tok_bytes;
    u32 prev_off = 0;
    for (u32 i = 0; i < h.saved_ntok; i++) {
        u64 d_off = 0, ln = 0;
        if (!pch_io::get_var(tp, te, d_off) || !pch_io::get_var(tp, te, ln) || tp >= te) {
            err = "damaged token stream";
            return false;
        }
        const u8 meta = *tp++;
        const u8 kind = (u8)(meta & 7u), adj = (u8)((meta >> 3) & 0x0Fu);
        u64 hv = 0;
        if (kind == T_ID) {
            if (te - tp < 8) { err = "damaged token stream"; return false; }
            memcpy(&hv, tp, 8); tp += 8;
        } else if (!pch_io::get_var(tp, te, hv)) {
            err = "damaged token stream";
            return false;
        }
        u64 pk = 0, al = 0, at = 0;
        if (meta & 0x80u) {
            if (tp >= te) { err = "damaged token stream"; return false; }
            const u8 em = *tp++;
            if ((em & 1) && !pch_io::get_var(tp, te, pk)) { err = "damaged token stream"; return false; }
            if ((em & 2) && !pch_io::get_var(tp, te, al)) { err = "damaged token stream"; return false; }
            if ((em & 4) && !pch_io::get_var(tp, te, at)) { err = "damaged token stream"; return false; }
        }
        if (prev_off > h.prefix_len || d_off > (u64)(h.prefix_len - prev_off)) {
            err = "token offset overflow";
            return false;
        }
        prev_off += (u32)d_off;
        if (prev_off > h.prefix_len || ln > (u64)(h.prefix_len - prev_off)) {
            err = "token outside source";
            return false;
        }
        if (at > (u64)h.prefix_len) {
            err = "token outside source";
            return false;
        }
        Tok t{};
        t.h = hv; t.off = prev_off; t.len = (u32)ln;
        t.kind = kind; t.adj = adj; t.pack = (u8)pk; t.align = (u8)al; t.attr = (u32)at;
        r.pref_tok[i] = t;
    }
    if (tp != te) { err = "token stream size mismatch"; return false; }
    return true;
}

// Mirrors pch_use but reuses a cached decoded snapshot. Mutable prefix records
// are copied into the current per-request Front/arena; cache entries are never
// modified.
inline bool pch_use_resident(Front& f, ResidentPchCache& cache, const char* pch_path,
                             const char* in_path) {
    if (!f.m.cpu) { fprintf(stderr, "PCH: --use-pch requires --cpu\n"); return false; }
    double timer = f.prof.begin();
    PchFileIdentity file_id;
    const bool have_file = pch_io_file_identity(pch_path, file_id);
    f.prof.end(timer, f.prof.pch_read_ms);
    if (!have_file) {
        cache.evict_path(pch_path);
        fprintf(stderr, "PCH: cannot read %s\n", pch_path);
        return false;
    }
    ResidentPch* snap = cache.lookup(pch_path, file_id);
    std::unique_ptr<ResidentPch> local_snap;
    if (!snap) {
        local_snap = std::make_unique<ResidentPch>();
        local_snap->path = pch_path;
        local_snap->id = file_id;
        timer = f.prof.begin();
        if (!pch_io::read_file(pch_path, local_snap->bytes)) {
            f.prof.end(timer, f.prof.pch_read_ms);
            fprintf(stderr, "PCH: cannot read %s\n", pch_path);
            return false;
        }
        f.prof.end(timer, f.prof.pch_read_ms);
        f.prof.pch_bytes = local_snap->bytes.size();
        timer = f.prof.begin();
        std::string err;
        double hash_ms = 0.0;
        const bool parsed = pch_io::parse_header(local_snap->bytes, local_snap->h, err,
                                                 f.prof.enabled ? &hash_ms : nullptr);
        if (f.prof.enabled) {
            const double header_total = front_profile_clock_ms() - timer;
            f.prof.pch_checksum_ms += hash_ms;
            if (header_total > hash_ms) f.prof.pch_header_ms += header_total - hash_ms;
        }
        if (!parsed) { fprintf(stderr, "PCH: %s\n", err.c_str()); return false; }
        timer = f.prof.begin();
        std::string derr;
        const bool decoded = resident_pch_decode(*local_snap, derr);
        f.prof.end(timer, f.prof.pch_token_decode_ms);
        if (!decoded) { fprintf(stderr, "PCH: %s\n", derr.c_str()); return false; }
        snap = cache.store_if_fits(local_snap);
        if (!snap) snap = local_snap.get();
    }
    const pch_io::Header& h = snap->h;
    f.prof.pch_bytes = snap->bytes.size();
    f.prof.pch_prefix_bytes = h.prefix_len;
    f.prof.pch_tokens = h.saved_ntok;
    f.prof.pch_entities = h.cnts[C_ENT];
    f.prof.pch_used = 1;

    f.text.clear();
    timer = f.prof.begin();
    if (!f.read_into_text(in_path)) return false;
    f.prof.end(timer, f.prof.pch_input_read_ms);
    timer = f.prof.begin();
    std::string input = f.text;
    if (input.size() > (size_t)UINT32_MAX) { fprintf(stderr, "PCH: input source is too large\n"); return false; }
    const u32 input_bits = Front::stop_markers(input);
    Front::blank_raise_handler(input);
    const char* prefix = (const char*)h.payload + h.off_text;
    auto starts_with_prefix = [&](size_t off) -> bool {
        return off <= input.size() && input.size() - off >= h.prefix_len &&
               memcmp(input.data() + off, prefix, h.prefix_len) == 0;
    };
    size_t prefix_at = 0;
    bool full = starts_with_prefix(0);
    if (!full) {
        const size_t pos = input.find(prefix, 0, h.prefix_len);
        if (pos != std::string::npos && starts_with_prefix(pos)) {
            if (!pch_io::leading_is_inert(input.data(), pos)) {
                fprintf(stderr, "PCH: leading text before prefix is not token-free\n");
                return false;
            }
            prefix_at = pos;
            full = true;
        }
    }
    std::string combined;
    if (full) combined = std::move(input);
    else { combined.reserve(h.prefix_len + input.size()); combined.append(prefix, h.prefix_len); combined.append(input); }
    const size_t prefix_end = prefix_at + h.prefix_len;
    if (prefix_end > combined.size()) { fprintf(stderr, "PCH: prefix does not fit input\n"); return false; }
    f.text = std::move(combined);
    f.file = in_path;
    Front::append_source_tail(f.text, h.stop_bits | input_bits);
    Front::blank_raise_handler(f.text);
    if (f.text.size() > (size_t)UINT32_MAX) { fprintf(stderr, "PCH: input source is too large\n"); return false; }
    f.prof.end(timer, f.prof.pch_prefix_prep_ms);
    const u32 final_nsrc = (u32)f.text.size();
    const u32 prefix_at32 = (u32)prefix_at;
    f.h = Db{};
    f.d = nullptr;
    timer = f.prof.begin();
    f.allocate_db(final_nsrc);
    f.prof.end(timer, f.prof.pch_allocate_db_ms);
    if (h.cnts[C_ENT] > f.h.cap_ent || h.cnts[C_TPAR] > f.h.cap_tpar || h.cnts[C_PAR] > f.h.cap_par ||
        h.cnts[C_TYPE] > f.h.cap_type || h.cnts[C_LIST] > f.h.cap_list || h.cnts[C_INST] > f.h.cap_inst ||
        h.cnts[C_MEMO] > f.h.cap_memo || h.cnts[C_NODE] > f.h.cap_node) {
        fprintf(stderr, "PCH: table counts exceed allocated database capacity\n");
        return false;
    }
    const u32 name_slots = f.h.mask + 1u;
    if (h.cnts[C_ENT] > name_slots / 2u) {
        fprintf(stderr, "PCH: entity count exceeds name hash table capacity\n");
        return false;
    }
    timer = f.prof.begin();
    for (u32 i = 0; i < C_N; i++) f.set(i, h.cnts[i]);
    auto copy_vec = [&](void* dst, const auto& src) {
        if (!src.empty()) memcpy(dst, src.data(), src.size() * sizeof(src[0]));
    };
    copy_vec(f.h.ent, snap->ent);
    for (u32 i = 0; i < h.cnts[C_ENT]; i++) {
        Ent& e = f.h.ent[i];
        if ((e.kind == E_CLASS || e.kind == E_SPEC) && e.bits) {
            if (prefix_at32 > UINT32_MAX - e.bits) { fprintf(stderr, "PCH: uuid offset overflow\n"); return false; }
            e.bits += prefix_at32;
            if (e.bits > final_nsrc) { fprintf(stderr, "PCH: uuid offset outside source\n"); return false; }
        }
    }
    copy_vec(f.h.tpar, snap->tpar);
    copy_vec(f.h.par, snap->par);
    copy_vec(f.h.type, snap->type);
    copy_vec(f.h.list, snap->list);
    copy_vec(f.h.inst, snap->inst);
    copy_vec(f.h.memo, snap->memo);
    copy_vec(f.h.node, snap->node);
    copy_vec(f.h.sel, snap->sel);
    copy_vec(f.h.selargs, snap->selargs);
    f.prof.end(timer, f.prof.pch_copy_tables_ms);

    auto rebuild_names = [&](u32 nent) -> bool {
        memset(f.h.names, 0, (size_t)name_slots * sizeof(u32));
        for (u32 id = 0; id < nent; id++) {
            Ent& e = f.h.ent[id];
            if (e.kind == E_ASSERT) continue;
            u32 sl = slot(mix(e.scope, e.h)) & f.h.mask;
            u32 probes = 0;
            for (; probes < name_slots; probes++) {
                const u32 v = f.h.names[sl];
                if (!v) { e.next = -1; f.h.names[sl] = id + 1; break; }
                if (f.h.ent[v - 1].h == e.h && f.h.ent[v - 1].scope == e.scope) { e.next = (i32)v - 1; f.h.names[sl] = id + 1; break; }
                sl = (sl + 1) & f.h.mask;
            }
            if (probes == name_slots) { fprintf(stderr, "PCH: name hash table probe limit exceeded\n"); return false; }
        }
        return true;
    };
    timer = f.prof.begin();
    if (!rebuild_names(h.cnts[C_ENT])) return false;
    f.prof.end(timer, f.prof.pch_rebuild_names_ms);
    f.items = h.items;

    if (prefix_end > (size_t)final_nsrc) { fprintf(stderr, "PCH: prefix does not fit source\n"); return false; }
    const u64 token_cap64 = (u64)h.saved_ntok + (u64)(final_nsrc - (u32)prefix_end) + 2ull;
    if (token_cap64 > (u64)UINT32_MAX) { fprintf(stderr, "PCH: token buffer size overflow\n"); return false; }
    const u32 token_cap = (u32)token_cap64;
    timer = f.prof.begin();
    f.h.tok = f.m.alloc_uninit<Tok>(token_cap);
    for (u32 i = 0; i < h.saved_ntok; i++) {
        Tok t = snap->pref_tok[i];
        const u64 toff = (u64)prefix_at32 + (u64)t.off;
        if (toff > (u64)final_nsrc || (u64)t.len > (u64)final_nsrc - toff) {
            fprintf(stderr, "PCH: token outside source\n");
            return false;
        }
        if (t.attr) {
            if (prefix_at32 > UINT32_MAX - t.attr) { fprintf(stderr, "PCH: token offset overflow\n"); return false; }
            t.attr += prefix_at32;
            if (t.attr > final_nsrc) { fprintf(stderr, "PCH: token outside source\n"); return false; }
        }
        t.off = (u32)toff;
        f.h.tok[i] = t;
    }
    f.prof.end(timer, f.prof.pch_token_decode_ms);
    timer = f.prof.begin();
    LexState st = h.lex;
    const bool end_sentinel = st.end == UINT32_MAX;
    if (prefix_at32 > UINT32_MAX - st.pos || (!end_sentinel && prefix_at32 > UINT32_MAX - st.end) ||
        (st.attr && prefix_at32 > UINT32_MAX - st.attr)) {
        fprintf(stderr, "PCH: lexer state offset overflow\n");
        return false;
    }
    st.pos += prefix_at32;
    if (!end_sentinel) st.end += prefix_at32;
    if (st.attr) st.attr += prefix_at32;
    if (st.pos > final_nsrc) { fprintf(stderr, "PCH: lexer position outside source\n"); return false; }
    f.h.cap_tok = token_cap;
    f.m.put(f.d, &f.h, 1);
    Lexer lx; lx.D = f.d;
    LexState st2 = st, end2{};
    if ((u64)h.saved_ntok + (u64)(final_nsrc - st2.pos) + 1ull > (u64)token_cap) {
        fprintf(stderr, "PCH: token buffer size mismatch\n");
        return false;
    }
    const u32 add = lx.piece(st2, final_nsrc, end2, h.saved_ntok, true);
    if ((u64)add > (u64)token_cap - (u64)h.saved_ntok - 1ull) {
        fprintf(stderr, "PCH: token buffer overflow\n");
        return false;
    }
    const u32 new_ntok = h.saved_ntok + add;
    f.h.cap_tok = new_ntok + 1;
    f.h.ntok = new_ntok;
    f.m.put(f.d, &f.h, 1);
    Tok z{}; z.kind = T_EOF;
    f.h.tok[0] = z;
    z.off = final_nsrc;
    f.h.tok[new_ntok] = z;
    f.lex_end = end2;
    f.prof.end(timer, f.prof.pch_suffix_lex_ms);
    timer = f.prof.begin();
    std::vector<u32> stack;
    bool bad = false;
    for (u32 i = 0; i < new_ntok; i++) {
        Tok& t = f.h.tok[i];
        const int b = bracket(t);
        t.match = 0;
        if (b > 0) { t.encl = stack.empty() ? 0 : stack.back(); stack.push_back(i); }
        else if (b < 0) {
            if (stack.empty()) { bad = true; f.set(C_ERR, i); break; }
            const u32 o = stack.back(); stack.pop_back();
            f.h.tok[o].match = i; t.match = o; t.encl = stack.empty() ? 0 : stack.back();
        } else t.encl = stack.empty() ? 0 : stack.back();
    }
    if (!bad && !stack.empty()) { bad = true; f.set(C_ERR, stack.back()); }
    f.prof.end(timer, f.prof.pch_brackets_ms);
    if (bad) { f.ok("this bracket has no partner"); fprintf(stderr, "PCH: bracket pass failed\n"); return false; }
    timer = f.prof.begin();
    f.record_decl_waves = true;
    const bool dec_ok = f.declarations(h.saved_ntok);
    f.record_decl_waves = false;
    const std::vector<DeclSeg> suf_segs = f.decl_segs;
    f.prof.end(timer, f.prof.pch_declarations_ms);
    if (!dec_ok) { fprintf(stderr, "PCH: suffix declarations failed\n"); return false; }
    timer = f.prof.begin();
    {
        const u32 old_n = f.count(C_ENT);
        std::vector<DeclSeg> pw, sw;
        DeclSeg pl{}, sl{};
        bool has_pl = false, has_sl = false;
        for (const DeclSeg& sg : h.pref_segs) {
            if (sg.lambda) { if (!has_pl) { pl = sg; has_pl = true; } }
            else pw.push_back(sg);
        }
        for (const DeclSeg& sg : suf_segs) {
            if (sg.lambda) { if (!has_sl) { sl = sg; has_sl = true; } }
            else sw.push_back(sg);
        }
        if (!has_pl) pl = { h.cnts[C_ENT], 0, 1 };
        if (!has_sl) sl = { old_n, 0, 1 };
        std::vector<u32> order;
        order.reserve(old_n);
        const size_t maxw = pw.size() > sw.size() ? pw.size() : sw.size();
        for (size_t k = 0; k < maxw; k++) {
            if (k < pw.size()) for (u32 x = 0; x < pw[k].count; x++) order.push_back(pw[k].start + x);
            if (k < sw.size()) for (u32 x = 0; x < sw[k].count; x++) order.push_back(sw[k].start + x);
        }
        for (u32 x = 0; x < pl.count; x++) order.push_back(pl.start + x);
        for (u32 x = 0; x < sl.count; x++) order.push_back(sl.start + x);
        bool complete = order.size() == old_n;
        if (complete) {
            std::vector<u8> seen(old_n, 0);
            for (u32 id : order) { if (id >= old_n || seen[id]) { complete = false; break; } seen[id] = 1; }
        }
        if (complete && old_n) {
            std::vector<Ent> oldents = f.m.read(f.h.ent, old_n), ne(old_n);
            std::vector<u32> inv(old_n);
            for (u32 ni = 0; ni < old_n; ni++) { const u32 oi = order[ni]; ne[ni] = oldents[oi]; inv[oi] = ni; }
            for (u32 i = 0; i < old_n; i++) {
                Ent& e = ne[i];
                if (e.parent >= 0 && (u32)e.parent < old_n) e.parent = (i32)inv[(u32)e.parent];
                if (e.ns >= 0 && (u32)e.ns < old_n) e.ns = (i32)inv[(u32)e.ns];
                if (e.child >= 0 && (u32)e.child < old_n) e.child = (i32)inv[(u32)e.child];
                if (e.sib >= 0 && (u32)e.sib < old_n) e.sib = (i32)inv[(u32)e.sib];
                if (e.next >= 0 && (u32)e.next < old_n) e.next = (i32)inv[(u32)e.next];
                if (e.kind == E_ENUMR && e.aux < old_n) e.aux = inv[e.aux];
            }
            f.m.put(f.h.ent, ne.data(), old_n);
            if (!rebuild_names(old_n)) return false;
            f.m.put(f.d, &f.h, 1);
        }
    }
    f.prof.end(timer, f.prof.pch_wave_reorder_ms);
    return true;
}
