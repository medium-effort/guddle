// Converts the ELF64 relocatable objects built on the GPU into COFF (.obj) for Windows linkers.
// Machine code is copied unchanged; sections, symbols and relocations are rewritten, and unwind
// data (.pdata/.xdata) is added for every function with the standard frame-pointer prologue.
// ELF STB_WEAK definitions (inline/template/constexpr and __attribute__((weak))) become COFF
// COMDAT sections (IMAGE_COMDAT_SELECT_ANY), so lld-link/link discard duplicates across TUs.
#include "host_coff.hpp"

#include <algorithm>
#include <cstdio>
#include <cstring>
#include <map>
#include <set>
#include <utility>

namespace host_coff {

template <typename T> inline T get(const uint8_t* p) { T v; memcpy(&v, p, sizeof(T)); return v; }
template <typename T> inline void put(std::vector<uint8_t>& b, T v) {
    const uint8_t* p = reinterpret_cast<const uint8_t*>(&v);
    b.insert(b.end(), p, p + sizeof(T));
}

enum : uint16_t { REL_ADDR64 = 1, REL_ADDR32 = 2, REL_ADDR32NB = 3, REL_REL32 = 4 };
enum : uint8_t { COMDAT_SELECT_NODUPLICATES = 1, COMDAT_SELECT_ANY = 2, COMDAT_SELECT_ASSOCIATIVE = 5 };

struct Reloc { uint32_t off, sym; uint16_t type; };
struct Section {
    std::string name;
    uint32_t flags = 0, bss_size = 0;
    std::vector<uint8_t> data;
    std::vector<Reloc> relocs;
    bool comdat = false;
    uint8_t comdat_sel = 0;
    uint16_t assoc_sec = 0;
    int32_t coff_sec_sym = 0;
};

struct ElfSymInfo {
    std::string name;
    uint8_t type = 0, bind = 0;
    uint16_t shndx = 0;
    uint64_t value = 0, size = 0;
    int32_t split_csec = 0; // COFF section number of the COMDAT copy, 0 if not split
};

bool elf_to_coff(const uint8_t* d, size_t size, std::vector<uint8_t>& out, std::string& err) {
    auto fail = [&](const std::string& m) { err = "COFF: " + m; return false; };
    if (size < 64 || memcmp(d, "\x7f" "ELF", 4) != 0) return fail("input is not an ELF object");
    const uint64_t shoff = get<uint64_t>(d + 40);
    const uint32_t shnum = get<uint16_t>(d + 60), shstrndx = get<uint16_t>(d + 62);
    if (shoff + (uint64_t)shnum * 64 > size || shstrndx >= shnum) return fail("damaged section table");
    struct Sh { uint32_t name, type; uint64_t flags, off, size; uint32_t link, info; uint64_t align; };
    std::vector<Sh> sh(shnum);
    for (uint32_t i = 0; i < shnum; i++) {
        const uint8_t* s = d + shoff + (uint64_t)i * 64;
        sh[i] = {get<uint32_t>(s), get<uint32_t>(s + 4), get<uint64_t>(s + 8), get<uint64_t>(s + 24),
                 get<uint64_t>(s + 32), get<uint32_t>(s + 40), get<uint32_t>(s + 44), get<uint64_t>(s + 48)};
        if (sh[i].type != 8 && sh[i].off + sh[i].size > size) return fail("damaged section");
    }
    auto str = [&](uint32_t tab, uint32_t off) -> std::string {
        if (tab >= shnum || off >= sh[tab].size) return "";
        const char* p = reinterpret_cast<const char*>(d + sh[tab].off + off);
        return std::string(p, strnlen(p, sh[tab].size - off));
    };

    // Sections that end up in the image. map[] holds 1-based COFF section numbers.
    std::vector<Section> secs;
    std::vector<int> map(shnum, 0);
    int text_no = 0;
    for (uint32_t i = 1; i < shnum; i++) {
        const Sh& s = sh[i];
        const bool nobits = (s.type == 8), init = (s.type == 14), fini = (s.type == 15);
        if (!(s.type == 1 || nobits || init || fini) || !(s.flags & 2)) continue; // PROGBITS/NOBITS + SHF_ALLOC
        Section c;
        c.name = str(shstrndx, s.name);
        if (c.name == ".rodata") c.name = ".rdata";
        else if (init) c.name = ".CRT$XCU"; // run by the C runtime before main
        else if (fini) c.name = ".CRT$XTU";
        const bool exec = (s.flags & 4) != 0, write = ((s.flags & 1) != 0 && !init && !fini) || init || fini;
        c.flags = 0x40000000u | (write ? 0x80000000u : 0u) |
                  (exec ? 0x20000020u : nobits ? 0x00000080u : 0x00000040u);
        uint32_t lg = 0;
        while (lg < 13 && (1ull << lg) < s.align) lg++;
        c.flags |= (lg + 1) << 20;
        if (nobits) c.bss_size = (uint32_t)s.size;
        else c.data.assign(d + s.off, d + s.off + s.size);
        secs.push_back(std::move(c));
        map[i] = (int)secs.size();
        if (exec && text_no == 0) text_no = map[i];
    }

    uint32_t symtab = 0;
    for (uint32_t i = 1; i < shnum; i++) if (sh[i].type == 2) { symtab = i; break; }
    if (!symtab) return fail("no symbol table");
    const uint32_t nelf = (uint32_t)(sh[symtab].size / 24);
    // Headers declare far more functions than a program uses. Unlike ELF linkers, Windows linkers
    // insist on resolving every undefined symbol in the table, so keep only the referenced ones.
    std::vector<uint8_t> used(nelf, 0);
    for (uint32_t i = 1; i < shnum; i++) {
        if (sh[i].type != 4 || sh[i].info >= shnum || !map[sh[i].info]) continue;
        for (uint64_t k = 0; k + 24 <= sh[i].size; k += 24) {
            const uint32_t sym = get<uint32_t>(d + sh[i].off + k + 12);
            if (sym < nelf) used[sym] = 1;
        }
    }
    std::vector<ElfSymInfo> es(nelf);
    for (uint32_t k = 0; k < nelf; k++) {
        const uint8_t* s = d + sh[symtab].off + (uint64_t)k * 24;
        es[k].type = s[4] & 15; es[k].bind = s[4] >> 4;
        es[k].shndx = get<uint16_t>(s + 6);
        es[k].value = get<uint64_t>(s + 8);
        es[k].size = get<uint64_t>(s + 16);
        if (k) es[k].name = str(sh[symtab].link, get<uint32_t>(s));
    }

    // Function extents: the GPU ELF builder leaves st_size 0, so a function ends where the next
    // one in the same section starts (or at the end of the section for the last one).
    std::vector<uint64_t> func_end(nelf, 0);
    std::vector<std::vector<uint32_t>> funcs_by_shndx(shnum);
    for (uint32_t k = 1; k < nelf; k++) {
        if (es[k].type == 2 && es[k].shndx != 0 && es[k].shndx < shnum && map[es[k].shndx])
            funcs_by_shndx[es[k].shndx].push_back(k);
    }
    for (uint32_t si = 1; si < shnum; si++) {
        auto& v = funcs_by_shndx[si];
        if (v.empty()) continue;
        std::sort(v.begin(), v.end(), [&](uint32_t a, uint32_t b) {
            return es[a].value != es[b].value ? es[a].value < es[b].value : a < b;
        });
        const Section& base = secs[(size_t)map[si] - 1];
        const uint64_t base_size = base.bss_size ? base.bss_size : base.data.size();
        for (size_t i = 0; i < v.size(); i++) {
            const uint32_t k = v[i];
            if (es[k].value >= base_size) continue;
            if (es[k].size > 0) {
                uint64_t e = es[k].value + es[k].size;
                if (e > base_size) e = base_size;
                func_end[k] = e;
                continue;
            }
            uint64_t e = base_size;
            for (size_t j = i + 1; j < v.size(); j++)
                if (es[v[j]].value > es[k].value) { e = es[v[j]].value; break; }
            func_end[k] = e;
        }
    }

    // Split each defined STB_WEAK function/object into its own COMDAT section (ANY).
    // A COMDAT section is discarded as a unit, so a weak symbol must not share its section.
    struct SplitRange { int base_coff; uint64_t start, end; int new_csec; };
    std::vector<SplitRange> splits;
    std::set<std::pair<int, uint64_t>> split_seen;
    for (uint32_t k = 1; k < nelf; k++) {
        if (es[k].bind != 2) continue; // STB_WEAK
        if (es[k].type != 1 && es[k].type != 2) continue;
        if (es[k].shndx == 0 || es[k].shndx >= shnum || !map[es[k].shndx]) continue;
        const int base_no = map[es[k].shndx];
        const Section& base = secs[(size_t)base_no - 1];
        const uint64_t base_size = base.bss_size ? base.bss_size : base.data.size();
        const uint64_t start = es[k].value;
        if (start >= base_size) continue;
        uint64_t len = 0;
        if (es[k].type == 2) {
            if (es[k].size > 0) len = es[k].size;
            else if (func_end[k] > start) len = func_end[k] - start;
        } else {
            len = es[k].size;
            if (!len) len = base_size - start;
        }
        if (start + len > base_size) len = base_size - start;
        if (!len) continue;
        // A weak alias shares its target's address; splitting it would create a second copy
        // instead of an alias, so leave it as a plain symbol.
        if (!split_seen.insert({base_no, start}).second) continue;
        Section c;
        c.name = base.name;
        c.flags = base.flags | 0x00001000u; // IMAGE_SCN_LNK_COMDAT
        c.comdat = true;
        c.comdat_sel = COMDAT_SELECT_ANY;
        if (base.bss_size) c.bss_size = (uint32_t)len;
        else c.data.assign(base.data.begin() + (size_t)start, base.data.begin() + (size_t)(start + len));
        secs.push_back(std::move(c));
        const int new_no = (int)secs.size();
        splits.push_back({base_no, start, start + len, new_no});
        es[k].split_csec = new_no;
    }

    // Symbols. Index 0 stays a placeholder so ELF symbol i maps to sym_no[i].
    std::vector<uint8_t> syms, strtab(4, 0);
    uint32_t nsyms = 0;
    auto add_sym = [&](const std::string& nm, uint32_t value, int16_t sec, uint16_t type, uint8_t cls, uint8_t aux = 0) {
        uint8_t f[8] = {0};
        if (nm.size() <= 8) memcpy(f, nm.data(), nm.size());
        else {
            uint32_t o = (uint32_t)strtab.size();
            memcpy(f + 4, &o, 4);
            strtab.insert(strtab.end(), nm.c_str(), nm.c_str() + nm.size() + 1);
        }
        syms.insert(syms.end(), f, f + 8);
        put(syms, value); put(syms, sec); put(syms, type); put(syms, cls); put(syms, aux);
        return nsyms++;
    };
    struct AuxPatch { size_t off; int16_t sec_no; };
    std::vector<AuxPatch> aux_patches;
    // Section symbol with a COMDAT auxiliary record. Returns the COFF symbol index.
    auto add_comdat_sec_sym = [&](int16_t sec_no, uint8_t selection, uint16_t number, uint32_t length) -> int32_t {
        const int32_t idx = (int32_t)add_sym(secs[(size_t)sec_no - 1].name, 0, sec_no, 0, 3, 1);
        const size_t aux_at = syms.size();
        put(syms, length);
        put(syms, (uint16_t)0); // NumberOfRelocations patched after all relocations are known
        put(syms, (uint16_t)0);
        put(syms, (uint32_t)0);
        put(syms, number);
        put(syms, selection); // Selection byte
        put(syms, (uint8_t)0); // bReserved
        put(syms, (uint16_t)0); // HighNumber
        nsyms++;
        aux_patches.push_back({aux_at, sec_no});
        return idx;
    };

    std::vector<uint32_t> sym_no(nelf, 0);
    struct Func { int sec; uint32_t start, end; bool skip; };
    std::vector<Func> funcs;
    std::string directives; // read by the linker
    for (uint32_t k = 0; k < nelf; k++) {
        const uint8_t* s = d + sh[symtab].off + (uint64_t)k * 24;
        const uint8_t type = s[4] & 15, bind = s[4] >> 4;
        const uint32_t shndx = get<uint16_t>(s + 6);
        const uint64_t value = get<uint64_t>(s + 8), sz = get<uint64_t>(s + 16);
        std::string nm = es[k].name;
        if (k == 0) { add_sym(".null", 0, -1, 0, 3); continue; } // link.exe crashes on empty names
        if (type == 4) { sym_no[k] = add_sym(".file", 0, -2, 0, 3); continue; }
        if (type == 3) { // section symbol
            const int no = shndx < shnum ? map[shndx] : 0;
            sym_no[k] = no ? add_sym(secs[no - 1].name, 0, (int16_t)no, 0, 3) : add_sym(".null", 0, -1, 0, 3);
            continue;
        }
        if (shndx == 0xFFF2) { sym_no[k] = add_sym(nm, (uint32_t)sz, 0, 0, 2); continue; }      // common
        if (shndx == 0xFFF1) { sym_no[k] = add_sym(nm, (uint32_t)value, -1, 0, bind ? 2 : 3); continue; }
        if (shndx == 0) {
            if (!used[k]) continue;
            if (bind != 2) { sym_no[k] = add_sym(nm, 0, 0, 0, 2); continue; }
            const uint32_t dflt = add_sym(".weak." + nm, 0, -1, 0, 2); // undefined weak: address 0
            sym_no[k] = add_sym(nm, 0, 0, 0, 105, 1);
            put(syms, dflt); put(syms, (uint32_t)3); syms.insert(syms.end(), 10, 0); nsyms++;
            continue;
        }
        const int no = shndx < shnum ? map[shndx] : 0;
        if (!no) { sym_no[k] = add_sym(nm, 0, -1, 0, 3); continue; }
        if (es[k].split_csec) {
            const int sc = es[k].split_csec;
            Section& cs = secs[(size_t)sc - 1];
            if (!cs.coff_sec_sym) {
                const uint32_t len = cs.bss_size ? cs.bss_size : (uint32_t)cs.data.size();
                cs.coff_sec_sym = add_comdat_sec_sym((int16_t)sc, COMDAT_SELECT_ANY, 0, len);
            }
            sym_no[k] = add_sym(nm, 0, (int16_t)sc, type == 2 ? 0x20 : 0, 2);
            if (type == 2) {
                // Actual function lives in the COMDAT section; leave a boundary marker in the
                // original section so neighbouring functions keep correct unwind extents.
                funcs.push_back({sc, 0, 0, false});
                funcs.push_back({no, (uint32_t)value, 0, true});
            }
            if (s[5] & 0x80) directives += " /EXPORT:" + nm + (type == 2 ? "" : ",DATA");
            continue;
        }
        // `int x;` in several files is one variable, as with Microsoft's compiler. Only variables without a value are in .bss.
        // The linker aligns a common variable by its size, so not in files that ask for more, see tu_note_align.
        if (bind == 1 && type != 2 && sz && !(s[5] & 0x80) && sh[shndx].align <= 16 && secs[no - 1].name == ".bss") {
            sym_no[k] = add_sym(nm, (uint32_t)sz, 0, 0, 2);
            continue;
        }
        sym_no[k] = add_sym(nm, (uint32_t)value, (int16_t)no, type == 2 ? 0x20 : 0, bind ? 2 : 3);
        if (type == 2) funcs.push_back({no, (uint32_t)value, 0, false});
        if (s[5] & 0x80) directives += " /EXPORT:" + nm + (type == 2 ? "" : ",DATA"); // __declspec(dllexport)
    }

    for (uint32_t i = 1; i < shnum; i++) {
        if (sh[i].type != 4 || sh[i].info >= shnum || !map[sh[i].info]) continue;
        const int base_no = map[sh[i].info];
        const uint32_t n = (uint32_t)(sh[i].size / 24);
        for (uint32_t k = 0; k < n; k++) {
            const uint8_t* r = d + sh[i].off + (uint64_t)k * 24;
            const uint64_t off = get<uint64_t>(r), info = get<uint64_t>(r + 8);
            const int64_t add = get<int64_t>(r + 16);
            const uint32_t type = (uint32_t)info, sym = (uint32_t)(info >> 32);
            if (type == 0) continue;
            Section* t = &secs[(size_t)base_no - 1];
            uint64_t doff = off;
            for (const SplitRange& sr : splits) {
                if (sr.base_coff == base_no && off >= sr.start && off < sr.end) {
                    t = &secs[(size_t)sr.new_csec - 1];
                    doff = off - sr.start;
                    break;
                }
            }
            if (sym >= nelf || doff + (type == 1 ? 8 : 4) > t->data.size()) {
                std::string fn = "?";
                for (uint32_t j = 1; j < nelf; j++) { // name the function so the message is useful
                    const uint8_t* q = d + sh[symtab].off + (uint64_t)j * 24;
                    const uint64_t v = get<uint64_t>(q + 8);
                    if ((q[4] & 15) == 2 && get<uint16_t>(q + 6) == sh[i].info && off >= v && off < v + get<uint64_t>(q + 16))
                        fn = str(sh[symtab].link, get<uint32_t>(q));
                }
                return fail("damaged relocation in " + t->name + ", function " + fn + ": offset " + std::to_string(off) + " of " +
                            std::to_string(t->data.size()) + ", type " + std::to_string(type) + ", symbol " +
                            std::to_string(sym) + " of " + std::to_string(nelf));
            }
            uint8_t* at = t->data.data() + doff;
            uint16_t ct;
            if (type == 1) { memcpy(at, &add, 8); ct = REL_ADDR64; }
            else {
                int64_t v = add;
                if (type == 2 || type == 4) { v += 4; ct = REL_REL32; }            // PC32, PLT32
                else if (type == 9 || type == 41 || type == 42) {                  // GOTPCREL*: mov -> lea
                    if (doff < 2 || at[-2] != 0x8B) return fail("unsupported GOT access");
                    at[-2] = 0x8D; v += 4; ct = REL_REL32;
                } else if (type == 10 || type == 11)
                    ct = (t->name == ".rdata$r" || t->name == ".data$rs") ? REL_ADDR32NB : REL_ADDR32;
                else if (type == 12) ct = REL_ADDR32NB; // direct-IR image-relative 32-bit RVA (RTTI)
                else return fail("unsupported relocation type " + std::to_string(type));
                const int32_t v32 = (int32_t)v;
                if (v32 != v) return fail("relocation addend out of range");
                memcpy(at, &v32, 4);
            }
            t->relocs.push_back({(uint32_t)doff, sym_no[sym], ct});
        }
    }

    // Unwind data: `push rbp; mov rbp, rsp` makes RBP the frame register, so one UNWIND_INFO fits all.
    static const uint8_t PROLOGUE[4] = {0x55, 0x48, 0x89, 0xE5};
    static const uint8_t UNWIND[8] = {0x01, 0x04, 0x02, 0x05, 0x04, 0x03, 0x01, 0x50};
    // The GPU does not record function sizes: a function ends where the next one starts.
    std::sort(funcs.begin(), funcs.end(), [](const Func& a, const Func& b) {
        return a.sec != b.sec ? a.sec < b.sec : a.start < b.start;
    });
    funcs.erase(std::unique(funcs.begin(), funcs.end(), [](const Func& a, const Func& b) {
        return a.sec == b.sec && a.start == b.start; // aliases
    }), funcs.end());
    for (size_t i = 0; i < funcs.size(); i++) {
        const bool last = i + 1 == funcs.size() || funcs[i + 1].sec != funcs[i].sec;
        funcs[i].end = last ? (uint32_t)secs[funcs[i].sec - 1].data.size() : funcs[i + 1].start;
    }
    Section pdata;
    std::map<int, uint32_t> sec_sym;
    for (const Func& f : funcs) {
        if (f.skip) continue;
        const int fsec = f.sec;
        const bool is_comdat = secs[(size_t)fsec - 1].comdat;
        if (f.end > secs[(size_t)fsec - 1].data.size() || f.end - f.start < 4 ||
            memcmp(secs[(size_t)fsec - 1].data.data() + f.start, PROLOGUE, 4) != 0) continue;
        if (is_comdat) {
            // Unwind sections for a COMDAT function are associative with the function section.
            Section x;
            x.name = ".xdata"; x.flags = 0x40300040u | 0x00001000u;
            x.data.assign(UNWIND, UNWIND + 8);
            x.comdat = true; x.comdat_sel = COMDAT_SELECT_ASSOCIATIVE; x.assoc_sec = (uint16_t)fsec;
            secs.push_back(std::move(x));
            const int xno = (int)secs.size();
            secs[(size_t)xno - 1].coff_sec_sym = add_comdat_sec_sym((int16_t)xno, COMDAT_SELECT_ASSOCIATIVE,
                                                                    (uint16_t)fsec, 8);
            const uint32_t text_sym = (uint32_t)secs[(size_t)fsec - 1].coff_sec_sym;
            Section pd;
            pd.name = ".pdata"; pd.flags = 0x40300040u | 0x00001000u;
            put(pd.data, 0u); put(pd.data, (uint32_t)(f.end - f.start)); put(pd.data, 0u);
            pd.relocs.push_back({0, text_sym, REL_ADDR32NB});
            pd.relocs.push_back({4, text_sym, REL_ADDR32NB});
            pd.relocs.push_back({8, (uint32_t)secs[(size_t)xno - 1].coff_sec_sym, REL_ADDR32NB});
            pd.comdat = true; pd.comdat_sel = COMDAT_SELECT_ASSOCIATIVE; pd.assoc_sec = (uint16_t)fsec;
            secs.push_back(std::move(pd));
            const int pdno = (int)secs.size();
            secs[(size_t)pdno - 1].coff_sec_sym = add_comdat_sec_sym((int16_t)pdno, COMDAT_SELECT_ASSOCIATIVE,
                                                                     (uint16_t)fsec, 12);
            continue;
        }
        if (!sec_sym.count(fsec))
            sec_sym[fsec] = add_sym(secs[(size_t)fsec - 1].name, 0, (int16_t)fsec, 0, 3);
        const uint32_t at = (uint32_t)pdata.data.size();
        put(pdata.data, f.start); put(pdata.data, f.end); put(pdata.data, (uint32_t)0);
        pdata.relocs.push_back({at, sec_sym[fsec], REL_ADDR32NB});
        pdata.relocs.push_back({at + 4, sec_sym[fsec], REL_ADDR32NB});
        pdata.relocs.push_back({at + 8, 0, REL_ADDR32NB}); // .xdata symbol, filled in below
    }
    if (!pdata.data.empty()) {
        Section x;
        x.name = ".xdata"; x.flags = 0x40300040u;
        x.data.assign(UNWIND, UNWIND + 8);
        secs.push_back(std::move(x));
        const uint32_t xsym = add_sym(".xdata", 0, (int16_t)secs.size(), 0, 3);
        for (size_t i = 2; i < pdata.relocs.size(); i += 3) pdata.relocs[i].sym = xsym;
        pdata.name = ".pdata"; pdata.flags = 0x40300040u;
        secs.push_back(std::move(pdata));
    }
    if (!directives.empty()) {
        Section x;
        x.name = ".drectve"; x.flags = 0x00100A00u;
        x.data.assign(directives.begin(), directives.end());
        secs.push_back(std::move(x));
    }
    // Fill in NumberOfRelocations in each COMDAT section auxiliary record now that all
    // relocations (including associative unwind sections) are known.
    for (const AuxPatch& ap : aux_patches) {
        const uint32_t rc = (uint32_t)secs[(size_t)ap.sec_no - 1].relocs.size();
        const uint16_t r16 = rc > 0xFFFFu ? 0xFFFFu : (uint16_t)rc;
        memcpy(syms.data() + ap.off + 4, &r16, 2);
    }
    if (secs.size() > 0x7FFF) return fail("too many sections");
    bool any_payload = false;
    for (const Section& s : secs) if (s.bss_size || !s.data.empty() || !s.relocs.empty()) { any_payload = true; break; }
    if (!any_payload) return fail("empty object (no code, data or relocations; no definitions emitted - missing main?)");

    // Layout: header, section table, then raw data and relocations per section, symbols, strings.
    size_t pos = 20 + 40 * secs.size(), total = pos;
    for (const Section& s : secs) total += s.data.size() + 10 * (s.relocs.size() + 1);
    out.clear();
    out.reserve(total + syms.size() + strtab.size() + 256);
    std::vector<uint8_t> head;
    for (Section& s : secs) {
        const bool many = s.relocs.size() >= 0xFFFF;
        const size_t nrel = s.relocs.size() + (many ? 1 : 0);
        uint8_t nm[8] = {0};
        if (s.name.size() <= 8) memcpy(nm, s.name.data(), s.name.size());
        else {
            snprintf(reinterpret_cast<char*>(nm), 8, "/%u", (unsigned)strtab.size());
            strtab.insert(strtab.end(), s.name.c_str(), s.name.c_str() + s.name.size() + 1);
        }
        head.insert(head.end(), nm, nm + 8);
        put(head, (uint32_t)0); put(head, (uint32_t)0);
        put(head, s.bss_size ? s.bss_size : (uint32_t)s.data.size());
        put(head, s.data.empty() ? 0u : (uint32_t)pos);
        put(head, nrel ? (uint32_t)(pos + s.data.size()) : 0u);
        put(head, (uint32_t)0);
        put(head, many ? (uint16_t)0xFFFF : (uint16_t)nrel); put(head, (uint16_t)0);
        put(head, s.flags | (many ? 0x01000000u : 0u));
        pos += s.data.size() + 10 * nrel;
    }
    if (pos > 0xFFFFFFFFull) return fail("object is over 4 GB");
    put(out, (uint16_t)0x8664); put(out, (uint16_t)secs.size()); put(out, (uint32_t)0);
    put(out, (uint32_t)pos); put(out, nsyms); put(out, (uint16_t)0); put(out, (uint16_t)0);
    out.insert(out.end(), head.begin(), head.end());
    for (const Section& s : secs) {
        out.insert(out.end(), s.data.begin(), s.data.end());
        if (s.relocs.size() >= 0xFFFF) { put(out, (uint32_t)(s.relocs.size() + 1)); put(out, (uint32_t)0); put(out, (uint16_t)0); }
        for (const Reloc& r : s.relocs) { put(out, r.off); put(out, r.sym); put(out, r.type); }
    }
    const uint32_t slen = (uint32_t)strtab.size();
    memcpy(strtab.data(), &slen, 4);
    out.insert(out.end(), syms.begin(), syms.end());
    out.insert(out.end(), strtab.begin(), strtab.end());
    return true;
}

} // namespace host_coff
