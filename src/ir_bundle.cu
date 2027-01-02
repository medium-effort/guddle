// Binary IR-bundle loader and GPU pipeline runner for direct C++ lowering.
// Bundle format (little-endian, version 2):
//   header: "GXIRBND1", version=2, num_symbols, num_functions, total_ops, reserved
//   symbol: 8 x u32 (kind, name_len, data_len, inst, size, align, flags, num_relocs)
//           followed by name bytes, data bytes and num_relocs x (u64 offset, u32 target, i32 addend)
//   function: 6 x u32 (sym, flags, num_ops, frame, ret_kind, inst)
//             followed by num_ops x (u64 lo, u64 imm) IrOp records
//   function flags: bit 0 synthetic, bit 1 ELF init_array entry, bit 2 ELF fini_array entry
#include "ir_bundle.hpp"
#include "compiler_api.hpp"
#include "optimize.hpp"

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <list>
#include <memory>
#include <mutex>
#include <new>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

struct IrBundleWorkspace::Impl {
    IrOp* d_ops = nullptr; size_t cap_ops = 0;
    FuncJob* d_jobs = nullptr; size_t cap_jobs = 0;
    IrFuncMeta* d_meta = nullptr; size_t cap_meta = 0;
    uint32_t* d_scratch = nullptr; size_t cap_scratch = 0;
    uint32_t* d_next = nullptr; size_t cap_next = 0;
    uint32_t* d_ir2b = nullptr; size_t cap_ir2b = 0;
    uint8_t* d_code = nullptr; size_t cap_code = 0;
    uint32_t* d_code_bump = nullptr; size_t cap_code_bump = 0;
    RelocRec* d_reloc = nullptr; size_t cap_reloc = 0;
    uint32_t* d_reloc_bump = nullptr; size_t cap_reloc_bump = 0;
    TuEnv* d_env = nullptr; size_t cap_env = 0;
    TypeRec* d_types = nullptr; size_t cap_types = 0;

    void release() {
        if (d_ops) { cudaFree(d_ops); d_ops = nullptr; gpu_vram_track_release(cap_ops); } cap_ops = 0;
        if (d_jobs) { cudaFree(d_jobs); d_jobs = nullptr; gpu_vram_track_release(cap_jobs); } cap_jobs = 0;
        if (d_meta) { cudaFree(d_meta); d_meta = nullptr; gpu_vram_track_release(cap_meta); } cap_meta = 0;
        if (d_scratch) { cudaFree(d_scratch); d_scratch = nullptr; gpu_vram_track_release(cap_scratch); } cap_scratch = 0;
        if (d_next) { cudaFree(d_next); d_next = nullptr; gpu_vram_track_release(cap_next); } cap_next = 0;
        if (d_ir2b) { cudaFree(d_ir2b); d_ir2b = nullptr; gpu_vram_track_release(cap_ir2b); } cap_ir2b = 0;
        if (d_code) { cudaFree(d_code); d_code = nullptr; gpu_vram_track_release(cap_code); } cap_code = 0;
        if (d_code_bump) { cudaFree(d_code_bump); d_code_bump = nullptr; gpu_vram_track_release(cap_code_bump); } cap_code_bump = 0;
        if (d_reloc) { cudaFree(d_reloc); d_reloc = nullptr; gpu_vram_track_release(cap_reloc); } cap_reloc = 0;
        if (d_reloc_bump) { cudaFree(d_reloc_bump); d_reloc_bump = nullptr; gpu_vram_track_release(cap_reloc_bump); } cap_reloc_bump = 0;
        if (d_env) { cudaFree(d_env); d_env = nullptr; gpu_vram_track_release(cap_env); } cap_env = 0;
        if (d_types) { cudaFree(d_types); d_types = nullptr; gpu_vram_track_release(cap_types); } cap_types = 0;
    }

    ~Impl() { release(); }
};

IrBundleWorkspace::~IrBundleWorkspace() { release(); }

void IrBundleWorkspace::release() {
    if (!impl) return;
    delete impl;
    impl = nullptr;
}

