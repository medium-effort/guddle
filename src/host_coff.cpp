// Converts the ELF64 relocatable objects built on the GPU into COFF (.obj) for Windows linkers.
// Machine code is copied unchanged; sections, symbols and relocations are rewritten, and unwind
// data (.pdata/.xdata) is added for every function with the standard frame-pointer prologue.
#include "host_coff.hpp"

#include <algorithm>
#include <cstdio>
#include <cstring>

namespace host_coff {

template <typename T> inline T get(const uint8_t* p) { T v; memcpy(&v, p, sizeof(T)); return v; }
template <typename T> inline void put(std::vector<uint8_t>& b, T v) {
    const uint8_t* p = reinterpret_cast<const uint8_t*>(&v);
    b.insert(b.end(), p, p + sizeof(T));
}

enum : uint16_t { REL_ADDR64 = 1, REL_ADDR32 = 2, REL_ADDR32NB = 3, REL_REL32 = 4 };

struct Reloc { uint32_t off, sym; uint16_t type; };
struct Section {
    std::string name;
    uint32_t flags = 0, bss_size = 0;
    std::vector<uint8_t> data;
    std::vector<Reloc> relocs;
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
        const bool exec = (s.flags & 4) != 0, write = (s.flags & 1) != 0 && !init && !fini;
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
    std::vector<uint32_t> sym_no(nelf, 0);
    struct Func { int sec; uint32_t start, end; };
    std::vector<Func> funcs;
    std::string directives; // read by the linker
    for (uint32_t k = 0; k < nelf; k++) {
        const uint8_t* s = d + sh[symtab].off + (uint64_t)k * 24;
        const uint8_t type = s[4] & 15, bind = s[4] >> 4;
        const uint32_t shndx = get<uint16_t>(s + 6);
        const uint64_t value = get<uint64_t>(s + 8), sz = get<uint64_t>(s + 16);
        std::string nm = str(sh[symtab].link, get<uint32_t>(s));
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
        // `int x;` in several files is one variable, as with Microsoft's compiler. Only variables without a value are in .bss.
        // The linker aligns a common variable by its size, so not in files that ask for more, see tu_note_align.
        if (bind == 1 && type != 2 && sz && !(s[5] & 0x80) && sh[shndx].align <= 16 && secs[no - 1].name == ".bss") {
            sym_no[k] = add_sym(nm, (uint32_t)sz, 0, 0, 2);
            continue;
        }
        sym_no[k] = add_sym(nm, (uint32_t)value, (int16_t)no, type == 2 ? 0x20 : 0, bind ? 2 : 3);
        if (type == 2) funcs.push_back({no, (uint32_t)value, 0});
        if (s[5] & 0x80) directives += " /EXPORT:" + nm + (type == 2 ? "" : ",DATA"); // __declspec(dllexport)
    }

    for (uint32_t i = 1; i < shnum; i++) {
        if (sh[i].type != 4 || sh[i].info >= shnum || !map[sh[i].info]) continue;
        Section& t = secs[map[sh[i].info] - 1];
        const uint32_t n = (uint32_t)(sh[i].size / 24);
        t.relocs.reserve(n);
        for (uint32_t k = 0; k < n; k++) {
            const uint8_t* r = d + sh[i].off + (uint64_t)k * 24;
            const uint64_t off = get<uint64_t>(r), info = get<uint64_t>(r + 8);
            const int64_t add = get<int64_t>(r + 16);
            const uint32_t type = (uint32_t)info, sym = (uint32_t)(info >> 32);
            if (type == 0) continue;
            if (sym >= nelf || off + (type == 1 ? 8 : 4) > t.data.size()) {
                std::string fn = "?";
                for (uint32_t j = 1; j < nelf; j++) { // name the function so the message is useful
                    const uint8_t* q = d + sh[symtab].off + (uint64_t)j * 24;
                    const uint64_t v = get<uint64_t>(q + 8);
                    if ((q[4] & 15) == 2 && get<uint16_t>(q + 6) == sh[i].info && off >= v && off < v + get<uint64_t>(q + 16))
                        fn = str(sh[symtab].link, get<uint32_t>(q));
                }
                return fail("damaged relocation in " + t.name + ", function " + fn + ": offset " + std::to_string(off) + " of " +
                            std::to_string(t.data.size()) + ", type " + std::to_string(type) + ", symbol " +
                            std::to_string(sym) + " of " + std::to_string(nelf));
            }
            uint8_t* at = t.data.data() + off;
            uint16_t ct;
            if (type == 1) { memcpy(at, &add, 8); ct = REL_ADDR64; }
            else {
                int64_t v = add;
                if (type == 2 || type == 4) { v += 4; ct = REL_REL32; }            // PC32, PLT32
                else if (type == 9 || type == 41 || type == 42) {                  // GOTPCREL*: mov -> lea
                    if (off < 2 || at[-2] != 0x8B) return fail("unsupported GOT access");
                    at[-2] = 0x8D; v += 4; ct = REL_REL32;
                } else if (type == 10 || type == 11) ct = REL_ADDR32;
                else return fail("unsupported relocation type " + std::to_string(type));
                const int32_t v32 = (int32_t)v;
                if (v32 != v) return fail("relocation addend out of range");
                memcpy(at, &v32, 4);
            }
            t.relocs.push_back({(uint32_t)off, sym_no[sym], ct});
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
    std::vector<uint32_t> sec_sym(secs.size() + 1, 0);
    for (const Func& f : funcs) {
        const Section& s = secs[f.sec - 1];
        if (f.end > s.data.size() || f.end - f.start < 4 || memcmp(s.data.data() + f.start, PROLOGUE, 4) != 0) continue;
        if (!sec_sym[f.sec]) sec_sym[f.sec] = add_sym(s.name, 0, (int16_t)f.sec, 0, 3);
        const uint32_t at = (uint32_t)pdata.data.size();
        put(pdata.data, f.start); put(pdata.data, f.end); put(pdata.data, (uint32_t)0);
        pdata.relocs.push_back({at, sec_sym[f.sec], REL_ADDR32NB});
        pdata.relocs.push_back({at + 4, sec_sym[f.sec], REL_ADDR32NB});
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
    if (secs.size() > 0x7FFF) return fail("too many sections");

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
