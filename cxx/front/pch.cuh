// CPU-first pre-indexed header snapshots (PCH) for the C++ front end.
// A snapshot stores the post-header source prefix, tokens, entities, template/parameter tables,
// type/list cursors and lexer state. Using a snapshot skips lexing and indexing the shared header
// prefix and only lexes/indexes the TU suffix (plus the small synthetic source tail). The entity
// name hash table is rebuilt deterministically from the entity records on load.
#pragma once
#ifndef __CUDA_ARCH__
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

namespace pch_io {
static constexpr char MAGIC[8] = { 'G', 'X', 'P', 'C', 'H', '0', '0', '1' };
static constexpr u32 VERSION = 1;
static constexpr u32 ENDIAN_MARK = 0x01020304u;

static void put_u8(std::string& o, u8 v) { o.push_back((char)v); }
static void put_u32(std::string& o, u32 v) { const char* p = (const char*)&v; o.append(p, 4); }
static void put_u64(std::string& o, u64 v) { const char* p = (const char*)&v; o.append(p, 8); }
static void put_var(std::string& o, u64 v) {
    while (v >= 0x80u) { o.push_back((char)(u8)(v | 0x80u)); v >>= 7; }
    o.push_back((char)(u8)v);
}
static bool get_var(const u8*& p, const u8* end, u64& v) {
    v = 0; int sh = 0;
    while (p < end && sh < 64) {
        const u8 b = *p++;
        v |= (u64)(b & 0x7Fu) << sh;
        if (!(b & 0x80u)) return true;
        sh += 7;
    }
    return false;
}

struct Cur {
    const u8* p = nullptr;
    size_t n = 0, at = 0;
    bool need(size_t k) const { return at <= n && k <= n - at; }
    bool u8v(u8& v) { if (!need(1)) return false; v = p[at++]; return true; }
    bool u32v(u32& v) { if (!need(4)) return false; memcpy(&v, p + at, 4); at += 4; return true; }
    bool u64v(u64& v) { if (!need(8)) return false; memcpy(&v, p + at, 8); at += 8; return true; }
};

static u64 hash_payload(const char* p, size_t n) {
    u64 h = FNV0;
    size_t i = 0;
    for (; i + 8 <= n; i += 8) { u64 v; memcpy(&v, p + i, 8); h = mix(h, v); }
    if (i < n) { u64 v = 0; memcpy(&v, p + i, n - i); h = mix(h, v); }
    return h;
}

static bool read_file(const char* path, std::string& out) {
    FILE* f = fopen(path, "rb");
    if (!f) return false;
    out.clear();
    char b[65536];
    size_t n;
    while ((n = fread(b, 1, sizeof b, f)) > 0) out.append(b, n);
    const bool good = !ferror(f);
    fclose(f);
    return good;
}

// True when text before a PCH anchor produces no front-end tokens and leaves no
// persistent lexer state: only whitespace, comments, #line, and non-pack pragmas.
static bool leading_is_inert(const char* s, size_t n) {
    size_t i = 0;
    auto word_at = [&](size_t q, size_t e, const char* w) -> bool {
        const size_t l = strlen(w);
        if (q + l > e || memcmp(s + q, w, l) != 0) return false;
        if (q + l < e) {
            const char d = s[q + l];
            if ((d >= 'a' && d <= 'z') || (d >= 'A' && d <= 'Z') || (d >= '0' && d <= '9') || d == '_') return false;
        }
        return true;
    };
    while (i < n) {
        const char c = s[i];
        if (c == ' ' || c == '\n' || c == '\t' || c == '\r' || c == '\f' || c == '\v') { i++; continue; }
        if (c == '/' && i + 1 < n && s[i + 1] == '/') {
            while (i < n && s[i] != '\n') i++;
            continue;
        }
        if (c == '/' && i + 1 < n && s[i + 1] == '*') {
            i += 2;
            while (i + 1 < n && !(s[i] == '*' && s[i + 1] == '/')) i++;
            if (i + 1 < n) i += 2;
            else return false;
            continue;
        }
        if (c == '#') {
            size_t e = i;
            while (e < n && s[e] != '\n') e++;
            size_t p = i + 1;
            while (p < e && (s[p] == ' ' || s[p] == '\t')) p++;
            if (word_at(p, e, "pragma")) {
                p += 6;
                while (p < e && (s[p] == ' ' || s[p] == '\t')) p++;
                if (word_at(p, e, "pack")) return false;
            }
            i = e < n ? e + 1 : n;
            continue;
        }
        return false;
    }
    return true;
}

struct Header {
    const u8* payload = nullptr;
    size_t payload_size = 0;
    u64 tok_bytes = 0;
    u32 saved_mask = 0, saved_ntok = 0, prefix_len = 0, items = 0, stop_bits = 0;
    u32 cnts[C_N] = {};
    LexState lex{};
    std::vector<DeclSeg> pref_segs;
    size_t off_text = 0, off_tok = 0, off_ent = 0, off_tpar = 0, off_par = 0, off_type = 0, off_list = 0;
    size_t off_inst = 0, off_memo = 0, off_node = 0, off_sel = 0, off_selargs = 0;
};

static bool parse_header(const std::string& buf, Header& h, std::string& err, double* hash_ms = nullptr) {
    if (buf.size() < 160 || memcmp(buf.data(), MAGIC, 8) != 0) { err = "not a GXPCH001 snapshot"; return false; }
    Cur c{ (const u8*)buf.data() + 8, buf.size() - 8 };
    u32 version = 0, endian = 0;
    if (!c.u32v(version) || !c.u32v(endian)) { err = "truncated PCH header"; return false; }
    if (version != VERSION) { err = "unsupported PCH version " + std::to_string(version); return false; }
    if (endian != ENDIAN_MARK) { err = "PCH endian/size mismatch"; return false; }
    const u32 want_sizes[] = { (u32)sizeof(Tok), (u32)sizeof(Ent), (u32)sizeof(TPar), (u32)sizeof(Par), (u32)sizeof(Type), (u32)sizeof(Inst), (u32)sizeof(Memo), (u32)sizeof(Node), (u32)sizeof(LexState) };
    for (u32 w : want_sizes) { u32 got = 0; if (!c.u32v(got)) { err = "truncated PCH layout"; return false; } if (got != w) { err = "PCH was written for a different front layout"; return false; } }
    u64 payload_size = 0, payload_hash = 0;
    if (!c.u64v(payload_size) || !c.u64v(payload_hash) || !c.u64v(h.tok_bytes)) { err = "truncated PCH payload header"; return false; }
    if (!c.u32v(h.saved_mask) || !c.u32v(h.saved_ntok) || !c.u32v(h.prefix_len) || !c.u32v(h.items) || !c.u32v(h.stop_bits)) { err = "truncated PCH metadata"; return false; }
    if (!(h.saved_mask + 1 >= 1024 && h.saved_mask + 1 <= (1u << 26) && (h.saved_mask & (h.saved_mask + 1)) == 0)) { err = "invalid PCH hash mask"; return false; }
    for (u32 i = 0; i < C_N; i++) if (!c.u32v(h.cnts[i])) { err = "truncated PCH counters"; return false; }
    if (!c.u32v(h.lex.pos) || !c.u32v(h.lex.end) || !c.u32v(h.lex.al) || !c.u32v(h.lex.attr)) { err = "truncated PCH lexer state"; return false; }
    if (!c.u8v(h.lex.alv) || !c.u8v(h.lex.pack) || !c.u8v(h.lex.pd) || !c.u8v(h.lex.dl) || !c.u64v(h.lex.pst)) { err = "truncated PCH lexer state"; return false; }
    u32 nseg = 0;
    if (!c.u32v(nseg) || nseg > (1u << 20)) { err = "truncated PCH declaration wave table"; return false; }
    h.pref_segs.resize(nseg);
    for (u32 i = 0; i < nseg; i++) {
        u32 st = 0, cnt = 0, flags = 0;
        if (!c.u32v(st) || !c.u32v(cnt) || !c.u32v(flags) || flags > 1 || (u64)st + cnt > h.cnts[C_ENT]) { err = "invalid PCH declaration wave table"; return false; }
        h.pref_segs[i] = { st, cnt, (u8)flags };
    }
    if (!c.need((size_t)payload_size) || payload_size != c.n - c.at) { err = "PCH payload size mismatch"; return false; }
    const char* payload = (const char*)c.p + c.at;
    const double hash_t0 = hash_ms ? front_profile_clock_ms() : 0.0;
    const u64 got_hash = hash_payload(payload, (size_t)payload_size);
    if (hash_ms) *hash_ms += front_profile_clock_ms() - hash_t0;
    if (got_hash != payload_hash) { err = "PCH payload checksum mismatch"; return false; }
    h.payload = (const u8*)payload;
    h.payload_size = (size_t)payload_size;
    if (h.saved_ntok < 1 || h.saved_ntok >= (1u << 26) || h.prefix_len != h.lex.pos) { err = "invalid PCH prefix state"; return false; }
    if (h.cnts[C_ENT] >= (1u << 26) || h.cnts[C_TPAR] >= (1u << 26) || h.cnts[C_PAR] >= (1u << 26) || h.cnts[C_TYPE] >= (1u << 26) ||
        h.cnts[C_LIST] >= (1u << 28) || h.cnts[C_INST] >= (1u << 26) || h.cnts[C_MEMO] >= (1u << 26) || h.cnts[C_NODE] >= (1u << 24) ||
        h.cnts[C_ERR] != 0 || h.cnts[C_FULL] != 0) { err = "invalid PCH table counts"; return false; }
    size_t at = 0;
    auto take = [&](size_t bytes, size_t& off) -> bool {
        if (at > h.payload_size || bytes > h.payload_size - at) return false;
        off = at; at += bytes; return true;
    };
    if (!take(h.prefix_len, h.off_text) || !take((size_t)h.tok_bytes, h.off_tok) ||
        !take((size_t)h.cnts[C_ENT] * sizeof(Ent), h.off_ent) || !take((size_t)h.cnts[C_TPAR] * sizeof(TPar), h.off_tpar) ||
        !take((size_t)h.cnts[C_PAR] * sizeof(Par), h.off_par) || !take((size_t)h.cnts[C_TYPE] * sizeof(Type), h.off_type) ||
        !take((size_t)h.cnts[C_LIST] * sizeof(u32), h.off_list) || !take((size_t)h.cnts[C_INST] * sizeof(Inst), h.off_inst) ||
        !take((size_t)h.cnts[C_MEMO] * sizeof(Memo), h.off_memo) || !take((size_t)h.cnts[C_NODE] * sizeof(Node), h.off_node) ||
        !take((size_t)h.cnts[C_TYPE] * sizeof(u32), h.off_sel) || !take((size_t)h.cnts[C_TYPE] * sizeof(u32), h.off_selargs) ||
        at != h.payload_size) { err = "PCH payload table layout mismatch"; return false; }
    if (h.saved_ntok <= 1 || h.items == 0 || h.cnts[C_ENT] == 0 || h.prefix_len == 0) { err = "PCH snapshot has no declarations"; return false; }
    {
        bool nonws = false;
        for (size_t i = 0; i < h.prefix_len; i++) {
            const u8 ch = h.payload[h.off_text + i];
            if (ch != ' ' && ch != '\t' && ch != '\r' && ch != '\n' && ch != '\f' && ch != '\v') { nonws = true; break; }
        }
        if (!nonws || h.payload[h.off_text + h.prefix_len - 1] != '\n') { err = "PCH snapshot prefix is blank or incomplete"; return false; }
    }
    return true;
}

} // namespace pch_io