namespace {

struct Buf {
    std::vector<uint8_t> b;
    size_t p = 0;
    bool u32(uint32_t& v) { if (p + 4 > b.size()) return false; memcpy(&v, &b[p], 4); p += 4; return true; }
    bool u64(uint64_t& v) { if (p + 8 > b.size()) return false; memcpy(&v, &b[p], 8); p += 8; return true; }
    bool bytes(void* d, size_t n) { if (p + n > b.size()) return false; memcpy(d, &b[p], n); p += n; return true; }
    bool str(std::string& s, size_t n) {
        if (p + n > b.size()) return false;
        s.assign((const char*)&b[p], n); p += n; return true;
    }
};

struct BReloc {
    uint64_t offset = 0;
    uint32_t target = 0;
    int32_t addend = 0;
};

struct BSymbol {
    uint32_t kind = 0, inst = 0, size = 0, align = 1, flags = 0;
    std::string name;
    std::vector<uint8_t> bytes;
    std::vector<BReloc> relocs;
};

struct BFunc {
    uint32_t sym = 0, flags = 0, num_ops = 0, frame = 0, ret_kind = 0, inst = 0;
    std::vector<IrOp> ops;
};

template <typename T>
cudaError_t ensure_ws_buffer(T*& ptr, size_t& cap_bytes, size_t need_bytes) {
    if (need_bytes == 0) need_bytes = 1;
    if (ptr && cap_bytes >= need_bytes) return cudaSuccess;
    if (ptr) {
        cudaError_t e = cudaFree(ptr);
        gpu_vram_track_release(cap_bytes);
        ptr = nullptr;
        cap_bytes = 0;
        if (e != cudaSuccess) return e;
    }
    void* fresh = nullptr;
    cudaError_t e = cudaMalloc(&fresh, need_bytes);
    if (e != cudaSuccess) return e;
    gpu_vram_track_alloc(need_bytes);
    ptr = static_cast<T*>(fresh);
    cap_bytes = need_bytes;
    return cudaSuccess;
}

struct ElfSym {
    std::string name;
    uint8_t bind = 0, type = 0, other = 0;
    uint16_t shndx = 0;
    uint64_t value = 0, size = 0;
    uint32_t orig = 0xFFFFFFFFu;
};

struct RelocEntry {
    uint32_t offset = 0, sym = 0;
    uint8_t type = 0;
    int64_t addend = 0;
};

void put8(std::vector<uint8_t>& o, uint8_t v) { o.push_back(v); }
void put16(std::vector<uint8_t>& o, uint16_t v) { o.insert(o.end(), (uint8_t*)&v, (uint8_t*)&v + 2); }
void put32(std::vector<uint8_t>& o, uint32_t v) { o.insert(o.end(), (uint8_t*)&v, (uint8_t*)&v + 4); }
void put64(std::vector<uint8_t>& o, uint64_t v) { o.insert(o.end(), (uint8_t*)&v, (uint8_t*)&v + 8); }
void put64_at(uint8_t* p, size_t off, uint64_t v) { memcpy(p + off, &v, 8); }
void putstr(std::vector<uint8_t>& o, const std::string& s) { o.insert(o.end(), s.begin(), s.end()); }
void align_vec(std::vector<uint8_t>& o, size_t a) { while (o.size() % a) o.push_back(0); }

struct Shdr {
    uint32_t name = 0, type = 0;
    uint64_t flags = 0, off = 0, size = 0;
    uint32_t link = 0, info = 0;
    uint64_t align = 1, entsize = 0;
};

uint32_t add_shname(std::vector<uint8_t>& tab, const std::string& s) {
    uint32_t at = (uint32_t)tab.size();
    tab.insert(tab.end(), s.begin(), s.end());
    tab.push_back(0);
    return at;
}

bool build_elf(const std::vector<BSymbol>& syms,
               const std::vector<BFunc>& funcs,
               const std::vector<FuncJob>& jobs,
               const std::vector<uint8_t>& code_arena,
               const std::vector<RelocRec>& relocs,
               std::vector<uint8_t>& elf_out,
               std::string& err) {
    // Section contents and data-symbol placement.
    std::vector<uint8_t> rodata, data;
    uint64_t bss_size = 0, data_align = 16;
    uint64_t max_bss_align = 16;
    struct Place { uint16_t shndx = 0; uint64_t value = 0; };
    std::vector<Place> place(syms.size());
    auto align_up = [](uint64_t v, uint64_t a) -> uint64_t {
        if (a <= 1) return v;
        return (v + a - 1) / a * a;
    };
    for (size_t i = 0; i < syms.size(); i++) {
        const BSymbol& s = syms[i];
        if (s.kind == 2) { // SYM_STRING
            uint64_t a = s.align ? s.align : 1;
            rodata.resize((size_t)align_up(rodata.size(), a), 0);
            place[i] = { 2, rodata.size() };
            rodata.insert(rodata.end(), s.bytes.begin(), s.bytes.end());
            if (s.bytes.empty()) rodata.push_back(0);
        } else if (s.kind == 1) { // SYM_DATA
            if (!(s.flags & 1)) continue; // undefined external variable
            if (!s.bytes.empty()) {
                uint64_t a = s.align ? s.align : 1;
                if (a > 4096) a = 4096;
                if (a > data_align) data_align = a;
                data.resize((size_t)align_up(data.size(), a), 0);
                place[i] = { 3, data.size() };
                data.insert(data.end(), s.bytes.begin(), s.bytes.end());
            } else {
                uint64_t a = s.align ? s.align : 1;
                if (a > 4096) a = 4096;
                if (a > max_bss_align) max_bss_align = a;
                uint64_t sz = s.size ? s.size : 1;
                bss_size = align_up(bss_size, a);
                place[i] = { 4, bss_size };
                bss_size += sz;
            }
        }
    }
    align_vec(rodata, 16);

    // Function symbols map to lowered code offsets.
    std::vector<int> func_of_sym(syms.size(), -1);
    for (size_t j = 0; j < funcs.size(); j++) {
        if (funcs[j].sym < syms.size()) func_of_sym[funcs[j].sym] = (int)j;
    }
    std::vector<ElfSym> local_syms, global_syms;
    for (size_t i = 0; i < syms.size(); i++) {
        const BSymbol& s = syms[i];
        ElfSym e; e.name = s.name; e.orig = (uint32_t)i;
        if (s.kind == 0) { // SYM_FUNC
            e.type = 2; // STT_FUNC
            if (s.flags & 1) {
                int fj = func_of_sym[i];
                if (fj < 0) { err = "ir-bundle: defined function symbol has no lowered code: " + s.name; return false; }
                e.shndx = 1; e.value = jobs[(size_t)fj].code_off; e.size = jobs[(size_t)fj].code_len;
                e.bind = (s.flags & 4) ? 2 : ((s.flags & 2) ? 1 : 0);
                e.other = (s.flags & 1 && (s.flags & 8)) ? 0x80u : 0u;
            } else {
                e.shndx = 0; e.bind = 1;
            }
        } else if (s.kind == 2 || s.kind == 1) {
            e.type = 1; // STT_OBJECT
            if (s.kind == 1 && !(s.flags & 1)) {
                e.shndx = 0; e.value = 0; e.size = 0; e.bind = 1; // undefined external variable
            } else {
                e.shndx = place[i].shndx; e.value = place[i].value;
                e.size = s.kind == 2 ? s.bytes.size() : (s.size ? s.size : 1);
                if (s.kind == 2 && s.bytes.empty()) e.size = 1;
                e.bind = (s.flags & 4) ? 2 : ((s.flags & 2) ? 1 : 0);
                e.other = (s.flags & 1 && (s.flags & 8)) ? 0x80u : 0u;
            }
        } else if (s.kind == 3) { // SYM_LIBRARY
            e.type = 2; e.shndx = 0; e.bind = 1;
        } else {
            continue;
        }
        if (e.bind == 0) local_syms.push_back(e); else global_syms.push_back(e);
    }
    std::vector<ElfSym> all_syms;
    all_syms.push_back(ElfSym{ "", 0, 0, 0, 0, 0, 0, 0xFFFFFFFFu });
    for (auto& e : local_syms) all_syms.push_back(e);
    uint32_t first_global = (uint32_t)all_syms.size();
    for (auto& e : global_syms) all_syms.push_back(e);
    std::vector<uint32_t> elf_index(syms.size(), 0);
    for (uint32_t i = 1; i < all_syms.size(); i++) {
        if (all_syms[i].orig < syms.size()) elf_index[all_syms[i].orig] = i;
    }

    // Relocations for .text.
    std::vector<RelocEntry> rel_entries;
    for (size_t j = 0; j < funcs.size(); j++) {
        const FuncJob& fj = jobs[j];
        if (fj.error_code != 0) {
            err = "ir-bundle: lowering failed for function in symbol " + std::to_string(funcs[j].sym);
            return false;
        }
        for (uint32_t k = 0; k < fj.reloc_count; k++) {
            size_t idx = (size_t)fj.reloc_off + k;
            if (idx >= relocs.size()) { err = "ir-bundle: relocation index out of range"; return false; }
            const RelocRec& r = relocs[idx];
            if (r.target_kind != REL_SYM) { err = "ir-bundle: unsupported non-symbol relocation target kind"; return false; }
            if (r.target_id >= syms.size()) { err = "ir-bundle: relocation target symbol out of range"; return false; }
            RelocEntry re;
            re.offset = fj.code_off + r.offset;
            re.sym = elf_index[r.target_id];
            re.type = r.type;
            re.addend = r.addend;
            rel_entries.push_back(re);
        }
    }

    // Relocations inside .data (pointers in vtables and typeinfo records).
    std::vector<RelocEntry> rel_data_entries;
    for (size_t i = 0; i < syms.size(); i++) {
        const BSymbol& s = syms[i];
        if (s.relocs.empty()) continue;
        if (s.kind != 1 || s.bytes.empty() || place[i].shndx != 3) {
            err = "ir-bundle: data relocation on non-data symbol " + s.name;
            return false;
        }
        for (const BReloc& br : s.relocs) {
            const bool rva32 = (br.offset & (1ull << 63)) != 0;
            const uint64_t roff = br.offset & ~(1ull << 63);
            if (roff > s.bytes.size() || s.bytes.size() - roff < (rva32 ? 4u : 8u)) {
                err = "ir-bundle: data relocation out of bounds in " + s.name;
                return false;
            }
            if (br.target >= syms.size()) {
                err = "ir-bundle: data relocation target out of range in " + s.name;
                return false;
            }
            uint64_t off = place[i].value + roff;
            if (off > 0xFFFFFFFFull) { err = "ir-bundle: data section offset overflow"; return false; }
            RelocEntry re;
            re.offset = (uint32_t)off;
            re.sym = elf_index[br.target];
            re.type = rva32 ? 12u : 1u; // 12: 32-bit image-relative RVA, 1: R_X86_64_64
            re.addend = br.addend;
            rel_data_entries.push_back(re);
        }
    }
    std::vector<uint32_t> init_syms, fini_syms;
    for (size_t j = 0; j < funcs.size(); j++) {
        if (funcs[j].flags & 2) init_syms.push_back(funcs[j].sym);
        if (funcs[j].flags & 4) fini_syms.push_back(funcs[j].sym);
    }

    // String tables.
    std::vector<uint8_t> strtab(1, 0), shstrtab(1, 0);
    std::vector<uint32_t> sym_name_off(all_syms.size(), 0);
    for (size_t i = 1; i < all_syms.size(); i++) {
        sym_name_off[i] = (uint32_t)strtab.size();
        strtab.insert(strtab.end(), all_syms[i].name.begin(), all_syms[i].name.end());
        strtab.push_back(0);
    }
    uint32_t n_text = add_shname(shstrtab, ".text");
    uint32_t n_rodata = add_shname(shstrtab, ".rodata");
    uint32_t n_data = add_shname(shstrtab, ".data");
    uint32_t n_bss = add_shname(shstrtab, ".bss");
    uint32_t n_symtab = add_shname(shstrtab, ".symtab");
    uint32_t n_strtab = add_shname(shstrtab, ".strtab");
    uint32_t n_shstrtab = add_shname(shstrtab, ".shstrtab");
    uint32_t n_rela = add_shname(shstrtab, ".rela.text");
    uint32_t n_rela_data = add_shname(shstrtab, ".rela.data");
    uint32_t n_init_array = add_shname(shstrtab, ".init_array");
    uint32_t n_rela_init = add_shname(shstrtab, ".rela.init_array");
    uint32_t n_fini_array = add_shname(shstrtab, ".fini_array");
    uint32_t n_rela_fini = add_shname(shstrtab, ".rela.fini_array");

    // Assemble file layout.
    std::vector<uint8_t> img(64, 0);
    auto place_sec = [&](const std::vector<uint8_t>& src, size_t align) -> Shdr {
        align_vec(img, align);
        Shdr sh; sh.off = img.size(); sh.size = src.size(); sh.align = align;
        img.insert(img.end(), src.begin(), src.end());
        return sh;
    };
    std::vector<uint8_t> text = code_arena;
    Shdr sh_text = place_sec(text, 16); sh_text.name = n_text; sh_text.type = 1; sh_text.flags = 0x6;
    Shdr sh_rodata = place_sec(rodata, 16); sh_rodata.name = n_rodata; sh_rodata.type = 1; sh_rodata.flags = 0x2;
    Shdr sh_data = place_sec(data, (size_t)data_align); sh_data.name = n_data; sh_data.type = 1; sh_data.flags = 0x3; sh_data.align = data_align;
    Shdr sh_bss; sh_bss.name = n_bss; sh_bss.type = 8; sh_bss.flags = 0x3; sh_bss.off = img.size(); sh_bss.size = bss_size; sh_bss.align = max_bss_align;

    std::vector<uint8_t> symtab_bytes;
    for (size_t i = 0; i < all_syms.size(); i++) {
        const ElfSym& s = all_syms[i];
        put32(symtab_bytes, sym_name_off[i]);
        put8(symtab_bytes, (uint8_t)((s.bind << 4) | (s.type & 15)));
        put8(symtab_bytes, s.other);
        put16(symtab_bytes, s.shndx);
        put64(symtab_bytes, s.value);
        put64(symtab_bytes, s.size);
    }
    Shdr sh_symtab = place_sec(symtab_bytes, 8);
    sh_symtab.name = n_symtab; sh_symtab.type = 2; sh_symtab.link = 6; sh_symtab.info = first_global; sh_symtab.entsize = 24;
    Shdr sh_strtab = place_sec(strtab, 1); sh_strtab.name = n_strtab; sh_strtab.type = 3;
    Shdr sh_shstrtab = place_sec(shstrtab, 1); sh_shstrtab.name = n_shstrtab; sh_shstrtab.type = 3;

    std::vector<uint8_t> rela_bytes;
    for (const RelocEntry& r : rel_entries) {
        put64(rela_bytes, r.offset);
        put64(rela_bytes, ((uint64_t)r.sym << 32) | (uint64_t)r.type);
        put64(rela_bytes, (uint64_t)r.addend);
    }
    Shdr sh_rela = place_sec(rela_bytes, 8);
    sh_rela.name = n_rela; sh_rela.type = 4; sh_rela.link = 5; sh_rela.info = 1; sh_rela.entsize = 24;
    std::vector<uint8_t> rela_data_bytes;
    for (const RelocEntry& r : rel_data_entries) {
        put64(rela_data_bytes, r.offset);
        put64(rela_data_bytes, ((uint64_t)r.sym << 32) | (uint64_t)r.type);
        put64(rela_data_bytes, (uint64_t)r.addend);
    }
    Shdr sh_rela_data = place_sec(rela_data_bytes, 8);
    sh_rela_data.name = n_rela_data; sh_rela_data.type = 4; sh_rela_data.link = 5; sh_rela_data.info = 3; sh_rela_data.entsize = 24;

    Shdr sh_init, sh_fini;
    bool has_init = !init_syms.empty(), has_fini = !fini_syms.empty();
    uint32_t init_idx = 0, fini_idx = 0;
    auto make_array_rela = [&](const std::vector<uint32_t>& arr_syms, std::vector<RelocEntry>& out) -> bool {
        out.clear();
        for (size_t i = 0; i < arr_syms.size(); i++) {
            uint32_t s = arr_syms[i];
            if (s >= syms.size() || elf_index[s] == 0) { err = "ir-bundle: bad init/fini function symbol"; return false; }
            RelocEntry re;
            re.offset = (uint32_t)(i * 8);
            re.sym = elf_index[s];
            re.type = 1;
            re.addend = 0;
            out.push_back(re);
        }
        return true;
    };
    std::vector<RelocEntry> rel_init, rel_fini;
    if (has_init) {
        if (!make_array_rela(init_syms, rel_init)) return false;
        std::vector<uint8_t> init_bytes(init_syms.size() * 8, 0);
        sh_init = place_sec(init_bytes, 8);
        sh_init.name = n_init_array; sh_init.type = 14; sh_init.flags = 0x3; sh_init.align = 8; sh_init.entsize = 8;
    }
    if (has_fini) {
        if (!make_array_rela(fini_syms, rel_fini)) return false;
        std::vector<uint8_t> fini_bytes(fini_syms.size() * 8, 0);
        sh_fini = place_sec(fini_bytes, 8);
        sh_fini.name = n_fini_array; sh_fini.type = 15; sh_fini.flags = 0x3; sh_fini.align = 8; sh_fini.entsize = 8;
    }

    std::vector<Shdr> shs;
    shs.push_back(Shdr{});
    shs.push_back(sh_text);
    shs.push_back(sh_rodata);
    shs.push_back(sh_data);
    shs.push_back(sh_bss);
    shs.push_back(sh_symtab);
    shs.push_back(sh_strtab);
    shs.push_back(sh_shstrtab);
    shs.push_back(sh_rela);
    shs.push_back(sh_rela_data);
    if (has_init) {
        init_idx = (uint32_t)shs.size();
        shs.push_back(sh_init);
        std::vector<uint8_t> rb;
        for (const RelocEntry& r : rel_init) {
            put64(rb, r.offset); put64(rb, ((uint64_t)r.sym << 32) | (uint64_t)r.type); put64(rb, (uint64_t)r.addend);
        }
        Shdr ri = place_sec(rb, 8);
        ri.name = n_rela_init; ri.type = 4; ri.link = 5; ri.info = init_idx; ri.entsize = 24;
        shs.push_back(ri);
    }
    if (has_fini) {
        fini_idx = (uint32_t)shs.size();
        shs.push_back(sh_fini);
        std::vector<uint8_t> rb;
        for (const RelocEntry& r : rel_fini) {
            put64(rb, r.offset); put64(rb, ((uint64_t)r.sym << 32) | (uint64_t)r.type); put64(rb, (uint64_t)r.addend);
        }
        Shdr ri = place_sec(rb, 8);
        ri.name = n_rela_fini; ri.type = 4; ri.link = 5; ri.info = fini_idx; ri.entsize = 24;
        shs.push_back(ri);
    }
    align_vec(img, 8);
    uint64_t shoff = img.size();
    for (const Shdr& s : shs) {
        put32(img, s.name); put32(img, s.type); put64(img, s.flags);
        put64(img, 0); put64(img, s.off); put64(img, s.size);
        put32(img, s.link); put32(img, s.info); put64(img, s.align); put64(img, s.entsize);
    }
    // ELF64 header.
    uint8_t* h = img.data();
    memset(h, 0, 64);
    h[0] = 0x7f; h[1] = 'E'; h[2] = 'L'; h[3] = 'F';
    h[4] = 2; h[5] = 1; h[6] = 1;
    h[16] = 1; h[17] = 0;       // ET_REL
    h[18] = 62; h[19] = 0;      // EM_X86_64
    h[20] = 1; h[21] = 0;       // EV_CURRENT
    put64_at(h, 40, shoff);
    h[52] = 64; h[53] = 0;      // ehsize
    h[58] = 64; h[59] = 0;      // shentsize
    h[60] = (uint8_t)(shs.size() & 0xFF); h[61] = (uint8_t)(shs.size() >> 8);
    h[62] = 7; h[63] = 0;       // shstrndx
    elf_out.swap(img);
    return true;
}

} // namespace


namespace {

// ---------------------------------------------------------------------------
// Host-only bounded memo for compiled weak/COMDAT functions.
// ---------------------------------------------------------------------------
struct ComdatMemoKey {
    uint64_t h1 = 0, h2 = 0;
    uint32_t nops = 0;
    uint32_t token_count = 0;
    uint32_t frame = 0;
    uint32_t ret_kind = 0;
    uint32_t pass_mask = 0;
    bool operator==(const ComdatMemoKey& o) const {
        return h1 == o.h1 && h2 == o.h2 && nops == o.nops && token_count == o.token_count &&
               frame == o.frame && ret_kind == o.ret_kind && pass_mask == o.pass_mask;
    }
};

struct ComdatMemoKeyHash {
    size_t operator()(const ComdatMemoKey& k) const {
        uint64_t h = k.h1 ^ (k.h2 + 0x9e3779b97f4a7c15ULL + (k.h1 << 6) + (k.h1 >> 2));
        h ^= (uint64_t)k.nops * 0xbf58476d1ce4e5b9ULL;
        h ^= (uint64_t)k.token_count + (uint64_t)k.frame * 31u + (uint64_t)k.ret_kind * 131u +
             (uint64_t)k.pass_mask * 131071u;
        return (size_t)(h ^ (h >> 32));
    }
};

struct ComdatMemoReloc {
    uint32_t offset = 0;
    int32_t addend = 0;
    uint8_t type = 0;
    uint8_t target_kind = 0;
    uint32_t target_token = 0;
};

struct ComdatMemoEntry {
    std::vector<uint8_t> code;
    std::vector<ComdatMemoReloc> relocs;
    uint32_t token_count = 0;
};

static std::string memo_env_lower(const char* name) {
    const char* raw = getenv(name);
    if (!raw) return {};
    std::string v;
    for (const char* p = raw; *p; ++p) {
        char c = *p;
        if (c >= 'A' && c <= 'Z') c = (char)(c - 'A' + 'a');
        if (c != ' ' && c != '\t' && c != '\r' && c != '\n') v.push_back(c);
    }
    return v;
}

static bool memo_env_disabled() {
    const std::string v = memo_env_lower("GPU2EXE_COMDAT_MEMO");
    return v == "0" || v == "false" || v == "off" || v == "no" || v == "disable" || v == "disabled";
}

static bool memo_stats_enabled() {
    const std::string v = memo_env_lower("GPU2EXE_COMDAT_MEMO_STATS");
    return !(v.empty() || v == "0" || v == "false" || v == "off" || v == "no" || v == "disable" || v == "disabled");
}

static size_t memo_budget_bytes() {
    const char* raw = getenv("GPU2EXE_COMDAT_MEMO_MB");
    long mb = 64;
    if (raw && *raw) {
        char* endp = nullptr;
        const long v = strtol(raw, &endp, 10);
        if (endp && endp != raw && *endp == '\0' && v > 0) mb = v;
    }
    if (mb > 1024) mb = 1024;
    if (mb < 1) mb = 1;
    return (size_t)mb * 1024u * 1024u;
}

} // namespace