inline bool pch_emit(Front& f, const char* pch_path, const char* in_path) {
    if (!f.m.cpu) { fprintf(stderr, "PCH: --emit-pch requires --cpu\n"); return false; }
    if (!f.open_prefix(in_path)) return false;
    if (!f.tokens()) return false;
    f.record_decl_waves = true;
    if (!f.declarations()) { f.record_decl_waves = false; return false; }
    f.record_decl_waves = false;
    const std::vector<DeclSeg> pref_segs = f.decl_segs;
    f.ready();
    const u32 ntok = f.h.ntok; // token 0 plus the real prefix tokens; the EOF sentinel is regenerated on load
    std::vector<u32> cnts = f.m.read(f.h.cnt, C_N);
    if (ntok <= 1 || f.items == 0 || cnts[C_ENT] == 0) { fprintf(stderr, "PCH: prefix has no declarations\n"); return false; }
    std::vector<Tok> toks = f.m.read(f.h.tok, ntok);
    std::vector<Ent> ents = f.m.read(f.h.ent, cnts[C_ENT]);
    std::vector<TPar> tpars = f.m.read(f.h.tpar, cnts[C_TPAR]);
    std::vector<Par> pars = f.m.read(f.h.par, cnts[C_PAR]);
    std::vector<Type> types = f.m.read(f.h.type, cnts[C_TYPE]);
    std::vector<u32> lists = f.m.read(f.h.list, cnts[C_LIST]);
    std::vector<Inst> insts = f.m.read(f.h.inst, cnts[C_INST]);
    std::vector<Memo> memos = f.m.read(f.h.memo, cnts[C_MEMO]);
    std::vector<Node> nodes = f.m.read(f.h.node, cnts[C_NODE]);
    std::vector<u32> sel = f.m.read(f.h.sel, cnts[C_TYPE]);
    std::vector<u32> selargs = f.m.read(f.h.selargs, cnts[C_TYPE]);

    std::string tokenc;
    tokenc.reserve((size_t)ntok * 12);
    u32 prev_off = 0;
    for (u32 i = 0; i < ntok; i++) {
        const Tok& x = toks[i];
        if (x.off < prev_off) { fprintf(stderr, "PCH: token offsets are not monotonic\n"); return false; }
        pch_io::put_var(tokenc, (u64)(x.off - prev_off)); prev_off = x.off;
        pch_io::put_var(tokenc, x.len);
        bool extra = x.pack != 0 || x.align != 0 || x.attr != 0;
        pch_io::put_u8(tokenc, (u8)((x.kind & 7u) | ((x.adj & 0x0Fu) << 3) | (extra ? 0x80u : 0u)));
        if (x.kind == T_ID) pch_io::put_u64(tokenc, x.h);
        else pch_io::put_var(tokenc, x.h);
        if (extra) {
            pch_io::put_u8(tokenc, (u8)((x.pack ? 1 : 0) | (x.align ? 2 : 0) | (x.attr ? 4 : 0)));
            if (x.pack) pch_io::put_var(tokenc, x.pack);
            if (x.align) pch_io::put_var(tokenc, x.align);
            if (x.attr) pch_io::put_var(tokenc, x.attr);
        }
    }
    const u64 tok_bytes = tokenc.size();
    std::string payload;
    const std::string text = f.text.substr(0, f.pch_prefix_len);
    payload.reserve(text.size() + tokenc.size() + ents.size() * sizeof(Ent) + 4096);
    payload.append(text);
    payload.append(tokenc);
    auto app = [&](const void* p, size_t bytes) { if (bytes) payload.append((const char*)p, bytes); };
    app(ents.data(), ents.size() * sizeof(Ent));
    app(tpars.data(), tpars.size() * sizeof(TPar));
    app(pars.data(), pars.size() * sizeof(Par));
    app(types.data(), types.size() * sizeof(Type));
    app(lists.data(), lists.size() * sizeof(u32));
    app(insts.data(), insts.size() * sizeof(Inst));
    app(memos.data(), memos.size() * sizeof(Memo));
    app(nodes.data(), nodes.size() * sizeof(Node));
    app(sel.data(), sel.size() * sizeof(u32));
    app(selargs.data(), selargs.size() * sizeof(u32));
    std::string head;
    head.append(pch_io::MAGIC, 8);
    pch_io::put_u32(head, pch_io::VERSION);
    pch_io::put_u32(head, pch_io::ENDIAN_MARK);
    for (u32 sz : { (u32)sizeof(Tok), (u32)sizeof(Ent), (u32)sizeof(TPar), (u32)sizeof(Par), (u32)sizeof(Type), (u32)sizeof(Inst), (u32)sizeof(Memo), (u32)sizeof(Node), (u32)sizeof(LexState) }) pch_io::put_u32(head, sz);
    pch_io::put_u64(head, payload.size());
    pch_io::put_u64(head, pch_io::hash_payload(payload.data(), payload.size()));
    pch_io::put_u64(head, tok_bytes);
    pch_io::put_u32(head, f.h.mask);
    pch_io::put_u32(head, ntok);
    pch_io::put_u32(head, f.pch_prefix_len);
    pch_io::put_u32(head, f.items);
    pch_io::put_u32(head, f.pch_stop_bits);
    for (u32 v : cnts) pch_io::put_u32(head, v);
    pch_io::put_u32(head, f.lex_end.pos); pch_io::put_u32(head, f.lex_end.end); pch_io::put_u32(head, f.lex_end.al); pch_io::put_u32(head, f.lex_end.attr);
    pch_io::put_u8(head, f.lex_end.alv); pch_io::put_u8(head, f.lex_end.pack); pch_io::put_u8(head, f.lex_end.pd); pch_io::put_u8(head, f.lex_end.dl);
    pch_io::put_u64(head, f.lex_end.pst);
    pch_io::put_u32(head, (u32)pref_segs.size());
    for (const DeclSeg& sg : pref_segs) { pch_io::put_u32(head, sg.start); pch_io::put_u32(head, sg.count); pch_io::put_u32(head, sg.lambda); }
    FILE* fp = fopen(pch_path, "wb");
    if (!fp) { fprintf(stderr, "PCH: cannot write %s\n", pch_path); return false; }
    const size_t w1 = fwrite(head.data(), 1, head.size(), fp);
    const size_t w2 = fwrite(payload.data(), 1, payload.size(), fp);
    const int cl = fclose(fp);
    if (w1 != head.size() || w2 != payload.size() || cl != 0) { fprintf(stderr, "PCH: cannot write %s\n", pch_path); return false; }
    printf("PCH: %u tokens, %u declarations, %u entities, %zu bytes -> %s\n", ntok, f.items, cnts[C_ENT], payload.size(), pch_path);
    return true;
}