struct IrBundleMemo::Impl {
    struct Node {
        ComdatMemoKey key;
        std::shared_ptr<const ComdatMemoEntry> entry;
        size_t bytes = 0;
    };
    struct Snapshot {
        uint64_t hits = 0, misses = 0, inserts = 0, evictions = 0;
        size_t entries = 0, bytes = 0;
    };

    bool enabled = false;
    size_t max_bytes = 64u << 20;
    size_t max_entries = 65536;
    size_t total_bytes = 0;
    uint64_t hits = 0, misses = 0, inserts = 0, evictions = 0;
    std::mutex mu;
    std::list<Node> lru;
    std::unordered_map<ComdatMemoKey, std::list<Node>::iterator, ComdatMemoKeyHash> map;

    std::shared_ptr<const ComdatMemoEntry> get(const ComdatMemoKey& key) {
        std::lock_guard<std::mutex> lock(mu);
        auto it = map.find(key);
        if (it == map.end()) {
            ++misses;
            return {};
        }
        ++hits;
        lru.splice(lru.begin(), lru, it->second);
        return it->second->entry;
    }

    void put(const ComdatMemoKey& key, ComdatMemoEntry&& entry) {
        if (!enabled || max_entries == 0) return;
        const size_t bytes = sizeof(ComdatMemoEntry) + entry.code.size() +
                             entry.relocs.size() * sizeof(ComdatMemoReloc) +
                             sizeof(Node) + sizeof(ComdatMemoKey) + 96u;
        if (bytes > max_bytes) return;
        std::lock_guard<std::mutex> lock(mu);
        if (map.find(key) != map.end()) return;
        while (!lru.empty() && (total_bytes + bytes > max_bytes || lru.size() >= max_entries)) {
            auto last = lru.end();
            --last;
            total_bytes -= last->bytes;
            map.erase(last->key);
            lru.erase(last);
            ++evictions;
        }
        std::shared_ptr<const ComdatMemoEntry> ptr = std::make_shared<ComdatMemoEntry>(std::move(entry));
        lru.push_front(Node{key, ptr, bytes});
        map.emplace(key, lru.begin());
        total_bytes += bytes;
        ++inserts;
    }

    void clear() {
        std::lock_guard<std::mutex> lock(mu);
        map.clear();
        lru.clear();
        total_bytes = 0;
        hits = misses = inserts = evictions = 0;
    }

    Snapshot snapshot() {
        std::lock_guard<std::mutex> lock(mu);
        return Snapshot{hits, misses, inserts, evictions, lru.size(), total_bytes};
    }
};

IrBundleMemo::IrBundleMemo() : impl(new Impl()) {
    impl->enabled = !memo_env_disabled();
    impl->max_bytes = memo_budget_bytes();
    impl->max_entries = 65536;
}

IrBundleMemo::~IrBundleMemo() {
    delete impl;
    impl = nullptr;
}

void IrBundleMemo::clear() {
    if (impl) impl->clear();
}

bool IrBundleMemo::enabled() const {
    return impl && impl->enabled;
}

namespace {

// Upper bound on ops across one bundle or one compile wave. Keeps arena sizing
// (ops * 64 + 4096) comfortably inside 32-bit device buffer capacities.
constexpr size_t kMaxTotalOps = 1u << 25;

struct ParsedIrBundleBatch {
    std::vector<BSymbol> syms;
    std::vector<BFunc> funcs;
    std::vector<IrOp> ops;
    std::vector<FuncJob> jobs;
    std::vector<IrFuncMeta> metas;
    size_t sym_base = 0;
    size_t job_base = 0;
    size_t op_base = 0;
    bool included = false;
};

bool parse_bundle_for_batch(const std::string& path, ParsedIrBundleBatch& out, std::string& err) {
    std::ifstream in(path, std::ios::binary);
    if (!in) { err = "ir-bundle: cannot open " + path; return false; }
    Buf buf;
    in.seekg(0, std::ios::end);
    std::streamoff sz = in.tellg();
    if (sz <= 0) { err = "ir-bundle: empty file " + path; return false; }
    in.seekg(0, std::ios::beg);
    buf.b.resize((size_t)sz);
    if (!in.read((char*)buf.b.data(), sz)) { err = "ir-bundle: cannot read " + path; return false; }

    char magic[8] = {};
    if (!buf.bytes(magic, 8) || memcmp(magic, "GXIRBND1", 8) != 0) { err = "ir-bundle: bad magic"; return false; }
    uint32_t version = 0, nsyms = 0, nfuncs = 0, total_ops = 0, reserved = 0;
    if (!buf.u32(version) || version != 2) { err = "ir-bundle: unsupported version"; return false; }
    if (!buf.u32(nsyms) || !buf.u32(nfuncs) || !buf.u32(total_ops) || !buf.u32(reserved)) { err = "ir-bundle: truncated header"; return false; }
    if (nsyms > 1000000u || nfuncs > 1000000u || total_ops > (uint32_t)kMaxTotalOps) { err = "ir-bundle: unreasonable sizes"; return false; }

    out.syms.resize(nsyms);
    for (uint32_t i = 0; i < nsyms; i++) {
        uint32_t kind, name_len, data_len, inst, size, align, flags, res;
        if (!buf.u32(kind) || !buf.u32(name_len) || !buf.u32(data_len) || !buf.u32(inst) ||
            !buf.u32(size) || !buf.u32(align) || !buf.u32(flags) || !buf.u32(res)) {
            err = "ir-bundle: truncated symbol record"; return false;
        }
        if (name_len > (1u << 20) || data_len > (1u << 26)) { err = "ir-bundle: symbol string too large"; return false; }
        BSymbol& s = out.syms[i];
        if (res > 1000000u) { err = "ir-bundle: too many data relocations"; return false; }
        s.kind = kind; s.inst = inst; s.size = size; s.align = align; s.flags = flags;
        if (!buf.str(s.name, name_len)) { err = "ir-bundle: truncated symbol name"; return false; }
        s.bytes.resize(data_len);
        if (data_len && !buf.bytes(s.bytes.data(), data_len)) { err = "ir-bundle: truncated symbol data"; return false; }
        s.relocs.resize(res);
        for (uint32_t k = 0; k < res; k++) {
            uint64_t off = 0; uint32_t tgt = 0, add = 0;
            if (!buf.u64(off) || !buf.u32(tgt) || !buf.u32(add)) { err = "ir-bundle: truncated data relocation"; return false; }
            BReloc& br = s.relocs[k];
            br.offset = off; br.target = tgt; br.addend = (int32_t)add;
        }
    }
    out.funcs.resize(nfuncs);
    out.ops.reserve(total_ops);
    out.jobs.resize(nfuncs);
    out.metas.resize(nfuncs);
    if (nfuncs) {
        memset(out.jobs.data(), 0, out.jobs.size() * sizeof(FuncJob));
        memset(out.metas.data(), 0, out.metas.size() * sizeof(IrFuncMeta));
    }
    size_t cumulative_ops = 0;
    for (uint32_t i = 0; i < nfuncs; i++) {
        uint32_t sym = 0, flags = 0, num_ops = 0, frame = 0, ret_kind = 0, inst = 0;
        if (!buf.u32(sym) || !buf.u32(flags) || !buf.u32(num_ops) || !buf.u32(frame) ||
            !buf.u32(ret_kind) || !buf.u32(inst)) {
            err = "ir-bundle: truncated function record"; return false;
        }
        if (num_ops > total_ops) { err = "ir-bundle: function op count too large"; return false; }
        if (cumulative_ops > (size_t)total_ops - num_ops || cumulative_ops + num_ops > kMaxTotalOps) {
            err = "ir-bundle: total op count too large"; return false;
        }
        cumulative_ops += num_ops;
        if (out.ops.size() + num_ops > 0xFFFFFFFFu) { err = "ir-bundle: too many ops"; return false; }
        BFunc& f = out.funcs[i];
        f.sym = sym; f.flags = flags; f.num_ops = num_ops; f.frame = frame; f.ret_kind = ret_kind; f.inst = inst;
        FuncJob& job = out.jobs[i];
        job.tu_id = 0;
        job.sym_id = sym;
        job.func_flags = 0;
        job.type_id = ret_kind == 1 ? 3u : (ret_kind == 3 ? 5u : 4u);
        IrFuncMeta& fm = out.metas[i];
        fm.ir_off = (uint32_t)out.ops.size();
        fm.ir_len = num_ops;
        fm.used_callee_mask = 0; fm.used_xmm = 0; fm.callee_save_base = 0;
        for (uint32_t k = 0; k < num_ops; k++) {
            uint64_t lo = 0, imm = 0;
            if (!buf.u64(lo) || !buf.u64(imm)) { err = "ir-bundle: truncated op"; return false; }
            IrOp o;
            o.op = (uint8_t)(lo & 0xFF); o.r1 = (uint8_t)((lo >> 8) & 0xFF); o.r2 = (uint8_t)((lo >> 16) & 0xFF);
            o.flags = (uint8_t)((lo >> 24) & 0xFF); o.aux = (uint32_t)(lo >> 32); o.imm = imm;
            out.ops.push_back(o);
        }
    }
    if (buf.p != buf.b.size()) { err = "ir-bundle: trailing bytes"; return false; }
    if (out.ops.empty()) { err = "ir-bundle: no functions"; return false; }
    return true;
}

bool rewrite_bundle_symbol_ids(ParsedIrBundleBatch& pb, size_t sym_base, std::string& err) {
    const size_t nsyms = pb.syms.size();
    for (IrOp& o : pb.ops) {
        if (o.op == IR_CALL_SYM || o.op == IR_MOV_RIP_GOT || o.op == IR_MOV_SYM_32S) {
            if (o.imm >= nsyms) { err = "ir-bundle: symbol id out of range"; return false; }
            if (sym_base + (size_t)o.imm >= (size_t)MAX_SYMBOL) { err = "ir-bundle: symbol id overflow"; return false; }
            o.imm += sym_base;
        } else if (o.op == IR_LEA_RIP_RELOC) {
            if ((uint32_t)o.r2 == (uint32_t)REL_SYM) {
                if (o.imm >= nsyms) { err = "ir-bundle: symbol id out of range"; return false; }
                if (sym_base + (size_t)o.imm >= (size_t)MAX_SYMBOL) { err = "ir-bundle: symbol id overflow"; return false; }
                o.imm += sym_base;
            }
        } else if (ir_has_address(o.op) && (o.aux & MEM_SYMBOL)) {
            const uint32_t kind = (o.aux >> 27) & 3u;
            if (kind == (uint32_t)REL_SYM) {
                uint32_t id = o.aux & (MAX_SYMBOL - 1u);
                if ((size_t)id >= nsyms) { err = "ir-bundle: symbol id out of range"; return false; }
                if (sym_base + (size_t)id >= (size_t)MAX_SYMBOL) { err = "ir-bundle: symbol id overflow"; return false; }
                o.aux = (o.aux & ~(uint32_t)(MAX_SYMBOL - 1u)) | (uint32_t)((size_t)id + sym_base);
            }
        }
    }
    return true;
}

// ---------------------------------------------------------------------------
// Canonical key for a weak/COMDAT function: normalized IR body plus symbol
// descriptors and target/pass namespace.
// ---------------------------------------------------------------------------
struct Hash128 {
    uint64_t a = 14695981039346656037ULL;
    uint64_t b = 14695981039346656037ULL ^ 0x9e3779b97f4a7c15ULL;
};

static uint64_t memo_hash_mix(uint64_t h, uint64_t v) {
    h ^= v;
    h *= 1099511628211ULL;
    h ^= h >> 32;
    return h;
}

static void memo_hash_u64(Hash128& h, uint64_t v) {
    h.a = memo_hash_mix(h.a, v);
    h.b = memo_hash_mix(h.b, v ^ 0x517cc1b727220a95ULL);
}

static void memo_hash_str(Hash128& h, const std::string& s) {
    memo_hash_u64(h, (uint64_t)s.size());
    for (size_t i = 0; i < s.size(); ++i) memo_hash_u64(h, (uint8_t)s[i]);
}

struct CanonicalFunc {
    bool cacheable = false;
    ComdatMemoKey key{};
    std::vector<uint32_t> token_sym_ids;
    std::unordered_map<uint32_t, uint32_t> sym_to_token;
};

static bool canonicalize_weak_function(const ParsedIrBundleBatch& pb, size_t func_index, uint32_t pass_mask,
                                       CanonicalFunc& out) {
    out = CanonicalFunc{};
    if (func_index >= pb.funcs.size() || func_index >= pb.metas.size()) return false;
    const BFunc& f = pb.funcs[func_index];
    if (f.sym >= pb.syms.size()) return false;
    const BSymbol& fsym = pb.syms[f.sym];
    if (fsym.kind != 0 || !(fsym.flags & 1) || !(fsym.flags & 4)) return false;
    const IrFuncMeta& fm = pb.metas[func_index];
    if ((size_t)fm.ir_off > pb.ops.size() || (size_t)fm.ir_len > pb.ops.size() - fm.ir_off) return false;

    Hash128 hh;
    memo_hash_u64(hh, 0x434f4d4441544d31ULL); // memo key format tag/version
    memo_hash_u64(hh, (uint64_t)fm.ir_len);
    memo_hash_u64(hh, (uint64_t)f.frame);
    memo_hash_u64(hh, (uint64_t)f.ret_kind);
    memo_hash_u64(hh, (uint64_t)pass_mask);

    uint32_t local_ordinal = 0;
    auto token_for = [&](uint32_t sid, uint32_t& tok_out) -> bool {
        if ((size_t)sid >= pb.syms.size()) return false;
        auto it = out.sym_to_token.find(sid);
        if (it != out.sym_to_token.end()) { tok_out = it->second; return true; }
        const BSymbol& bs = pb.syms[sid];
        const uint32_t tok = (uint32_t)out.token_sym_ids.size();
        if (tok >= MAX_SYMBOL) return false;
        const bool global = (bs.flags & 6u) != 0;
        memo_hash_u64(hh, global ? 0x47ULL : 0x4cULL);
        memo_hash_u64(hh, (uint64_t)bs.kind);
        if (global) memo_hash_str(hh, bs.name);
        else memo_hash_u64(hh, (uint64_t)local_ordinal++);
        out.token_sym_ids.push_back(sid);
        out.sym_to_token.emplace(sid, tok);
        tok_out = tok;
        return true;
    };

    for (uint32_t i = 0; i < fm.ir_len; ++i) {
        IrOp o = pb.ops[(size_t)fm.ir_off + i];
        if (o.op == IR_INLINE_ASM || o.op == IR_CLABEL || o.op == IR_ASM_BARRIER || o.op == IR_RAW_BYTES) return false;
        if (o.op == IR_CALL_SYM || o.op == IR_MOV_RIP_GOT || o.op == IR_MOV_SYM_32S) {
            if (o.imm >= (uint64_t)pb.syms.size()) return false;
            uint32_t tok = 0;
            if (!token_for((uint32_t)o.imm, tok)) return false;
            o.imm = (uint64_t)tok;
        } else if (o.op == IR_LEA_RIP_RELOC) {
            if ((uint32_t)o.r2 != (uint32_t)REL_SYM) return false;
            if (o.imm >= (uint64_t)pb.syms.size()) return false;
            uint32_t tok = 0;
            if (!token_for((uint32_t)o.imm, tok)) return false;
            o.imm = (uint64_t)tok;
        } else if (ir_has_address(o.op) && (o.aux & MEM_SYMBOL)) {
            const uint32_t kind = (o.aux >> 27) & 3u;
            if (kind != (uint32_t)REL_SYM) return false;
            const uint32_t sid = o.aux & (MAX_SYMBOL - 1u);
            if ((size_t)sid >= pb.syms.size()) return false;
            uint32_t tok = 0;
            if (!token_for(sid, tok)) return false;
            o.aux = (o.aux & ~(uint32_t)(MAX_SYMBOL - 1u)) | tok;
        }
        const uint64_t lo = (uint64_t)o.op | ((uint64_t)o.r1 << 8) | ((uint64_t)o.r2 << 16) |
                            ((uint64_t)o.flags << 24) | ((uint64_t)o.aux << 32);
        memo_hash_u64(hh, lo);
        memo_hash_u64(hh, o.imm);
    }
    memo_hash_u64(hh, (uint64_t)out.token_sym_ids.size());
    out.key.h1 = hh.a;
    out.key.h2 = hh.b;
    out.key.nops = fm.ir_len;
    out.key.token_count = (uint32_t)out.token_sym_ids.size();
    out.key.frame = f.frame;
    out.key.ret_kind = f.ret_kind;
    out.key.pass_mask = pass_mask;
    out.cacheable = true;
    return true;
}

struct FuncPlan {
    size_t bi = 0;
    size_t lj = 0;
    int kind = 0; // 0 raw miss, 1 cacheable miss representative, 2 pending duplicate, 3 cache hit
    int rep = -1;
    int job_index = -1;
    bool failed = false;
    int backend_code = 0;
    std::string error;
    CanonicalFunc canon;
    std::shared_ptr<const ComdatMemoEntry> hit;
    std::vector<uint8_t> out_code;
    std::vector<RelocRec> out_relocs;
    std::vector<ComdatMemoReloc> canonical_relocs;
};

struct BundleWork {
    size_t sym_base = 0;
    bool failed = false;
    std::string error;
    std::vector<int> plan_of_func;
};

static bool materialize_cached_entry(const FuncPlan& fp, const ComdatMemoEntry& entry,
                                     std::vector<RelocRec>& relocs_out) {
    if (entry.token_count != (uint32_t)fp.canon.token_sym_ids.size()) return false;
    relocs_out.clear();
    relocs_out.reserve(entry.relocs.size());
    for (const ComdatMemoReloc& cr : entry.relocs) {
        if (cr.target_token >= fp.canon.token_sym_ids.size()) return false;
        if (cr.target_kind != (uint8_t)REL_SYM) return false;
        RelocRec r{};
        r.offset = cr.offset;
        r.target_id = fp.canon.token_sym_ids[cr.target_token];
        r.addend = cr.addend;
        r.type = cr.type;
        r.target_kind = cr.target_kind;
        relocs_out.push_back(r);
    }
    return true;
}

static bool ir_bundle_compile_impl(const std::vector<std::string>& paths,
                                   std::vector<std::vector<uint8_t>>& elf_outs,
                                   std::vector<std::string>& errs_out,
                                   IrBundleWorkspace* workspace,
                                   IrBundleMemo* memo) {
    const size_t n = paths.size();
    elf_outs.assign(n, {});
    errs_out.assign(n, {});
    if (n == 0) return true;

    IrBundleMemo::Impl* memo_impl = (memo && memo->impl && memo->impl->enabled) ? memo->impl : nullptr;
    const bool memo_on = memo_impl != nullptr;
    const bool stats_on = memo_on && memo_stats_enabled();
    const uint32_t pass_mask = [] {
        const char* only = getenv("GPU2EXE_PASSES");
        return only ? (uint32_t)atoi(only) : 1023u;
    }();
    IrBundleMemo::Impl::Snapshot stats_before{};
    if (stats_on) stats_before = memo_impl->snapshot();

    auto print_stats = [&]() {
        if (!stats_on || !memo_impl) return;
        const IrBundleMemo::Impl::Snapshot after = memo_impl->snapshot();
        fprintf(stderr, "[comdat-memo] hits=%llu misses=%llu inserts=%llu evictions=%llu entries=%zu bytes=%zu\n",
                (unsigned long long)(after.hits - stats_before.hits),
                (unsigned long long)(after.misses - stats_before.misses),
                (unsigned long long)(after.inserts - stats_before.inserts),
                (unsigned long long)(after.evictions - stats_before.evictions),
                after.entries, after.bytes);
        fflush(stderr);
    };

    std::vector<ParsedIrBundleBatch> parsed(n);
    std::vector<size_t> valid;
    for (size_t i = 0; i < n; ++i) {
        std::string perr;
        if (!parse_bundle_for_batch(paths[i], parsed[i], perr)) {
            errs_out[i] = perr;
            continue;
        }
        valid.push_back(i);
    }
    if (valid.empty()) {
        print_stats();
        return true;
    }

    std::vector<BundleWork> work(n);
    std::vector<FuncPlan> plans;
    for (size_t idx : valid) {
        BundleWork& bw = work[idx];
        ParsedIrBundleBatch& pb = parsed[idx];
        bw.plan_of_func.assign(pb.funcs.size(), -1);
        for (size_t lj = 0; lj < pb.funcs.size(); ++lj) {
            const int pi = (int)plans.size();
            plans.emplace_back();
            plans[pi].bi = idx;
            plans[pi].lj = lj;
            bw.plan_of_func[lj] = pi;
            if (!memo_on) {
                plans[pi].kind = 0;
                continue;
            }
            CanonicalFunc cf;
            if (!canonicalize_weak_function(pb, lj, pass_mask, cf)) {
                plans[pi].kind = 0;
                continue;
            }
            auto entry = memo_impl->get(cf.key);
            if (entry && entry->token_count == (uint32_t)cf.token_sym_ids.size()) {
                plans[pi].kind = 3;
                plans[pi].hit = entry;
                plans[pi].canon = std::move(cf);
                continue;
            }
            plans[pi].kind = 1;
            plans[pi].canon = std::move(cf);
        }
    }

    // Assign global symbol ranges and rewrite ids for every bundle that needs GPU work.
    size_t sym_base = 0;
    for (size_t idx : valid) {
        BundleWork& bw = work[idx];
        bool needs_gpu = false;
        for (int pi : bw.plan_of_func) {
            if (plans[pi].kind != 3) { needs_gpu = true; break; }
        }
        if (!needs_gpu) continue;
        ParsedIrBundleBatch& pb = parsed[idx];
        if (pb.syms.size() > (size_t)MAX_SYMBOL || sym_base + pb.syms.size() > (size_t)MAX_SYMBOL) {
            bw.failed = true;
            bw.error = "ir-bundle: symbol table too large for server batch";
            errs_out[idx] = bw.error;
            continue;
        }
        std::string rerr;
        if (!rewrite_bundle_symbol_ids(pb, sym_base, rerr)) {
            bw.failed = true;
            bw.error = rerr;
            errs_out[idx] = rerr;
            continue;
        }
        bw.sym_base = sym_base;
        sym_base += pb.syms.size();
    }

    // Group identical cacheable misses in this wave onto one representative job.
    std::unordered_map<ComdatMemoKey, int, ComdatMemoKeyHash> pending;
    if (memo_on) {
        for (size_t idx : valid) {
            if (work[idx].failed) continue;
            for (int pi : work[idx].plan_of_func) {
                if (plans[pi].kind != 1) continue;
                auto it = pending.find(plans[pi].canon.key);
                if (it != pending.end()) {
                    plans[pi].kind = 2;
                    plans[pi].rep = it->second;
                } else {
                    pending.emplace(plans[pi].canon.key, pi);
                }
            }
        }
    }

    std::vector<IrOp> all_ops;
    std::vector<FuncJob> all_jobs;
    std::vector<IrFuncMeta> all_metas;
    for (size_t idx : valid) {
        BundleWork& bw = work[idx];
        if (bw.failed) continue;
        ParsedIrBundleBatch& pb = parsed[idx];
        for (size_t lj = 0; lj < pb.funcs.size(); ++lj) {
            const int pi = bw.plan_of_func[lj];
            FuncPlan& fp = plans[pi];
            if (fp.kind != 0 && fp.kind != 1) continue;
            const IrFuncMeta& fm = pb.metas[lj];
            if ((size_t)fm.ir_off > pb.ops.size() || (size_t)fm.ir_len > pb.ops.size() - fm.ir_off ||
                all_ops.size() > kMaxTotalOps || (size_t)fm.ir_len > kMaxTotalOps - all_ops.size() ||
                all_jobs.size() + 1 > 0xFFFFFFFFu || all_metas.size() + 1 > 0xFFFFFFFFu) {
                bw.failed = true;
                bw.error = "ir-bundle: server batch is too large";
                if (errs_out[idx].empty()) errs_out[idx] = bw.error;
                break;
            }
            IrFuncMeta outm = fm;
            outm.ir_off = (uint32_t)all_ops.size();
            const size_t copy_start = (size_t)fm.ir_off;
            all_ops.insert(all_ops.end(), pb.ops.begin() + copy_start,
                           pb.ops.begin() + copy_start + fm.ir_len);
            fp.job_index = (int)all_jobs.size();
            all_jobs.push_back(pb.jobs[lj]);
            all_metas.push_back(outm);
        }
    }

    bool wave_failed = false;
    uint32_t code_used = 0, reloc_used = 0;
    std::vector<FuncJob> out_jobs;
    std::vector<uint8_t> code_arena;
    std::vector<RelocRec> relocs;

    if (!all_jobs.empty()) {
        const uint32_t nfuncs = (uint32_t)all_jobs.size();
        const uint32_t nuse = (uint32_t)all_ops.size();
        IrBundleWorkspace::Impl local_impl;
        IrBundleWorkspace::Impl* ws = &local_impl;
        if (!workspace || !workspace->impl) {
            cudaError_t ce = cudaFree(0);
            if (ce != cudaSuccess) {
                const std::string msg = std::string("ir-bundle: CUDA init failed: ") + cudaGetErrorString(ce);
                for (size_t idx : valid) if (!work[idx].failed && errs_out[idx].empty()) errs_out[idx] = msg;
                print_stats();
                return false;
            }
            if (workspace) {
                workspace->impl = new (std::nothrow) IrBundleWorkspace::Impl();
                if (!workspace->impl) {
                    const std::string msg = "ir-bundle: out of memory";
                    for (size_t idx : valid) if (!work[idx].failed && errs_out[idx].empty()) errs_out[idx] = msg;
                    print_stats();
                    return false;
                }
                ws = workspace->impl;
            }
        } else {
            ws = workspace->impl;
        }
        IrOp*& d_ops = ws->d_ops; FuncJob*& d_jobs = ws->d_jobs; IrFuncMeta*& d_meta = ws->d_meta;
        uint32_t*& d_scratch = ws->d_scratch; uint32_t*& d_next = ws->d_next; uint32_t*& d_ir2b = ws->d_ir2b;
        uint8_t*& d_code = ws->d_code; uint32_t*& d_code_bump = ws->d_code_bump;
        RelocRec*& d_reloc = ws->d_reloc; uint32_t*& d_reloc_bump = ws->d_reloc_bump;
        TuEnv*& d_env = ws->d_env; TypeRec*& d_types = ws->d_types;
        size_t scratch_words = (size_t)nuse + 32u;
        std::string cuda_err;
        auto ck = [&](cudaError_t e, const char* what) -> bool {
            if (e == cudaSuccess) return true;
            cuda_err = std::string("ir-bundle: CUDA ") + what + ": " + cudaGetErrorString(e);
            return false;
        };
        auto fail_wave = [&](const std::string& msg) -> bool {
            wave_failed = true;
            for (size_t idx : valid) {
                if (!work[idx].failed && errs_out[idx].empty()) errs_out[idx] = msg;
            }
            print_stats();
            return false;
        };
        if (all_ops.size() > kMaxTotalOps) {
            fail_wave("ir-bundle: total op count exceeds safe arena limit");
            return false;
        }
        const size_t code_bytes = std::max<size_t>(1u << 20, all_ops.size() * 64u + 4096u);
        const size_t reloc_count = std::max<size_t>(4096u, all_ops.size() * 2u + 64u);
        if (code_bytes > 0xFFFFFFFFu || reloc_count > 0xFFFFFFFFu) {
            fail_wave("ir-bundle: arena capacity overflow");
            return false;
        }
        const uint32_t code_cap = (uint32_t)code_bytes;
        const uint32_t reloc_cap = (uint32_t)reloc_count;
        if (!ck(ensure_ws_buffer(d_ops, ws->cap_ops, all_ops.size() * sizeof(IrOp)), "alloc ops") ||
            !ck(ensure_ws_buffer(d_jobs, ws->cap_jobs, all_jobs.size() * sizeof(FuncJob)), "alloc jobs") ||
            !ck(ensure_ws_buffer(d_meta, ws->cap_meta, all_metas.size() * sizeof(IrFuncMeta)), "alloc meta") ||
            !ck(ensure_ws_buffer(d_scratch, ws->cap_scratch, scratch_words * sizeof(uint32_t)), "alloc scratch") ||
            !ck(ensure_ws_buffer(d_next, ws->cap_next, sizeof(uint32_t)), "alloc next") ||
            !ck(ensure_ws_buffer(d_ir2b, ws->cap_ir2b, (size_t)nuse * sizeof(uint32_t)), "alloc ir2b") ||
            !ck(ensure_ws_buffer(d_code, ws->cap_code, code_cap), "alloc code") ||
            !ck(ensure_ws_buffer(d_code_bump, ws->cap_code_bump, sizeof(uint32_t)), "alloc code bump") ||
            !ck(ensure_ws_buffer(d_reloc, ws->cap_reloc, (size_t)reloc_cap * sizeof(RelocRec)), "alloc relocs") ||
            !ck(ensure_ws_buffer(d_reloc_bump, ws->cap_reloc_bump, sizeof(uint32_t)), "alloc reloc bump") ||
            !ck(ensure_ws_buffer(d_types, ws->cap_types, 6 * sizeof(TypeRec)), "alloc types") ||
            !ck(ensure_ws_buffer(d_env, ws->cap_env, sizeof(TuEnv)), "alloc env")) {
            fail_wave(cuda_err);
            return false;
        }

        TypeRec htypes[6];
        memset(htypes, 0, sizeof htypes);
        htypes[0].kind = TY_VOID; htypes[1].kind = TY_I32; htypes[2].kind = TY_F64;
        htypes[3].base = 0; htypes[4].base = 1; htypes[5].base = 2;
        TuEnv henv; memset(&henv, 0, sizeof henv);
        henv.types = d_types; henv.num_types = 6; henv.max_types = 6; henv.num_syms = 0;

        if (!ck(cudaMemcpy(d_ops, all_ops.data(), all_ops.size() * sizeof(IrOp), cudaMemcpyHostToDevice), "copy ops") ||
            !ck(cudaMemcpy(d_jobs, all_jobs.data(), all_jobs.size() * sizeof(FuncJob), cudaMemcpyHostToDevice), "copy jobs") ||
            !ck(cudaMemcpy(d_meta, all_metas.data(), all_metas.size() * sizeof(IrFuncMeta), cudaMemcpyHostToDevice), "copy meta") ||
            !ck(cudaMemcpy(d_types, htypes, sizeof htypes, cudaMemcpyHostToDevice), "copy types") ||
            !ck(cudaMemcpy(d_env, &henv, sizeof henv, cudaMemcpyHostToDevice), "copy env")) {
            fail_wave(cuda_err);
            return false;
        }

        uint32_t blocks = 4;
        if (!ck(cudaMemset(d_next, 0, sizeof(uint32_t)), "memset next") ||
            !ck(cudaMemset(d_scratch, 0, scratch_words * sizeof(uint32_t)), "memset scratch") ||
            !ck(cudaMemset(d_ir2b, 0, (size_t)nuse * sizeof(uint32_t)), "memset ir2b")) {
            fail_wave(cuda_err);
            return false;
        }
        optimize_functions(d_jobs, nullptr, d_env, nfuncs, d_next, d_ops, d_meta, d_scratch, blocks);
        if (!ck(cudaGetLastError(), "optimize launch") || !ck(cudaDeviceSynchronize(), "optimize sync")) {
            fail_wave(cuda_err);
            return false;
        }

        if (!ck(cudaMemset(d_next, 0, sizeof(uint32_t)), "memset next") ||
            !ck(cudaMemset(d_code_bump, 0, sizeof(uint32_t)), "memset code bump") ||
            !ck(cudaMemset(d_reloc_bump, 0, sizeof(uint32_t)), "memset reloc bump") ||
            !ck(cudaMemset(d_code, 0, code_cap), "memset code")) {
            fail_wave(cuda_err);
            return false;
        }
        lower_functions(d_jobs, nullptr, nfuncs, d_next, d_ops, d_meta, d_ir2b, d_code, d_code_bump,
                        code_cap, d_reloc, d_reloc_bump, reloc_cap, blocks);
        if (!ck(cudaGetLastError(), "lower launch") || !ck(cudaDeviceSynchronize(), "lower sync")) {
            fail_wave(cuda_err);
            return false;
        }

        out_jobs.resize(nfuncs);
        if (!ck(cudaMemcpy(out_jobs.data(), d_jobs, out_jobs.size() * sizeof(FuncJob), cudaMemcpyDeviceToHost), "copy jobs back") ||
            !ck(cudaMemcpy(&code_used, d_code_bump, sizeof(uint32_t), cudaMemcpyDeviceToHost), "copy code used") ||
            !ck(cudaMemcpy(&reloc_used, d_reloc_bump, sizeof(uint32_t), cudaMemcpyDeviceToHost), "copy reloc used")) {
            fail_wave(cuda_err);
            return false;
        }
        if (code_used > code_cap || reloc_used > reloc_cap) {
            fail_wave("ir-bundle: lowered output overflow");
            return false;
        }
        code_arena.resize(code_used);
        relocs.resize(reloc_used);
        if (code_used && !ck(cudaMemcpy(code_arena.data(), d_code, code_used, cudaMemcpyDeviceToHost), "copy code")) {
            fail_wave(cuda_err);
            return false;
        }
        if (reloc_used && !ck(cudaMemcpy(relocs.data(), d_reloc, (size_t)reloc_used * sizeof(RelocRec), cudaMemcpyDeviceToHost), "copy relocs")) {
            fail_wave(cuda_err);
            return false;
        }
    }
    if (wave_failed) {
        print_stats();
        return false;
    }

    auto fail_bundle = [&](size_t bi, std::string msg) {
        if (work[bi].failed) return;
        work[bi].failed = true;
        work[bi].error = msg;
        if (errs_out[bi].empty()) errs_out[bi] = msg;
    };

    // Materialize raw misses and cacheable representatives first.
    for (size_t idx : valid) {
        BundleWork& bw = work[idx];
        if (bw.failed) continue;
        const ParsedIrBundleBatch& pb = parsed[idx];
        for (size_t lj = 0; lj < pb.funcs.size(); ++lj) {
            const int pi = bw.plan_of_func[lj];
            FuncPlan& fp = plans[pi];
            if (fp.kind == 2) continue;
            auto fail_plan = [&](const std::string& msg) {
                fp.failed = true;
                fp.error = msg;
                fail_bundle(idx, msg);
            };
            if (fp.kind == 3) {
                if (!materialize_cached_entry(fp, *fp.hit, fp.out_relocs)) {
                    fail_plan("ir-bundle: invalid cached function");
                    break;
                }
                fp.out_code = fp.hit->code;
                continue;
            }
            const FuncJob& fj = out_jobs[(size_t)fp.job_index];
            if (fj.error_code != 0) {
                fp.backend_code = fj.error_code;
                fail_plan("ir-bundle: backend error " + std::to_string(fj.error_code) +
                          " in function " + std::to_string(lj));
                break;
            }
            if (fj.code_off > code_used || fj.code_len > code_used - fj.code_off) {
                fail_plan("ir-bundle: lowered code range out of bounds");
                break;
            }
            const uint32_t old_reloc_off = fj.reloc_off;
            if (old_reloc_off > reloc_used || fj.reloc_count > reloc_used - old_reloc_off) {
                fail_plan("ir-bundle: relocation range out of bounds");
                break;
            }
            fp.out_code.assign(code_arena.begin() + fj.code_off, code_arena.begin() + fj.code_off + fj.code_len);
            fp.out_relocs.clear();
            fp.out_relocs.reserve(fj.reloc_count);
            if (fp.kind == 1) fp.canonical_relocs.clear();
            bool bad_reloc = false;
            for (uint32_t k = 0; k < fj.reloc_count; ++k) {
                RelocRec r = relocs[(size_t)old_reloc_off + k];
                if (fp.kind == 1) {
                    if (r.target_kind != (uint8_t)REL_SYM) {
                        fail_plan("ir-bundle: unsupported non-symbol relocation target kind");
                        bad_reloc = true;
                        break;
                    }
                    if ((size_t)r.target_id < bw.sym_base ||
                        (size_t)r.target_id >= bw.sym_base + pb.syms.size()) {
                        fail_plan("ir-bundle: relocation target symbol out of range");
                        bad_reloc = true;
                        break;
                    }
                    const uint32_t local_id = (uint32_t)((size_t)r.target_id - bw.sym_base);
                    auto tit = fp.canon.sym_to_token.find(local_id);
                    if (tit == fp.canon.sym_to_token.end()) {
                        fail_plan("ir-bundle: memo relocation target missing");
                        bad_reloc = true;
                        break;
                    }
                    ComdatMemoReloc cr{};
                    cr.offset = r.offset;
                    cr.addend = r.addend;
                    cr.type = r.type;
                    cr.target_kind = r.target_kind;
                    cr.target_token = tit->second;
                    fp.canonical_relocs.push_back(cr);
                    r.target_id = local_id;
                } else if (r.target_kind == (uint8_t)REL_SYM) {
                    if ((size_t)r.target_id < bw.sym_base ||
                        (size_t)r.target_id >= bw.sym_base + pb.syms.size()) {
                        fail_plan("ir-bundle: relocation target symbol out of range");
                        bad_reloc = true;
                        break;
                    }
                    r.target_id = (uint32_t)((size_t)r.target_id - bw.sym_base);
                }
                fp.out_relocs.push_back(r);
            }
            if (bad_reloc) break;
        }
    }

    // Resolve pending duplicates from their representative's canonical output.
    for (size_t pi = 0; pi < plans.size(); ++pi) {
        FuncPlan& fp = plans[pi];
        if (fp.kind != 2) continue;
        BundleWork& bw = work[fp.bi];
        if (bw.failed) continue;
        const FuncPlan& rp = plans[(size_t)fp.rep];
        if (rp.failed || work[rp.bi].failed) {
            if (rp.backend_code != 0) {
                const std::string msg = "ir-bundle: backend error " + std::to_string(rp.backend_code) +
                                        " in function " + std::to_string(fp.lj);
                fail_bundle(fp.bi, msg);
            } else {
                const std::string msg = rp.error.empty()
                                            ? (work[rp.bi].error.empty() ? "ir-bundle: representative function failed"
                                                                         : work[rp.bi].error)
                                            : rp.error;
                fail_bundle(fp.bi, msg);
            }
            continue;
        }
        if (rp.canon.token_sym_ids.size() != fp.canon.token_sym_ids.size()) {
            fail_bundle(fp.bi, "ir-bundle: memo symbol table mismatch");
            continue;
        }
        fp.out_code = rp.out_code;
        fp.out_relocs.clear();
        fp.out_relocs.reserve(rp.canonical_relocs.size());
        bool bad = false;
        for (const ComdatMemoReloc& cr : rp.canonical_relocs) {
            if (cr.target_token >= fp.canon.token_sym_ids.size() || cr.target_kind != (uint8_t)REL_SYM) {
                fail_bundle(fp.bi, "ir-bundle: memo relocation target mismatch");
                bad = true;
                break;
            }
            RelocRec r{};
            r.offset = cr.offset;
            r.target_id = fp.canon.token_sym_ids[cr.target_token];
            r.addend = cr.addend;
            r.type = cr.type;
            r.target_kind = cr.target_kind;
            fp.out_relocs.push_back(r);
        }
        (void)bad;
    }

    // Repack each bundle into deterministic function order for build_elf and cache tests.
    for (size_t idx : valid) {
        BundleWork& bw = work[idx];
        if (bw.failed) continue;
        ParsedIrBundleBatch& pb = parsed[idx];
        const size_t func_count = pb.funcs.size();
        std::vector<FuncJob> bundle_jobs(func_count);
        std::vector<uint8_t> bundle_code;
        std::vector<RelocRec> bundle_relocs;
        bool ok = true;
        std::string berr;
        for (size_t lj = 0; lj < func_count && ok; ++lj) {
            const int pi = bw.plan_of_func[lj];
            const FuncPlan& fp = plans[pi];
            if (fp.failed) {
                berr = fp.error.empty() ? "ir-bundle: function failed" : fp.error;
                ok = false;
                break;
            }
            const size_t new_off = bundle_code.size();
            if (new_off > 0xFFFFFFFFu || fp.out_code.size() > 0xFFFFFFFFu ||
                bundle_relocs.size() > 0xFFFFFFFFu || fp.out_relocs.size() > 0xFFFFFFFFu) {
                berr = "ir-bundle: lowered output too large";
                ok = false;
                break;
            }
            const size_t code_len = fp.out_code.size();
            const size_t slot = code_len ? ((code_len + 15u) & ~size_t(15u)) : 0u;
            bundle_code.resize(new_off + slot, 0);
            if (code_len) memcpy(bundle_code.data() + new_off, fp.out_code.data(), code_len);
            FuncJob fj = pb.jobs[lj];
            fj.code_off = (uint32_t)new_off;
            fj.code_len = (uint32_t)code_len;
            fj.reloc_off = (uint32_t)bundle_relocs.size();
            fj.reloc_count = (uint32_t)fp.out_relocs.size();
            fj.error_code = 0;
            bundle_jobs[lj] = fj;
            bundle_relocs.insert(bundle_relocs.end(), fp.out_relocs.begin(), fp.out_relocs.end());
        }
        if (!ok) {
            fail_bundle(idx, berr);
            continue;
        }
        std::string e;
        if (!build_elf(pb.syms, pb.funcs, bundle_jobs, bundle_code, bundle_relocs, elf_outs[idx], e)) {
            fail_bundle(idx, e);
            continue;
        }
        if (memo_on) {
            for (size_t lj = 0; lj < func_count; ++lj) {
                const int pi = bw.plan_of_func[lj];
                FuncPlan& fp = plans[pi];
                if (fp.kind != 1 || !fp.canon.cacheable) continue;
                ComdatMemoEntry entry;
                entry.code = std::move(fp.out_code);
                entry.relocs = std::move(fp.canonical_relocs);
                entry.token_count = (uint32_t)fp.canon.token_sym_ids.size();
                memo_impl->put(fp.canon.key, std::move(entry));
            }
        }
    }

    print_stats();
    return true;
}

} // namespace