inline bool pch_use(Front& f, const char* pch_path, const char* in_path) {
    if (!f.m.cpu) { fprintf(stderr, "PCH: --use-pch requires --cpu\n"); return false; }
    double timer = f.prof.begin();
    std::string pbuf;
    if (!pch_io::read_file(pch_path, pbuf)) { fprintf(stderr, "PCH: cannot read %s\n", pch_path); return false; }
    f.prof.end(timer, f.prof.pch_read_ms);
    f.prof.pch_bytes = pbuf.size();
    timer = f.prof.begin();
    pch_io::Header h;
    std::string err;
    double hash_ms = 0.0;
    const bool parsed = pch_io::parse_header(pbuf, h, err, f.prof.enabled ? &hash_ms : nullptr);
    if (f.prof.enabled) {
        const double header_total = front_profile_clock_ms() - timer;
        f.prof.pch_checksum_ms += hash_ms;
        if (header_total > hash_ms) f.prof.pch_header_ms += header_total - hash_ms;
    }
    if (!parsed) { fprintf(stderr, "PCH: %s\n", err.c_str()); return false; }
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
        // cl /P prefixes each TU with per-TU text before the shared snapshot prefix.
        // Keep that leading text for #line/main-file attribution and shift offsets,
        // but only when it is token-free; declarations in it would otherwise vanish.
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
    auto copy_to = [&](void* dst, size_t off, size_t bytes) { if (bytes) memcpy(dst, h.payload + off, bytes); };
    copy_to(f.h.ent, h.off_ent, (size_t)h.cnts[C_ENT] * sizeof(Ent));
    // Prefix class entity uuid offsets are source offsets, not token indices.
    // Relocate them with the same leading-prelude shift as token offsets.
    for (u32 i = 0; i < h.cnts[C_ENT]; i++) {
        Ent& e = f.h.ent[i];
        if ((e.kind == E_CLASS || e.kind == E_SPEC) && e.bits) {
            if (prefix_at32 > UINT32_MAX - e.bits) { fprintf(stderr, "PCH: uuid offset overflow\n"); return false; }
            e.bits += prefix_at32;
            if (e.bits > final_nsrc) { fprintf(stderr, "PCH: uuid offset outside source\n"); return false; }
        }
    }
    copy_to(f.h.tpar, h.off_tpar, (size_t)h.cnts[C_TPAR] * sizeof(TPar));
    copy_to(f.h.par, h.off_par, (size_t)h.cnts[C_PAR] * sizeof(Par));
    copy_to(f.h.type, h.off_type, (size_t)h.cnts[C_TYPE] * sizeof(Type));
    copy_to(f.h.list, h.off_list, (size_t)h.cnts[C_LIST] * sizeof(u32));
    copy_to(f.h.inst, h.off_inst, (size_t)h.cnts[C_INST] * sizeof(Inst));
    copy_to(f.h.memo, h.off_memo, (size_t)h.cnts[C_MEMO] * sizeof(Memo));
    copy_to(f.h.node, h.off_node, (size_t)h.cnts[C_NODE] * sizeof(Node));
    copy_to(f.h.sel, h.off_sel, (size_t)h.cnts[C_TYPE] * sizeof(u32));
    copy_to(f.h.selargs, h.off_selargs, (size_t)h.cnts[C_TYPE] * sizeof(u32));
    f.prof.end(timer, f.prof.pch_copy_tables_ms);
    // Rebuild the name hash table deterministically from entity records.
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
    // Decode the prefix tokens directly into the new token arena.
    if (prefix_end > (size_t)final_nsrc) { fprintf(stderr, "PCH: prefix does not fit source\n"); return false; }
    const u64 token_cap64 = (u64)h.saved_ntok + (u64)(final_nsrc - (u32)prefix_end) + 2ull;
    if (token_cap64 > (u64)UINT32_MAX) { fprintf(stderr, "PCH: token buffer size overflow\n"); return false; }
    const u32 token_cap = (u32)token_cap64;
    timer = f.prof.begin();
    f.h.tok = f.m.alloc<Tok>(token_cap);
    const u8* tp = h.payload + h.off_tok;
    const u8* te = tp + (size_t)h.tok_bytes;
    u32 prev_off = 0;
    for (u32 i = 0; i < h.saved_ntok; i++) {
        u64 d_off = 0, ln = 0;
        if (!pch_io::get_var(tp, te, d_off) || !pch_io::get_var(tp, te, ln) || tp >= te) { fprintf(stderr, "PCH: damaged token stream\n"); return false; }
        const u8 meta = *tp++;
        const u8 kind = (u8)(meta & 7u), adj = (u8)((meta >> 3) & 0x0Fu);
        u64 hv = 0;
        if (kind == T_ID) {
            if (te - tp < 8) { fprintf(stderr, "PCH: damaged token stream\n"); return false; }
            memcpy(&hv, tp, 8); tp += 8;
        } else if (!pch_io::get_var(tp, te, hv)) { fprintf(stderr, "PCH: damaged token stream\n"); return false; }
        u64 pk = 0, al = 0, at = 0;
        if (meta & 0x80u) {
            if (tp >= te) { fprintf(stderr, "PCH: damaged token stream\n"); return false; }
            const u8 em = *tp++;
            if ((em & 1) && !pch_io::get_var(tp, te, pk)) { fprintf(stderr, "PCH: damaged token stream\n"); return false; }
            if ((em & 2) && !pch_io::get_var(tp, te, al)) { fprintf(stderr, "PCH: damaged token stream\n"); return false; }
            if ((em & 4) && !pch_io::get_var(tp, te, at)) { fprintf(stderr, "PCH: damaged token stream\n"); return false; }
        }
        if (prev_off > final_nsrc || d_off > (u64)(final_nsrc - prev_off)) { fprintf(stderr, "PCH: token offset overflow\n"); return false; }
        prev_off += (u32)d_off;
        const u64 toff = (u64)prefix_at32 + (u64)prev_off;
        Tok t{}; t.h = hv;
        if (toff > (u64)final_nsrc || ln > (u64)final_nsrc - toff) { fprintf(stderr, "PCH: token outside source\n"); return false; }
        u64 attr_toff = 0;
        if (at) {
            if (at > (u64)(UINT32_MAX - prefix_at32)) { fprintf(stderr, "PCH: token offset overflow\n"); return false; }
            attr_toff = at + (u64)prefix_at32;
            if (attr_toff > (u64)final_nsrc) { fprintf(stderr, "PCH: token outside source\n"); return false; }
        }
        t.off = (u32)toff; t.len = (u32)ln;
        t.kind = kind; t.adj = adj; t.pack = (u8)pk; t.align = (u8)al; t.attr = (u32)attr_toff;
        f.h.tok[i] = t;
    }
    if (tp != te) { fprintf(stderr, "PCH: token stream size mismatch\n"); return false; }
    f.prof.end(timer, f.prof.pch_token_decode_ms);
    timer = f.prof.begin();
    // Lex the suffix plus synthetic tail starting at the saved lexer state.
    LexState st = h.lex;
    // LexState.end uses ~0u as the "no previous token end" sentinel (for
    // example when the prefix's final lexer piece is whitespace-only).
    // Preserve it instead of adding prefix_at32. LexState.attr uses 0 for
    // "none" and LexState.pos is always a real offset.
    const bool end_sentinel = st.end == UINT32_MAX;
    if (prefix_at32 > UINT32_MAX - st.pos || (!end_sentinel && prefix_at32 > UINT32_MAX - st.end) || (st.attr && prefix_at32 > UINT32_MAX - st.attr)) {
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
    // Linear bracket pass for prefix + suffix + tail (equivalent to brackets()).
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
    // Put entities back into the same wave order as a non-PCH parse of prefix + suffix:
    // global wave (prefix, suffix), namespace wave 2 (prefix, suffix), ..., then lambdas.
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
#endif // !__CUDA_ARCH__