bool ir_bundle_compile_file(const std::string& path, std::vector<uint8_t>& elf_out, std::string& err,
                            IrBundleWorkspace* workspace, IrBundleMemo* memo) {
    std::vector<std::string> paths;
    paths.push_back(path);
    std::vector<std::vector<uint8_t>> elfs;
    std::vector<std::string> errs;
    const bool wave_ok = ir_bundle_compile_impl(paths, elfs, errs, workspace, memo);
    if (!wave_ok) {
        if (!errs.empty() && !errs[0].empty()) err = errs[0];
        else err = "ir-bundle: compile failed";
        return false;
    }
    if (errs.empty() || !errs[0].empty()) {
        err = !errs.empty() ? errs[0] : "ir-bundle: compile failed";
        return false;
    }
    if (elfs.empty() || elfs[0].empty()) {
        err = "ir-bundle: missing compiler output";
        return false;
    }
    elf_out.swap(elfs[0]);
    return true;
}

bool ir_bundle_compile_files(const std::vector<std::string>& paths,
                             std::vector<std::vector<uint8_t>>& elf_outs,
                             std::vector<std::string>& errs_out,
                             IrBundleWorkspace* workspace,
                             IrBundleMemo* memo) {
    return ir_bundle_compile_impl(paths, elf_outs, errs_out, workspace, memo);
}
