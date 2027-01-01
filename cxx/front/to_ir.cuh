// Phase 3B prototype: direct Node[] -> IrOp lowering for the C++ front end.
//
// This header is intentionally standalone and CPU-only: it mirrors the IrOp layout
// and opcode numbering from src/gpu_ir.cuh without pulling in CUDA headers, lowers
// the per-function Node trees produced by Sema directly to x86-64 micro-IR, and
// validates the resulting sequences (branch targets, register operands, symbol ids,
// return terminators). Unsupported constructs are reported as gaps instead of being
// silently miscompiled; the prototype is meant as empirical evidence and a coverage
// map for the full Phase 3B implementation.
#pragma once

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <string>
#include <unordered_map>
#include <vector>

namespace toir {

// Mirrors enum IrOpcode from src/gpu_ir.cuh (numeric values must stay identical).
enum Opcode : uint8_t {
    IR_NOP = 0,
    IR_UD2,
    IR_RET,
    IR_LEAVE,
    IR_PUSH,
    IR_POP,
    IR_MOV_RR64,
    IR_MOV_RR32,
    IR_MOV_RI64,
    IR_MOV_RI32,
    IR_MOV_RM64,
    IR_MOV_RM32,
    IR_MOVSXD_RM,
    IR_MOVSX_RM8,
    IR_MOVZX_RM8,
    IR_MOVSX_RM16,
    IR_MOVZX_RM16,
    IR_MOV_MR64,
    IR_MOV_MR32,
    IR_MOV_MR16,
    IR_MOV_MR8,
    IR_MOVSX_RR8,
    IR_MOVZX_RR8,
    IR_MOVSX_RR16,
    IR_MOVZX_RR16,
    IR_MOVSXD_RR,
    IR_LEA,
    IR_LEA_RIP_RELOC,
    IR_MOV_RIP_GOT,
    IR_MOV_SYM_32S,
    IR_ADD_RR64, IR_SUB_RR64, IR_AND_RR64, IR_OR_RR64, IR_XOR_RR64, IR_CMP_RR64, IR_TEST_RR64,
    IR_ADD_RR32, IR_SUB_RR32, IR_AND_RR32, IR_OR_RR32, IR_XOR_RR32, IR_CMP_RR32, IR_TEST_RR32,
    IR_ADD_RI64, IR_OR_RI64,  IR_AND_RI64, IR_SUB_RI64, IR_XOR_RI64, IR_CMP_RI64,
    IR_ADD_RI32, IR_OR_RI32,  IR_AND_RI32, IR_SUB_RI32, IR_XOR_RI32, IR_CMP_RI32,
    IR_IMUL_RR64, IR_IMUL_RR32, IR_IMUL_RRI64,
    IR_CQO, IR_CDQ, IR_IDIV64, IR_DIV64, IR_MUL64, IR_IDIV32, IR_DIV32,
    IR_DIV_CONST,
    IR_NEG64, IR_NOT64, IR_NEG32, IR_NOT32,
    IR_SHL_CL64, IR_SHR_CL64, IR_SAR_CL64,
    IR_SHL_CL32, IR_SHR_CL32, IR_SAR_CL32,
    IR_SHL_I64,  IR_SHR_I64,  IR_SAR_I64,
    IR_SHL_I32,  IR_SHR_I32,  IR_SAR_I32,
    IR_ROR_I32,  IR_ROR_I64,
    IR_SETCC,
    IR_JMP,
    IR_JCC,
    IR_JMP_TABLE,
    IR_TABLE_ENTRY,
    IR_CALL_SYM,
    IR_CALL_R64,
    IR_REP_MOVSB,
    IR_REP_STOSB,
    IR_BSWAP32, IR_BSWAP64, IR_BSR32, IR_BSR64, IR_BSF32, IR_BSF64, IR_POPCNT32, IR_POPCNT64,
    IR_MOVSD_RR, IR_MOVSS_RR,
    IR_MOVSD_XM, IR_MOVSD_MX, IR_MOVSS_XM, IR_MOVSS_MX,
    IR_MOVUPS_XM, IR_MOVUPS_MX,
    IR_MOVQ_XR,  IR_MOVQ_RX,  IR_MOVD_XR,  IR_MOVD_RX,
    IR_ADDSD, IR_SUBSD, IR_MULSD, IR_DIVSD,
    IR_ADDSS, IR_SUBSS, IR_MULSS, IR_DIVSS,
    IR_UCOMISD, IR_UCOMISS, IR_PXOR_XX,
    IR_CVTSS2SD, IR_CVTSD2SS,
    IR_CVTSI2SD64, IR_CVTSI2SS64, IR_CVTTSD2SI64, IR_CVTTSS2SI64,
    IR_PROLOGUE_SUB_RSP,
    IR_ASM_BARRIER,
    IR_INLINE_ASM,
    IR_CLABEL,
    IR_RAW_BYTES,
    IR__COUNT
};

static const char* const OPCODE_NAMES[] = {
    "IR_NOP", "IR_UD2", "IR_RET", "IR_LEAVE", "IR_PUSH", "IR_POP",
    "IR_MOV_RR64", "IR_MOV_RR32", "IR_MOV_RI64", "IR_MOV_RI32",
    "IR_MOV_RM64", "IR_MOV_RM32", "IR_MOVSXD_RM", "IR_MOVSX_RM8", "IR_MOVZX_RM8",
    "IR_MOVSX_RM16", "IR_MOVZX_RM16", "IR_MOV_MR64", "IR_MOV_MR32", "IR_MOV_MR16",
    "IR_MOV_MR8", "IR_MOVSX_RR8", "IR_MOVZX_RR8", "IR_MOVSX_RR16", "IR_MOVZX_RR16",
    "IR_MOVSXD_RR", "IR_LEA", "IR_LEA_RIP_RELOC", "IR_MOV_RIP_GOT", "IR_MOV_SYM_32S",
    "IR_ADD_RR64", "IR_SUB_RR64", "IR_AND_RR64", "IR_OR_RR64", "IR_XOR_RR64",
    "IR_CMP_RR64", "IR_TEST_RR64", "IR_ADD_RR32", "IR_SUB_RR32", "IR_AND_RR32",
    "IR_OR_RR32", "IR_XOR_RR32", "IR_CMP_RR32", "IR_TEST_RR32", "IR_ADD_RI64",
    "IR_OR_RI64", "IR_AND_RI64", "IR_SUB_RI64", "IR_XOR_RI64", "IR_CMP_RI64",
    "IR_ADD_RI32", "IR_OR_RI32", "IR_AND_RI32", "IR_SUB_RI32", "IR_XOR_RI32",
    "IR_CMP_RI32", "IR_IMUL_RR64", "IR_IMUL_RR32", "IR_IMUL_RRI64", "IR_CQO",
    "IR_CDQ", "IR_IDIV64", "IR_DIV64", "IR_MUL64", "IR_IDIV32", "IR_DIV32",
    "IR_DIV_CONST", "IR_NEG64", "IR_NOT64", "IR_NEG32", "IR_NOT32", "IR_SHL_CL64", "IR_SHR_CL64",
    "IR_SAR_CL64", "IR_SHL_CL32", "IR_SHR_CL32", "IR_SAR_CL32", "IR_SHL_I64",
    "IR_SHR_I64", "IR_SAR_I64", "IR_SHL_I32", "IR_SHR_I32", "IR_SAR_I32",
    "IR_ROR_I32", "IR_ROR_I64", "IR_SETCC", "IR_JMP", "IR_JCC", "IR_JMP_TABLE",
    "IR_TABLE_ENTRY", "IR_CALL_SYM", "IR_CALL_R64", "IR_REP_MOVSB", "IR_REP_STOSB",
    "IR_BSWAP32", "IR_BSWAP64", "IR_BSR32", "IR_BSR64", "IR_BSF32", "IR_BSF64",
    "IR_POPCNT32", "IR_POPCNT64", "IR_MOVSD_RR", "IR_MOVSS_RR", "IR_MOVSD_XM",
    "IR_MOVSD_MX", "IR_MOVSS_XM", "IR_MOVSS_MX", "IR_MOVUPS_XM", "IR_MOVUPS_MX",
    "IR_MOVQ_XR", "IR_MOVQ_RX", "IR_MOVD_XR", "IR_MOVD_RX", "IR_ADDSD", "IR_SUBSD",
    "IR_MULSD", "IR_DIVSD", "IR_ADDSS", "IR_SUBSS", "IR_MULSS", "IR_DIVSS", "IR_UCOMISD",
    "IR_UCOMISS", "IR_PXOR_XX", "IR_CVTSS2SD", "IR_CVTSD2SS", "IR_CVTSI2SD64",
    "IR_CVTSI2SS64", "IR_CVTTSD2SI64", "IR_CVTTSS2SI64", "IR_PROLOGUE_SUB_RSP",
    "IR_ASM_BARRIER", "IR_INLINE_ASM", "IR_CLABEL", "IR_RAW_BYTES"
};
static_assert(sizeof(OPCODE_NAMES) / sizeof(OPCODE_NAMES[0]) == (size_t)IR__COUNT, "opcode name table out of sync");

constexpr uint32_t CALL_ARGS = 0x80000000u;
constexpr uint32_t MEM_INDEX = 0x80000000u;

struct alignas(16) IrOp {
    uint8_t  op;
    uint8_t  r1;
    uint8_t  r2;
    uint8_t  flags;
    uint32_t aux;
    uint64_t imm;
};

enum Reg8 : uint8_t {
    RAX = 0, RCX = 1, RDX = 2, RBX = 3, RSP = 4, RBP = 5, RSI = 6, RDI = 7,
    R8 = 8, R9 = 9, R10 = 10, R11 = 11, R12 = 12, R13 = 13, R14 = 14, R15 = 15
};
enum Xmm8 : uint8_t { XMM0 = 0, XMM1 = 1, XMM2 = 2, XMM3 = 3 };
enum CC8 : uint8_t { CC_E = 4, CC_NE = 5, CC_B = 2, CC_AE = 3, CC_L = 0xC, CC_GE = 0xD, CC_LE = 0xE, CC_G = 0xF, CC_A = 7, CC_BE = 6 };
enum RelocKind : uint8_t { REL_SYM = 0, REL_RODATA = 1, REL_DATA = 2, REL_BSS = 3 };
enum RetKind : uint8_t { RET_UNKNOWN = 0, RET_VOID = 1, RET_INT = 2, RET_FP = 3 };

constexpr uint8_t GP_ARG[4] = { RCX, RDX, R8, R9 };
constexpr uint8_t XMM_ARG[4] = { XMM0, XMM1, XMM2, XMM3 };

enum SymbolKind : uint32_t { SYM_FUNC = 0, SYM_DATA = 1, SYM_STRING = 2, SYM_LIBRARY = 3 };

struct DataReloc {
    uint64_t offset = 0;
    uint32_t target = 0;
    int32_t addend = 0;
};

struct Symbol {
    SymbolKind kind;
    std::string name;
    uint32_t inst;
    std::string bytes; // raw data bytes for string/guid/global symbols
    uint32_t size = 0;
    uint32_t align = 1;
    uint32_t flags = 0; // bit 0: defined in this object, bit 1: external linkage, bit 2: weak/linkonce (COMDAT)
    bool fixed = false;
    std::vector<DataReloc> relocs;
};

struct OpHistogram {
    uint64_t counts[IR__COUNT];
    OpHistogram() { memset(counts, 0, sizeof counts); }
};

struct FnReport {
    uint32_t inst = 0;
    std::string name;
    bool lowered = false;
    bool valid = false;
    bool synthetic = false;
    bool init_fn = false;
    uint32_t sym = UINT32_MAX;
    uint32_t ops = 0;
    uint32_t frame = 0;
    uint8_t ret_kind = 0;
    std::string gap_kind;
    std::string gap;
    std::vector<std::string> errors;
    std::vector<IrOp> code;
};

struct JsonReport {
    std::vector<FnReport> functions;
    std::vector<Symbol> symbols;
    OpHistogram hist;
    uint32_t functions_total = 0;
    uint32_t functions_lowered = 0;
    uint32_t functions_with_gap = 0;
    uint32_t total_ops = 0;
    uint32_t validation_errors = 0;
};

#ifndef __CUDA_ARCH__
// The lowering engine is host-only CPU C++; it produces evidence, not device code.
class ToIr : public Sema {
public:
    JsonReport lower_all(Db* db);
    static std::string to_json(const JsonReport& r);
    static std::string to_bundle(const JsonReport& r);
private:
    static constexpr u32 SCRATCH_SLOTS = 64;
    static constexpr u32 ARGSTAGE_SLOTS = 32;
    static constexpr u32 STACK_ARG_BYTES = 8 * (ARGSTAGE_SLOTS - 4); // room for stack arguments (positions 4..31)

    struct Flow {
        int brk = -1;
        int cont = -1;
    };

    struct FnCtx {
        uint32_t inst = 0;
        const Inst* I = nullptr;
        std::vector<IrOp> ops;
        std::unordered_map<uint32_t, int64_t> local_off;
        std::unordered_map<uint32_t, uint32_t> local_size;
        std::unordered_map<uint32_t, uint32_t> local_static_sym;
        std::unordered_map<uint32_t, int64_t> local_maybe_off;
        std::unordered_map<uint32_t, bool> local_indirect;
        int64_t low = 0;        // positive byte magnitude used by locals below rbp
        int64_t local_bytes = 0;
        int64_t calltemp_used = 0;
        int64_t self_off = 0;
        bool has_self = false;
        bool is_ctor = false;
        int64_t retv_off = 0;
        bool has_retv = false;
        uint32_t retv_local = 0;
        int64_t frame_size = 0;
        uint32_t sp = 0;
        std::vector<int64_t> labels;
        std::vector<std::pair<uint32_t, int>> fixups;
        std::vector<int> pending;
        std::vector<Flow> flow;
        std::unordered_map<uint32_t, int> case_label;
        std::unordered_map<uint32_t, int> user_label;
        bool gap_flag = false;
        std::string gap_kind;
        std::string gapmsg;
        int depth = 0;
        uint8_t ret_kind = RET_VOID;
        bool ret_void = true;
        bool ret_fp = false;
        bool ret_class_small = false;
        bool ret_byptr = false;
        uint32_t ret_type = 0;
        bool is_main = false;
    };

    struct PendingThunk {
        uint32_t owner_inst = 0;
        uint32_t lid = 0;
        uint32_t sym = 0;
    };
    FnCtx* fn_ = nullptr;
    std::unordered_map<std::string, uint32_t> sym_index_;
    std::vector<PendingThunk> pending_thunks_;
    std::unordered_map<uint64_t, uint32_t> thunk_index_;

    int string_unit_bytes(u32 t) {
        u32 k = ty(nocv(t)).k;
        if (k != K_ARR && k != K_UARR) return 1;
        u32 el = nocv(ty(nocv(t)).a);
        u32 ek = ty(el).k;
        if (ek == K_WCHAR || ek == K_CHAR16) return 2;
        if (ek == K_CHAR32) return 4;
        return 1;
    }
    std::string decode_string_tokens(uint32_t first_tok, uint32_t count, int unit_bytes = 1) const {
        std::string out;
        auto put_unit = [&](uint32_t v) {
            for (int b = 0; b < unit_bytes; b++) out.push_back((char)((v >> (8 * b)) & 0xFF));
        };
        auto put_cp = [&](uint32_t v) {
            if (unit_bytes == 1) {
                if (v < 0x80u) out.push_back((char)v);
                else if (v < 0x800u) {
                    out.push_back((char)(0xC0u | (v >> 6)));
                    out.push_back((char)(0x80u | (v & 0x3Fu)));
                } else if (v < 0x10000u) {
                    out.push_back((char)(0xE0u | (v >> 12)));
                    out.push_back((char)(0x80u | ((v >> 6) & 0x3Fu)));
                    out.push_back((char)(0x80u | (v & 0x3Fu)));
                } else {
                    out.push_back((char)(0xF0u | (v >> 18)));
                    out.push_back((char)(0x80u | ((v >> 12) & 0x3Fu)));
                    out.push_back((char)(0x80u | ((v >> 6) & 0x3Fu)));
                    out.push_back((char)(0x80u | (v & 0x3Fu)));
                }
                return;
            }
            if (unit_bytes == 2) {
                if (v < 0x10000u) { put_unit(v); return; }
                v -= 0x10000u;
                put_unit(0xD800u | (v >> 10));
                put_unit(0xDC00u | (v & 0x3FFu));
                return;
            }
            put_unit(v);
        };
        auto put_utf8 = [&](const char* s, uint32_t& p, uint32_t n) {
            unsigned char c = (unsigned char)s[p++];
            if (c < 0x80u) { put_cp(c); return; }
            uint32_t v = 0; int need = 0;
            if ((c & 0xE0u) == 0xC0u) { v = c & 0x1Fu; need = 1; }
            else if ((c & 0xF0u) == 0xE0u) { v = c & 0x0Fu; need = 2; }
            else if ((c & 0xF8u) == 0xF0u) { v = c & 0x07u; need = 3; }
            else { put_cp(c); return; }
            while (need-- > 0 && p < n && ((unsigned char)s[p] & 0xC0u) == 0x80u) v = (v << 6) | ((unsigned char)s[p++] & 0x3Fu);
            put_cp(v);
        };
        for (uint32_t i = 0; i < count && first_tok + i < D->ntok; i++) {
            const Tok& t = tk(first_tok + i);
            const char* s = D->src + t.off;
            uint32_t n = t.len, p = 0;
            while (p < n && s[p] != '"') p++;
            if (p >= n) continue;
            if (p > 0 && s[p - 1] == 'R') {
                uint32_t d0 = p + 1, d1 = d0;
                while (d1 < n && s[d1] != '(') d1++;
                if (d1 >= n) continue;
                std::string delim(s + d0, d1 - d0), closer = ")" + delim + "\"";
                uint32_t c0 = d1 + 1;
                size_t epos = std::string(s + c0, n - c0).find(closer);
                uint32_t end = (uint32_t)(epos == std::string::npos ? n : c0 + epos);
                while (c0 < end) {
                    if (unit_bytes == 1) out.push_back(s[c0++]);
                    else put_utf8(s, c0, end);
                }
                continue;
            }
            p++;
            while (p < n) {
                unsigned char c = (unsigned char)s[p++];
                if (c == '"') break;
                if (c != '\\') {
                    if (unit_bytes == 1) out.push_back((char)c);
                    else { --p; put_utf8(s, p, n); }
                    continue;
                }
                if (p >= n) break;
                char e = s[p++];
                switch (e) {
                case 'n': put_cp('\n'); break;
                case 't': put_cp('\t'); break;
                case 'r': put_cp('\r'); break;
                case 'a': put_cp('\a'); break;
                case 'b': put_cp('\b'); break;
                case 'f': put_cp('\f'); break;
                case 'v': put_cp('\v'); break;
                case '\\': put_cp('\\'); break;
                case '\'': put_cp('\''); break;
                case '"': put_cp('"'); break;
                case '?': put_cp('?'); break;
                case 'x': {
                    unsigned v = 0; int k = 0;
                    while (p < n) {
                        char h = s[p]; unsigned d;
                        if (h >= '0' && h <= '9') d = (unsigned)(h - '0');
                        else if (h >= 'a' && h <= 'f') d = (unsigned)(h - 'a' + 10);
                        else if (h >= 'A' && h <= 'F') d = (unsigned)(h - 'A' + 10);
                        else break;
                        v = v * 16u + d; p++; k++;
                    }
                    if (k) { if (unit_bytes == 1) out.push_back((char)(v & 0xFF)); else put_unit(v); }
                    break;
                }
                case 'u':
                case 'U': {
                    int want = (e == 'u') ? 4 : 8;
                    unsigned v = 0; int k = 0;
                    while (k < want && p < n) {
                        char h = s[p]; unsigned d;
                        if (h >= '0' && h <= '9') d = (unsigned)(h - '0');
                        else if (h >= 'a' && h <= 'f') d = (unsigned)(h - 'a' + 10);
                        else if (h >= 'A' && h <= 'F') d = (unsigned)(h - 'A' + 10);
                        else break;
                        v = v * 16u + d; p++; k++;
                    }
                    put_cp(v);
                    break;
                }
                default:
                    if (e >= '0' && e <= '7') {
                        unsigned v = (unsigned)(e - '0'); int k = 1;
                        while (k < 3 && p < n && s[p] >= '0' && s[p] <= '7') {
                            v = v * 8u + (unsigned)(s[p++] - '0'); k++;
                        }
                        if (unit_bytes == 1) out.push_back((char)(v & 0xFF)); else put_unit(v);
                    } else {
                        put_cp((unsigned char)e);
                    }
                    break;
                }
            }
        }
        for (int b = 0; b < unit_bytes; b++) out.push_back('\0');
        return out;
    }

    std::string raw_inst_name(uint32_t inst) const {
        const Inst& I = D->inst[inst];
        uint32_t ent = (uint32_t)I.ent & ~(uint32_t)(EMIT | RESULT | PICK);
        if (ent < D->cnt[C_ENT] && ent < 0x7fffffffu) {
            const Ent& e = D->ent[ent];
            if (e.name && e.name < D->ntok) {
                std::string n = ntext(e.name);
                if (!n.empty()) return n;
            }
        }
        std::string n = inst_name(inst);
        size_t at = n.rfind('@');
        return at == std::string::npos ? n : n.substr(0, at);
    }

    void finalize_symbols() {
        for (Symbol& s : symbols_) {
            if (s.fixed) continue;
            if (s.kind == SYM_LIBRARY) {
                s.flags = 2; s.size = 0; s.align = 1;
            } else if (s.kind == SYM_STRING) {
                s.flags = 1; s.size = (uint32_t)s.bytes.size(); s.align = 1;
            } else if (s.kind == SYM_DATA) {
                const bool var_def = s.inst > 0 && s.inst < D->cnt[C_INST] && is_var_inst(D->inst[s.inst]);
                if (var_def) {
                    const Inst& I = D->inst[s.inst];
                    if (is_export_var(I)) {
                        const Ent& e = D->ent[(uint32_t)I.ent & ~(uint32_t)(EMIT | RESULT | PICK)];
                        std::string nm = msvc_name(e, I, true);
                        if (!nm.empty()) { s.name = nm; s.flags = 3 | (is_weak_def(I) ? 4 : 0) | ((e.dll & 1) ? 8 : 0); }
                        else { s.flags = 1; }
                    } else {
                        s.flags = 1;
                    }
                    if (s.bytes.empty() && s.size == 0) { s.size = 8; s.align = 8; }
                } else {
                    if (s.bytes.empty() && s.size == 0) { s.size = 8; s.align = 8; }
                    if (!s.flags) s.flags = 1;
                }
            } else if (s.kind == SYM_FUNC) {
                if (s.fixed) continue;
                if (s.inst < D->cnt[C_INST]) {
                    const Inst& I = D->inst[s.inst];
                    if (I.root && !skip_fn_body(I)) {
                        if (is_main_inst(I)) { s.name = "main"; s.flags = 3; }
                        else if (is_export_fn(I)) {
                            const Ent& e = D->ent[(uint32_t)I.ent & ~(uint32_t)(EMIT | RESULT | PICK)];
                            std::string nm = msvc_name(e, I, false);
                            if (!nm.empty()) { s.name = nm; s.flags = 3 | (is_weak_def(I) ? 4 : 0) | ((e.dll & 1) ? 8 : 0); }
                            else { s.flags = 1; }
                        } else {
                            s.flags = 1;
                        }
                    } else {
                        s.name = external_func_name(s.inst);
                        s.flags = 2;
                    }
                } else {
                    s.flags = 2;
                }
            }
        }
    }

    static void bundle_u32(std::string& o, uint32_t v) { o.append((const char*)&v, 4); }
    static void bundle_u64(std::string& o, uint64_t v) { o.append((const char*)&v, 8); }
    std::vector<Symbol> symbols_;
    std::vector<uint32_t> global_insts_;
    std::string cur_file_;
    char tn_last = 0;
    bool mg_bad = false;
    bool helper_bad = false;

    // ------------------------------------------------------------ diagnostics
    bool gap(FnCtx& f, const char* kind, const std::string& msg) {
        if (!f.gap_flag) { f.gap_flag = true; f.gap_kind = kind; f.gapmsg = msg; }
        return false;
    }
    static std::string op_name(uint32_t op) {
        switch (op) {
        case X_NONE: return "X_NONE"; case X_INT: return "X_INT"; case X_TOK: return "X_TOK"; case X_STR: return "X_STR";
        case X_LOCAL: return "X_LOCAL"; case X_GLOBAL: return "X_GLOBAL"; case X_FN: return "X_FN"; case X_SELF: return "X_SELF";
        case X_UN: return "X_UN"; case X_POST: return "X_POST"; case X_BIN: return "X_BIN"; case X_ASSIGN: return "X_ASSIGN";
        case X_COND: return "X_COND"; case X_COMMA: return "X_COMMA"; case X_CALL: return "X_CALL"; case X_FIELD: return "X_FIELD";
        case X_BASE: return "X_BASE"; case X_DEREF: return "X_DEREF"; case X_ADDR: return "X_ADDR"; case X_CAST: return "X_CAST";
        case X_ZERO: return "X_ZERO"; case X_TYPEID: return "X_TYPEID"; case X_UUIDOF: return "X_UUIDOF"; case X_ICE: return "X_ICE"; case X_HOLE: return "X_HOLE";
        case X_INIT: return "X_INIT"; case X_VPTR: return "X_VPTR"; case X_SLOT: return "X_SLOT"; case X_VTABLE: return "X_VTABLE";
        case X_VBASE: return "X_VBASE"; case X_VBGLOBAL: return "X_VBGLOBAL"; case X_VBSET: return "X_VBSET";
        case X_COPYSTR: return "X_COPYSTR";
        case S_EXPR: return "S_EXPR"; case S_IF: return "S_IF"; case S_WHILE: return "S_WHILE"; case S_DO: return "S_DO";
        case S_FOR: return "S_FOR"; case S_RET: return "S_RET"; case S_BREAK: return "S_BREAK"; case S_CONT: return "S_CONT";
        case S_BLOCK: return "S_BLOCK"; case S_SWITCH: return "S_SWITCH"; case S_CASE: return "S_CASE"; case S_DEFAULT: return "S_DEFAULT";
        case S_LABEL: return "S_LABEL"; case S_GOTO: return "S_GOTO"; case S_ONCE: return "S_ONCE";
        default: return "OP_" + std::to_string(op);
        }
    }
    std::string ntext(uint32_t tok) const {
        const Tok& t = tk(tok);
        return std::string(D->src + t.off, t.len);
    }
    bool gap_node(FnCtx& f, const char* what, uint32_t n) {
        const Node x = nd(n);
        return gap(f, op_name(x.op).c_str(), std::string(what) + " (" + op_name(x.op) + " node " + std::to_string(n) + ")");
    }

    // ------------------------------------------------------------ typeinfo names and MSVC symbol mangling
    void tn_append_num(std::string& o, u64 v) {
        char b[24]; int n = 0;
        do { b[n++] = (char)('0' + v % 10); v /= 10; } while (v);
        while (n) o.push_back(b[--n]);
    }
    void tn_words(std::string& o, const Tok& t) { o.append(D->src + t.off, t.len); }
    void tn_path_ns(std::string& o, i32 n) {
        const Ent& x = en(n);
        if (x.ns >= 0) tn_path_ns(o, x.ns);
        tn_words(o, tk(x.name)); o += "::";
    }
    void tn_path(std::string& o, i32 e, u32 own) {
        const Ent& x = en(e);
        if (own) { tn_class_name(o, own, false); o += "::"; }
        else if (x.ns >= 0 && x.parent < 0) tn_path_ns(o, x.ns);
        else if (x.parent >= 0) { tn_path(o, x.parent, 0); o += "::"; }
        if ((x.flags & F_LAMBDA) && !x.type) { o += "<lambda_"; tn_append_num(o, (u32)e); o.push_back('>'); }
        else tn_words(o, tk(x.name));
    }
    void tn_type_list(std::string& o, u32 l, bool& any) {
        for (u32 i = 0; i < ln(l); i++) {
            const u32 t = li(l, i);
            if (ty(t).k == K_PACK) { tn_type_list(o, ty(t).list, any); continue; }
            if (any) o.push_back(',');
            any = true;
            tn_type_name(o, t);
        }
    }
    void tn_params(std::string& o, const Type& f) {
        bool any = false;
        if (ln(f.list)) tn_type_list(o, f.list, any);
        else if (!(f.n & FF_ELLIPSIS)) o += "void";
        if (f.n & FF_ELLIPSIS) o += (any ? ",..." : "...");
        o.push_back(')');
    }
    void tn_type_name(std::string& o, u32 t) {
        const Type x = ty(t);
        tn_last = 0;
        switch (x.k) {
        case K_VOID: o += "void"; return; case K_BOOL: o += "bool"; return; case K_CHAR: o += "char"; return;
        case K_SCHAR: o += "signed char"; return; case K_UCHAR: o += "unsigned char"; return; case K_CHAR8: o += "char8_t"; return;
        case K_WCHAR: o += "wchar_t"; return; case K_CHAR16: o += "char16_t"; return; case K_CHAR32: o += "char32_t"; return;
        case K_SHORT: o += "short"; return; case K_USHORT: o += "unsigned short"; return; case K_INT: o += "int"; return;
        case K_UINT: o += "unsigned int"; return; case K_LONG: o += "long"; return; case K_ULONG: o += "unsigned long"; return;
        case K_LLONG: o += "__int64"; return; case K_ULLONG: o += "unsigned __int64"; return;
        case K_FLOAT: o += "float"; return; case K_DOUBLE: o += "double"; return; case K_LDOUBLE: o += "long double"; return;
        case K_NULLPTR: o += "std::nullptr_t"; return;
        case K_CV: tn_type_name(o, x.a); if (x.n & 1) o += " const"; if (x.n & 2) o += " volatile"; return;
        case K_PTR: case K_LREF: case K_RREF:
            if (x.k == K_PTR && ty(nocv(x.a)).k == K_FUNC) {
                const Type f = ty(nocv(x.a));
                tn_type_name(o, f.a); o += " (__cdecl*)("; tn_params(o, f);
                if (f.n & FF_NOEXCEPT) o += " noexcept";
                tn_last = 0; return;
            }
            if (ty(nocv(x.a)).k == K_FUNC || is_arr(x.a)) return;
            tn_type_name(o, x.a);
            o += x.k == K_PTR ? " * __ptr64" : x.k == K_LREF ? " & __ptr64" : " && __ptr64";
            return;
        case K_MEMPTR: {
            const Type f = ty(x.a);
            if (f.k != K_FUNC) { tn_type_name(o, x.a); o.push_back(' '); tn_class_name(o, x.own, false); o += "::* __ptr64"; tn_last = 0; return; }
            tn_type_name(o, f.a); o += " (__cdecl "; tn_class_name(o, x.own, false); o += "::*)(";
            tn_params(o, f);
            if (f.n & FF_CONST) o += "const";
            if (f.n & FF_VOLATILE) o += (f.n & FF_CONST) ? " volatile" : "volatile";
            o += " __ptr64";
            if (f.n & FF_LREF) o.push_back('&');
            if (f.n & FF_RREF) o += "&&";
            if (f.n & FF_NOEXCEPT) o += " noexcept";
            tn_last = 0; return;
        }
        case K_VALUE:
            if (x.val < 0) o.push_back('-');
            tn_append_num(o, (u64)(x.val < 0 ? 0 - (u64)x.val : (u64)x.val));
            return;
        case K_CLASS: case K_ENUM:
            tn_class_name(o, t, true);
            tn_last = (x.k == K_CLASS && x.list && !(en((i32)x.a).flags & F_LAMBDA)) ? '>' : 0;
            return;
        case K_FUNC:
            tn_type_name(o, x.a); o += " __cdecl("; tn_params(o, x);
            if (x.n & FF_NOEXCEPT) o += " noexcept";
            tn_last = 0; return;
        default:
            return;
        }
    }
    void tn_class_name(std::string& o, u32 t, bool key) {
        const Type x = ty(t);
        const Ent& e = en((i32)x.a);
        if (key) o += x.k == K_ENUM ? "enum " : (e.flags & F_UNION) ? "union " : (e.flags & F_LAMBDA) || isk(e.type, h_class) ? "class " : "struct ";
        tn_path(o, (i32)x.a, x.own);
        if (x.k != K_CLASS || !x.list || (e.flags & F_LAMBDA)) return;
        o.push_back('<');
        bool any = false;
        tn_type_list(o, x.list, any);
        if (tn_last == '>') o.push_back(' ');
        o.push_back('>');
    }
    std::string info_type_name(u32 t) {
        std::string o;
        tn_type_name(o, t);
        return o;
    }

    struct MNames { u64 name[10]; u32 type[10]; int nn = 0, nt = 0; };
    bool mg_again(MNames& m, u64 key, std::string& o) {
        for (int i = 0; i < m.nn; i++) if (m.name[i] == key) { o.push_back((char)('0' + i)); return true; }
        if (m.nn < 10) m.name[m.nn++] = key;
        return false;
    }
    void mg_number(i64 v, std::string& o) {
        if (v < 0) { o.push_back('?'); v = -v; }
        if (v > 0 && v <= 10) { o.push_back((char)('0' + v - 1)); return; }
        char b[17]; int n = 0; u64 u = (u64)v;
        do { b[n++] = (char)('A' + (u & 15)); } while (u >>= 4);
        while (n) o.push_back(b[--n]);
        o.push_back('@');
    }
    void mg_words(std::string& o, u32 tok) { const Tok& t = tk(tok); o.append(D->src + t.off, t.len); }
    void mg_again_first(MNames& in, const Ent& x, std::string& o) {
        in.name[in.nn++] = tk(x.name).h;
        mg_words(o, x.name); o.push_back('@');
    }
    void mg_m_word(const Ent& x, MNames& m, std::string& o) {
        if (!mg_again(m, tk(x.name).h, o)) { mg_words(o, x.name); o.push_back('@'); }
    }
    void mg_m_spaces(i32 n, MNames& m, std::string& o) {
        for (; n >= 0; n = en(n).ns) mg_m_word(en(n), m, o);
    }
    void mg_m_class(i32 e, u32 own, u32 list, u32 key, MNames& m, std::string& o) {
        if (mg_bad) return;
        const Ent& x = en(e);
        if (x.flags & F_LAMBDA) { mg_bad = true; return; }
        if (list) {
            if (!mg_again(m, mix(0x7E, key), o)) {
                o += "?$"; MNames in; mg_again_first(in, x, o); mg_m_args(list, in, o); o.push_back('@');
            }
        } else mg_m_word(x, m, o);
        if (own) {
            const Type ot = ty(nocv(own));
            mg_m_class((i32)ot.a, ot.own, ot.list, nocv(own), m, o);
            return;
        }
        if (x.parent >= 0) { mg_m_class(x.parent, 0, 0, 0, m, o); return; }
        mg_m_spaces(x.ns, m, o); o.push_back('@');
    }
    void mg_m_ptr(u32 t, const char* how, MNames& m, std::string& o) {
        const u32 a = ty(t).a;
        o += how;
        if (ty(nocv(a)).k == K_FUNC) { o += "6A"; mg_m_func(nocv(a), m, o); return; }
        o.push_back('E'); o.push_back((char)('A' + cvof(a)));
        if (is_arr(a)) { mg_m_type(nocv(a), m, o); return; }
        mg_m_type(a, m, o);
    }
    void mg_m_type(u32 t, MNames& m, std::string& o) {
        if (mg_bad) return;
        const Type x = ty(t);
        switch (x.k) {
        case K_VOID: o.push_back('X'); return;
        case K_BOOL: o += "_N"; return;
        case K_CHAR: o.push_back('D'); return; case K_SCHAR: o.push_back('C'); return; case K_UCHAR: o.push_back('E'); return;
        case K_CHAR8: o += "_Q"; return; case K_WCHAR: o += "_W"; return; case K_CHAR16: o += "_S"; return; case K_CHAR32: o += "_U"; return;
        case K_SHORT: o.push_back('F'); return; case K_USHORT: o.push_back('G'); return;
        case K_INT: o.push_back('H'); return; case K_UINT: o.push_back('I'); return;
        case K_LONG: o.push_back('J'); return; case K_ULONG: o.push_back('K'); return;
        case K_LLONG: o += "_J"; return; case K_ULLONG: o += "_K"; return;
        case K_FLOAT: o.push_back('M'); return; case K_DOUBLE: o.push_back('N'); return; case K_LDOUBLE: o.push_back('O'); return;
        case K_NULLPTR: o += "$$T"; return;
        case K_CV:
            if ((x.n & 1) && ty(x.a).k == K_PTR) mg_m_ptr(x.a, "Q", m, o);
            else mg_m_type(x.a, m, o);
            return;
        case K_PTR: case K_LREF: case K_RREF:
            mg_m_ptr(t, x.k == K_PTR ? "P" : x.k == K_LREF ? "A" : "$$Q", m, o); return;
        case K_ENUM: o += "W4"; mg_m_class((i32)x.a, x.own, 0, 0, m, o); return;
        case K_CLASS: {
            const Ent& e = en((i32)x.a);
            o.push_back((e.flags & F_UNION) ? 'T' : isk(e.type, h_class) ? 'V' : 'U');
            mg_m_class((i32)x.a, x.own, x.list, t, m, o); return;
        }
        case K_ARR: o += "Y0"; mg_number(x.n, o); mg_m_type(x.a, m, o); return;
        default: mg_bad = true; return;
        }
    }
    void mg_m_args(u32 l, MNames& m, std::string& o) {
        for (u32 i = 0; i < ln(l) && !mg_bad; i++) {
            const u32 t = li(l, i);
            const Type x = ty(t);
            if (x.k == K_PACK) { if (!ln(x.list)) o += "$$V"; else mg_m_args(x.list, m, o); continue; }
            if (x.k == K_VALUE) { o += "$0"; mg_number(x.val, o); continue; }
            if (x.k == K_TMPL) {
                o.push_back(en((i32)x.a).kind == E_CLASS ? 'V' : 'Y');
                mg_m_class((i32)x.a, x.own, 0, 0, m, o); continue;
            }
            if (x.k == K_CV) { o += "$$C"; o.push_back(x.n == 1 ? 'B' : x.n == 2 ? 'C' : 'D'); mg_m_type(x.a, m, o); continue; }
            if (x.k == K_FUNC) { o += "$$A6A"; mg_m_func(t, m, o); continue; }
            if (is_arr(t)) { o += "$$B"; mg_m_type(t, m, o); continue; }
            mg_m_type(t, m, o);
        }
    }
    void mg_m_func(u32 f, MNames& m, std::string& o) {
        const Type x = ty(f);
        mg_m_result(x.a, m, o);
        mg_m_params(x.list, (x.n & FF_ELLIPSIS) != 0, m, o);
        o += (x.n & FF_NOEXCEPT) ? "_E" : "Z";
    }
    void mg_m_result(u32 r, MNames& m, std::string& o) {
        const u32 k = ty(nocv(r)).k;
        if (k == K_CLASS || k == K_ENUM || cvof(r)) { o.push_back('?'); o.push_back((char)('A' + cvof(r))); }
        mg_m_type(nocv(r), m, o);
    }
    void mg_m_params(u32 l, bool dots, MNames& m, std::string& o) {
        if (!ln(l)) { o += dots ? "ZZ" : "X"; return; }
        for (u32 i = 0; i < ln(l); i++) {
            const u32 t = nocv(li(l, i));
            bool old = false;
            for (int j = 0; j < m.nt; j++) if (m.type[j] == t) { o.push_back((char)('0' + j)); old = true; break; }
            if (old) continue;
            const size_t a = o.size();
            mg_m_type(t, m, o);
            if (o.size() - a > 1 && m.nt < 10) m.type[m.nt++] = t;
        }
        o.push_back(dots ? 'Z' : '@');
    }
    void mg_m_operator(const Ent& x, std::string& o) {
        struct Op { u64 h; const char* n; };
        const Op l[] = { { '=', "?4" }, { P2('>', '>'), "?5" }, { P2('<', '<'), "?6" }, { '!', "?7" }, { P2('=', '='), "?8" }, { P2('!', '='), "?9" }, { '[', "?A" }, { ARROW, "?C" }, { '*', "?D" }, { P2('+', '+'), "?E" }, { P2('-', '-'), "?F" }, { '-', "?G" }, { '+', "?H" }, { '&', "?I" }, { '/', "?K" }, { '%', "?L" }, { '<', "?M" }, { P2('<', '='), "?N" }, { '>', "?O" }, { P2('>', '='), "?P" }, { '(', "?R" }, { '~', "?S" }, { '^', "?T" }, { '|', "?U" }, { P2('+', '='), "?Y" }, { P2('-', '='), "?Z" }, { h_new, "?2" }, { mix(h_new, '['), "?_U" }, { h_delete, "?3" }, { mix(h_delete, '['), "?_V" }, { P3('<', '=', '>'), "?__M" } };
        for (const Op& op : l) if (h_oper(op.h) == x.h) { o += op.n; return; }
        mg_bad = true;
    }
    u32 mg_access(const Ent& x) {
        const Ent& o = en(x.parent);
        u32 a = isk(o.type, h_class) ? 0 : 2;
        for (u32 q = o.body + 1; q < x.name && tk(q).kind != T_EOF; q = skip(q))
            if (isp(q + 1, ':')) a = isk(q, h_private) ? 0 : isk(q, h_protected) ? 1 : isk(q, h_public) ? 2 : a;
        return a;
    }
    bool m_ok_args(u32 l) const {
        for (u32 i = 0; i < ln(l); i++) {
            const u32 t = li(l, i); const Type x = ty(t);
            if (x.k == K_PACK) { if (ln(x.list) && !m_ok_args(x.list)) return false; continue; }
            if (x.k == K_VALUE) continue;
            if (x.k == K_TMPL) { if (!m_ok_cls((i32)x.a, x.own, 0)) return false; continue; }
            if (x.k == K_CV) { if (!m_ok_type(x.a)) return false; continue; }
            if (x.k == K_FUNC) { if (!m_ok_func(t)) return false; continue; }
            if (is_arr(t)) { if (!m_ok_type(t)) return false; continue; }
            if (!m_ok_type(t)) return false;
        }
        return true;
    }
    bool m_ok_cls(i32 e, u32 own, u32 list) const {
        if (e < 0 || e >= (i32)D->cnt[C_ENT] || (en(e).flags & F_LAMBDA)) return false;
        if (list && !m_ok_args(list)) return false;
        if (own) { const Type o = ty(nocv(own)); return o.k == K_CLASS && m_ok_cls((i32)o.a, o.own, o.list); }
        if (en(e).parent >= 0) return m_ok_cls(en(e).parent, 0, 0);
        return true;
    }
    bool m_ok_type(u32 t) const {
        const Type x = ty(t);
        switch (x.k) {
        case K_VOID: case K_BOOL: case K_CHAR: case K_SCHAR: case K_UCHAR: case K_CHAR8: case K_WCHAR: case K_CHAR16: case K_CHAR32:
        case K_SHORT: case K_USHORT: case K_INT: case K_UINT: case K_LONG: case K_ULONG: case K_LLONG: case K_ULLONG:
        case K_FLOAT: case K_DOUBLE: case K_LDOUBLE: case K_NULLPTR: return true;
        case K_CV: if ((x.n & 1) && ty(x.a).k == K_PTR) return m_ok_ptr(x.a); return m_ok_type(x.a);
        case K_PTR: case K_LREF: case K_RREF: return m_ok_ptr(t);
        case K_ENUM: return m_ok_cls((i32)x.a, x.own, 0);
        case K_CLASS: return !(en((i32)x.a).flags & F_LAMBDA) && m_ok_cls((i32)x.a, x.own, x.list);
        case K_ARR: return m_ok_type(x.a);
        default: return false;
        }
    }
    bool m_ok_ptr(u32 t) const {
        const u32 a = ty(t).a;
        if (ty(nocv(a)).k == K_FUNC) return m_ok_func(nocv(a));
        if (is_arr(a)) return m_ok_type(nocv(a));
        return m_ok_type(a);
    }
    bool m_ok_func(u32 f) const {
        const Type x = ty(f);
        if (!m_ok_type(nocv(x.a))) return false;
        for (u32 i = 0; i < ln(x.list); i++) if (!m_ok_type(nocv(li(x.list, i)))) return false;
        return true;
    }
    bool m_ok_operator(const Ent& x) const {
        const u64 hs[] = { '=', P2('>', '>'), P2('<', '<'), '!', P2('=', '='), P2('!', '='), '[', ARROW, '*', P2('+', '+'), P2('-', '-'), '-', '+', '&', '/', '%', '<', P2('<', '='), '>', P2('>', '='), '(', '~', '^', '|', P2('+', '='), P2('-', '='), h_new, mix(h_new, '['), h_delete, mix(h_delete, '['), P3('<', '=', '>') };
        for (u64 h : hs) if (h_oper(h) == x.h) return true;
        return false;
    }
    bool m_ok_symbol(const Ent& x, u32 cls, u32 args, u32 ret, u32 sig_, u32 type_) const {
        if (x.flags & F_LAMBDA) return false;
        const bool fn = x.kind == E_FUNC, ctor_ = fn && (x.flags & F_CTOR), dtor_ = fn && (x.flags & F_DTOR);
        if (args && !ctor_ && !dtor_ && !m_ok_args(args)) return false;
        if (fn && isk(x.name, h_operator) && !(x.flags & F_CONV) && !m_ok_operator(x)) return false;
        if (cls) { const Type o = ty(cls); if (!m_ok_cls((i32)o.a, o.own, o.list)) return false; }
        if (fn) {
            if (!ctor_ && !dtor_ && !m_ok_type(nocv(ret))) return false;
            for (u32 i = 0; i < ln(sig_); i++) if (!m_ok_type(nocv(li(sig_, i)))) return false;
        } else if (!m_ok_type(nocv(type_))) return false;
        return true;
    }
    std::string mangle_symbol(const Ent& x, u32 cls, u32 args, u32 ret, u32 sig_, u32 type_, u32 at) {
        (void)at;
        if (!m_ok_symbol(x, cls, args, ret, sig_, type_)) return "";
        mg_bad = false;
        std::string o; o.push_back('?');
        MNames m;
        const bool fn = x.kind == E_FUNC, ctor_ = fn && (x.flags & F_CTOR), dtor_ = fn && (x.flags & F_DTOR);
        if (args && !ctor_ && !dtor_) {
            o += "?$";
            if (fn && isk(x.name, h_operator) && !(x.flags & F_CONV)) mg_m_operator(x, o);
            else mg_again_first(m, x, o);
            mg_m_args(args, m, o);
            o.push_back('@');
        } else if (ctor_ || dtor_) o += ctor_ ? "?0" : "?1";
        else if (fn && isk(x.name, h_operator)) { if (x.flags & F_CONV) o += "?B"; else mg_m_operator(x, o); }
        else mg_m_word(x, m, o);
        if (mg_bad) return "";
        if (cls) { const Type ot = ty(cls); mg_m_class((i32)ot.a, ot.own, ot.list, cls, m, o); }
        else { mg_m_spaces(x.ns, m, o); o.push_back('@'); }
        if (mg_bad) return "";
        if (!fn) {
            o.push_back(cls ? (char)('0' + mg_access(x)) : '3');
            const u32 k = ty(nocv(type_)).k;
            mg_m_type(type_, m, o);
            const bool p = k == K_PTR || k == K_LREF || k == K_RREF;
            if (p) o.push_back('E');
            o.push_back((char)('A' + cvof(p ? ty(nocv(type_)).a : type_)));
        } else {
            if (!cls) o.push_back('Y');
            else {
                const bool virt = (x.flags & F_VIRTUAL) || ((x.flags & F_DTOR) && cls && dtor_slot(cls) >= 0);
                const u32 a = mg_access(x), k = x.flags & F_STATIC ? 1 : virt ? 2 : 0;
                const char* t = "ACEIKMQSU";
                o.push_back(t[a * 3 + k]);
                if (k != 1) { o.push_back('E'); o.push_back(x.flags & F_CONST ? 'B' : 'A'); }
            }
            o.push_back('A');
            if (ctor_ || dtor_) o.push_back('@');
            else mg_m_result(ret, m, o);
            mg_m_params(sig_, (x.flags & F_ELLIPSIS) != 0, m, o);
            o.push_back('Z');
        }
        return mg_bad ? std::string() : o;
    }
    bool is_intrinsic_helper(const Inst& I) const {
        if (I.root || I.args || I.cls || ((u32)I.ent & (u32)EMIT)) return false;
        uint32_t ent = (uint32_t)I.ent & ~(uint32_t)(EMIT | RESULT | PICK);
        if (ent >= D->cnt[C_ENT]) return false;
        const Ent& x = D->ent[ent];
        if (x.kind != E_FUNC || !(x.flags & F_EXTC)) return false;
        if (x.name >= D->ntok) return false;
        std::string p = ntext(x.name);
        static const char* const prefixes[] = { "_Interlocked", "__iso_volatile_", "_BitScan", "_ReadWriteBarrier", "_byteswap_" };
        for (const char* q : prefixes) {
            size_t n = strlen(q);
            if (p.size() >= n && p.compare(0, n, q) == 0) return true;
        }
        return false;
    }
    bool internal_scope(const Ent& x) const {
        if (x.flags & F_ANON) return true;
        for (i32 ns = x.ns; ns >= 0; ns = en(ns).ns) if (en(ns).flags & F_ANON) return true;
        for (i32 p = x.parent; p >= 0; p = en(p).parent) { if (en(p).flags & F_ANON) return true; for (i32 ns = en(p).ns; ns >= 0; ns = en(ns).ns) if (en(ns).flags & F_ANON) return true; }
        return false;
    }
    bool is_export_fn(const Inst& I) {
        if (find(GLOBAL, h_main) >= 0) return false;
        if (I.args >= Sema::SPECIAL || ((u32)I.ent & (u32)EMIT)) return false;
        uint32_t ent = (uint32_t)I.ent & ~(uint32_t)(EMIT | RESULT | PICK);
        if (ent >= D->cnt[C_ENT]) return false;
        const Ent& x = D->ent[ent];
        if (x.kind != E_FUNC || is_intrinsic_helper(I) || internal_scope(x)) return false;
        if ((x.flags & F_TEMPLATE) && !I.args) return false;
        const bool member = x.parent >= 0;
        if (!member && (x.flags & F_STATIC)) return false;
        if (!m_ok_symbol(x, I.cls, I.args, I.ret, I.sig, 0)) return false;
        return true;
    }
    bool is_export_var(const Inst& I) {
        if (find(GLOBAL, h_main) >= 0) return false;
        if (I.args >= Sema::SPECIAL || I.args || !((u32)I.ent & (u32)EMIT) || I.params == 2) return false;
        uint32_t ent = (uint32_t)I.ent & ~(uint32_t)(EMIT | RESULT | PICK);
        if (ent >= D->cnt[C_ENT]) return false;
        const Ent& x = D->ent[ent];
        if (x.kind != E_VAR || internal_scope(x) || (x.flags & F_TEMPLATE)) return false;
        if ((x.flags & F_CONSTEXPR) && I.params == 3 && (I.root || I.fini)) return false;
        const bool member = x.parent >= 0;
        if (!member && (x.flags & F_STATIC)) return false;
        if (!m_ok_symbol(x, I.cls, I.args, I.ret, I.sig, I.sig)) return false;
        return true;
    }
    bool is_weak_def(const Inst& I) const {
        if (I.args >= Sema::SPECIAL) return false;
        uint32_t ent = (uint32_t)I.ent & ~(uint32_t)(EMIT | RESULT | PICK);
        if (ent >= D->cnt[C_ENT]) return false;
        const Ent& x = D->ent[ent];
        if (x.flags & (F_INLINE | F_CONSTEXPR | F_TEMPLATE)) return true;
        if (x.parent >= 0 && x.kind == E_FUNC) return true;
        if (I.cls) { const Type& ct = ty(I.cls); if (ct.list || (ct.own && ty(nocv(ct.own)).list)) return true; }
        return I.args != 0;
    }
    bool is_main_inst(const Inst& I) const {
        if (I.args >= Sema::SPECIAL || ((u32)I.ent & (u32)EMIT)) return false;
        uint32_t ent = (uint32_t)I.ent & ~(uint32_t)(EMIT | RESULT | PICK);
        if (ent >= D->cnt[C_ENT]) return false;
        const Ent& x = D->ent[ent];
        return x.kind == E_FUNC && x.h == h_main && x.scope == GLOBAL;
    }
    bool skip_fn_body(const Inst& I) {
        if (I.args >= Sema::SPECIAL || !I.root) return false;
        uint32_t ent = (uint32_t)I.ent & ~(uint32_t)(EMIT | RESULT | PICK);
        if (ent >= D->cnt[C_ENT]) return false;
        const Ent& x = D->ent[ent];
        if (!x.body) return false;
        // Match print.cuh skip_tls_body: UCRT's inline wmemcmp uses unsupported AVX2 intrinsics,
        // and inline functions with thread_local statics need real TLS storage (use the MSVC/
        // libgodot-cpp COMDAT definition instead of lowering a non-TLS private local).
        if ((x.flags & (F_EXTC | F_INLINE)) == (F_EXTC | F_INLINE) && x.h == H("wmemcmp")) return true;
        bool tls = false;
        for (u32 l = I.vars; l; l = nd(l).e)
            if (nd(l).op == L_VAR && (nd(l).c & LF_TLS)) { tls = true; break; }
        return tls && is_export_fn(I);
    }
    std::string msvc_name(const Ent& x, const Inst& I, bool is_var) {
        if (x.flags & F_EXTC) return ntext(x.name);
        return mangle_symbol(x, I.cls, I.args, is_var ? 0 : I.ret, I.sig, is_var ? I.sig : 0, x.name);
    }
    std::string external_func_name(uint32_t inst) {
        const Inst& I = D->inst[inst];
        uint32_t ent = (uint32_t)I.ent & ~(uint32_t)(EMIT | RESULT | PICK);
        if (ent < D->cnt[C_ENT]) {
            const Ent& x = D->ent[ent];
            std::string nm;
            if (x.flags & F_EXTC) nm = ntext(x.name);
            else nm = mangle_symbol(x, I.cls, I.args, I.ret, I.sig, 0, x.name);
            if (!nm.empty()) {
                if ((x.dll & 2) && !(x.flags & F_CTOR)) nm = "__imp_" + nm;
                return nm;
            }
        }
        return raw_inst_name(inst);
    }

    // ------------------------------------------------------------ symbols
    uint32_t intern_symbol(SymbolKind kind, const std::string& key, const std::string& name, uint32_t inst, const std::string& bytes = "") {
        auto it = sym_index_.find(key);
        if (it != sym_index_.end()) return it->second;
        uint32_t id = (uint32_t)symbols_.size();
        Symbol s; s.kind = kind; s.name = name; s.inst = inst; s.bytes = bytes;
        symbols_.push_back(s);
        sym_index_[key] = id;
        return id;
    }
    std::string inst_name(uint32_t inst) const {
        const Inst& I = D->inst[inst];
        uint32_t ent = (uint32_t)I.ent & ~(uint32_t)(EMIT | RESULT | PICK);
        if (I.args >= Sema::SPECIAL) {
            uint32_t w = I.args - Sema::SPECIAL, k = w & 15;
            std::string cls = "#" + std::to_string(I.cls);
            return "__special_" + std::to_string(k) + "_c" + cls + "@" + std::to_string(inst);
        }
        if (ent < D->cnt[C_ENT] && ent < 0x7fffffffu) {
            const Ent& e = D->ent[ent];
            if (e.name && e.name < D->ntok) {
                std::string n = ntext(e.name);
                if (!n.empty()) return n + "@" + std::to_string(inst);
            }
        }
        return "fn_" + std::to_string(inst);
    }
    bool is_var_inst(const Inst& I) const {
        return I.args < Sema::SPECIAL && ((u32)I.ent & (u32)EMIT) != 0;
    }
    bool is_vtable_inst(const Inst& I) const {
        return I.args >= Sema::SPECIAL && (I.args & 15) == Sema::SP_VTABLE;
    }
    uint32_t sym_func(uint32_t inst) {
        const Inst& I = D->inst[inst];
        if (!I.root && I.args < Sema::SPECIAL) {
            uint32_t ent = (uint32_t)I.ent & ~(uint32_t)(EMIT | RESULT | PICK);
            if (ent < D->cnt[C_ENT]) {
                const Ent& x = D->ent[ent];
                const u64 nw = h_oper(h_new), dl = h_oper(h_delete);
                if (x.npar == 1 && (x.h == nw || x.h == h_oper(mix(h_new, '[')))) return sym_library(0);
                if (x.npar == 1 && (x.h == dl || x.h == h_oper(mix(h_delete, '[')))) return sym_library(1);
            }
        }
        return intern_symbol(SYM_FUNC, "F:" + std::to_string(inst), inst_name(inst), inst);
    }
    uint32_t sym_data(uint32_t inst) {
        std::string key = "D:" + std::to_string(inst);
        auto it = sym_index_.find(key);
        if (it != sym_index_.end()) return it->second;
        std::string n = "global@" + std::to_string(inst);
        uint32_t ent = (uint32_t)D->inst[inst].ent & ~(uint32_t)(EMIT | RESULT | PICK);
        if (ent < D->cnt[C_ENT]) {
            const Ent& e = D->ent[ent];
            if (e.name && e.name < D->ntok) n = ntext(e.name) + "@" + std::to_string(inst);
        }
        uint32_t id = intern_symbol(SYM_DATA, key, n, inst);
        prepare_data_symbol(id, inst);
        return id;
    }
    // MSVC RTTI descriptors and complete object locators for classes with vtables in this TU.
    // The IR data-relocation high bit marks a 32-bit image-relative RVA field (COFF ADDR32NB).
    static constexpr uint64_t DREL_RVA32 = 0x8000000000000000ull;
    static void data_put32(std::string& b, size_t off, uint32_t v) {
        for (int i = 0; i < 4; i++) b[off + (size_t)i] = (char)((v >> (8 * i)) & 0xFF);
    }
    static DataReloc rva_reloc(size_t off, uint32_t target) {
        return DataReloc{ (uint64_t)off | DREL_RVA32, target, 0 };
    }
    uint32_t rtti_sym(const std::string& name) {
        std::string key = "RTTI:" + name;
        auto it = sym_index_.find(key);
        if (it != sym_index_.end()) return it->second;
        uint32_t id = intern_symbol(SYM_DATA, key, name, 0, "");
        symbols_[id].fixed = true;
        symbols_[id].flags = 2; // undefined external global until defined below
        symbols_[id].size = 0; symbols_[id].align = 1;
        return id;
    }
    void rtti_define(uint32_t id, const std::string& bytes, uint32_t align, std::vector<DataReloc> relocs) {
        Symbol& s = symbols_[id];
        s.kind = SYM_DATA; s.bytes = bytes; s.size = (uint32_t)bytes.size();
        s.align = align; s.flags = 7; s.fixed = true; s.relocs = std::move(relocs);
    }
    std::string rtti_class_str(u32 t) {
        bool old = mg_bad; mg_bad = false;
        MNames m{}; std::string o;
        const u32 cl = nocv(t); const Type x = ty(cl);
        mg_m_class((i32)x.a, x.own, x.list, cl, m, o);
        if (mg_bad) o.clear();
        mg_bad = old;
        return o;
    }
    std::string rtti_type_str(u32 t) {
        bool old = mg_bad; mg_bad = false;
        MNames m{}; std::string o;
        mg_m_type(nocv(t), m, o);
        if (mg_bad) o.clear();
        mg_bad = old;
        return o;
    }
    bool rtti_class_ok(u32 t) {
        const u32 cl = nocv(t);
        if (ty(cl).k != K_CLASS) return false;
        const i32 d = def_of(cl);
        if (d < 0 || !poly(cl)) return false;
        const Type o = ty(cl);
        return m_ok_cls((i32)o.a, o.own, o.list);
    }
    bool vtable_col_ok(const Inst& I) {
        if (!is_vtable_inst(I) || !I.cls || !rtti_class_ok(I.cls)) return false;
        return !rtti_class_str(I.cls).empty() && !rtti_type_str(I.cls).empty();
    }
    void rtti_collect_bases(u32 t, std::vector<u32>& out) {
        u32 b[8]; u8 vf[8];
        const u32 nb = vb_bases_v(nocv(t), b, vf);
        for (u32 i = 0; i < nb; i++) {
            const u32 c = nocv(b[i]);
            if (!poly(c)) continue;
            const Type o = ty(c);
            if (!m_ok_cls((i32)o.a, o.own, o.list)) continue;
            bool seen = false;
            for (u32 k = 0; k < out.size(); k++) if (out[k] == c) { seen = true; break; }
            if (!seen && out.size() < 64) out.push_back(c);
            rtti_collect_bases(c, out);
        }
    }
    uint32_t rtti_define_class(u32 t) {
        const u32 cl = nocv(t);
        if (!rtti_class_ok(cl)) return UINT32_MAX;
        const std::string cn = rtti_class_str(cl);
        const std::string tn = rtti_type_str(cl);
        if (cn.empty() || tn.empty()) return UINT32_MAX;
        const std::string nm_td = "??_R0?A" + tn + "@8";
        const std::string nm_bcd = "??_R1A@?0A@EA@" + cn + "8";
        const std::string nm_chd = "??_R3" + cn + "8";
        const std::string nm_bca = "??_R2" + cn + "8";
        const std::string nm_col = "??_R4" + cn + "6B@";
        const uint32_t td_id = rtti_sym(nm_td);
        const uint32_t bcd_id = rtti_sym(nm_bcd);
        const uint32_t chd_id = rtti_sym(nm_chd);
        const uint32_t bca_id = rtti_sym(nm_bca);
        const uint32_t col_id = rtti_sym(nm_col);
        if (symbols_[col_id].flags & 1) return col_id;
        const uint32_t ti_vft = rtti_sym("??_7type_info@@6B@");
        std::vector<u32> bases;
        rtti_collect_bases(cl, bases);
        const uint32_t nb = (uint32_t)bases.size();
        // TypeDescriptor: vftable pointer, spare, then a 512-byte inline name buffer.
        std::string td(528, '\0');
        const std::string full = ".?A" + tn;
        if (full.size() < 512) memcpy(&td[16], full.data(), full.size());
        rtti_define(td_id, td, 8, { DataReloc{ 0, ti_vft, 0 } });
        // ClassHierarchyDescriptor: attrs, attrs, num_base_classes, base_class_array RVA.
        std::string chd(16, '\0');
        data_put32(chd, 8, (uint32_t)(nb + 1));
        rtti_define(chd_id, chd, 4, { rva_reloc(12, bca_id) });
        // BaseClassArray: self BCD, base BCDs, terminator.
        std::string bca((size_t)(nb + 2) * 4, '\0');
        std::vector<DataReloc> bca_rel;
        bca_rel.push_back(rva_reloc(0, bcd_id));
        for (u32 k = 0; k < nb; k++) {
            const std::string bn = "??_R1A@?0A@EA@" + rtti_class_str(bases[k]) + "8";
            bca_rel.push_back(rva_reloc((size_t)(k + 1) * 4, rtti_sym(bn)));
        }
        rtti_define(bca_id, bca, 4, std::move(bca_rel));
        // BaseClassDescriptor: type_descriptor, num_contained_bases, mdisp, pdisp, vdisp, attrs, chd.
        std::string bcd(28, '\0');
        data_put32(bcd, 4, nb);
        data_put32(bcd, 12, 0xFFFFFFFFu);
        data_put32(bcd, 20, 0x40u);
        rtti_define(bcd_id, bcd, 4, { rva_reloc(0, td_id), rva_reloc(24, chd_id) });
        // CompleteObjectLocator: signature, offset, cd_offset, td, chd, self RVAs.
        std::string col(24, '\0');
        data_put32(col, 0, 1u);
        rtti_define(col_id, col, 4, { rva_reloc(12, td_id), rva_reloc(16, chd_id), rva_reloc(20, col_id) });
        return col_id;
    }
    bool type_layout(u32 t, uint32_t& out_size, uint32_t& out_align) {
        if (isref(t)) { out_size = 8; out_align = 8; return true; }
        bool sb = bad; bad = false; u32 al = 1;
        u32 z = sizeof_type(t, 1, al);
        bool failed = bad != 0; bad = sb;
        if (failed) {
            if (is_class(t) && is_empty(t)) { out_size = 1; out_align = 1; }
            else { out_size = 8; out_align = 8; }
            return false;
        }
        out_size = z ? z : 1;
        out_align = al ? al : 1;
        return true;
    }
    void prepare_data_symbol(uint32_t id, uint32_t inst) {
        const Inst& I = D->inst[inst];
        if (is_vtable_inst(I)) {
            const bool has_col = vtable_col_ok(I);
            const uint32_t col_id = has_col ? rtti_define_class(I.cls) : UINT32_MAX;
            const bool col = col_id != UINT32_MAX;
            std::vector<uint32_t> targets;
            for (u32 n = I.root; n; n = nd(n).next) {
                const Node& x = nd(n);
                if (x.op == X_FN) targets.push_back(sym_func(x.a));
                else targets.push_back(UINT32_MAX);
            }
            std::vector<DataReloc> relocs;
            const size_t base = col ? 1u : 0u;
            if (col) relocs.push_back(DataReloc{ 0, col_id, 0 });
            for (size_t i = 0; i < targets.size(); i++)
                if (targets[i] != UINT32_MAX) relocs.push_back(DataReloc{ (uint64_t)(i + base) * 8, targets[i], 0 });
            Symbol& s = symbols_[id];
            s.kind = SYM_DATA; s.name = "vtable@" + std::to_string(inst);
            s.bytes.assign((targets.size() + 1 + base) * 8, 0);
            s.size = (uint32_t)s.bytes.size(); s.align = 8; s.flags = 1; s.fixed = true;
            s.relocs.swap(relocs);
            return;
        }
        if (!is_var_inst(I)) {
            Symbol& s = symbols_[id];
            s.size = 8; s.align = 8; s.flags = 1; s.fixed = true;
            return;
        }
        uint32_t ent = (uint32_t)I.ent & ~(uint32_t)(EMIT | RESULT | PICK);
        uint32_t sz = 8, al = 8;
        type_layout(I.sig, sz, al);
        Symbol& s = symbols_[id];
        if (I.params == 2) {
            std::string nm;
            if (ent < D->cnt[C_ENT]) {
                const Ent& x = D->ent[ent];
                if (x.flags & F_EXTC) nm = ntext(x.name);
                else nm = mangle_symbol(x, I.cls, I.args, 0, 0, I.sig, x.name);
                if (nm.empty()) nm = ntext(x.name);
            }
            s.kind = SYM_DATA; s.name = nm; s.bytes.clear(); s.size = 0; s.align = 1;
            s.flags = 2; s.fixed = true; s.relocs.clear();
            return;
        }
        s.kind = SYM_DATA; s.size = sz; s.align = al; s.flags = 0; s.fixed = false; s.relocs.clear();
        if (I.params == 1) {
            uint64_t v = 0;
            if (I.root) {
                const Node& r = nd(I.root);
                if (r.op == X_INT) v = (uint64_t)r.a | ((uint64_t)r.b << 32);
            }
            s.bytes.assign(sz, '\0');
            for (uint32_t i = 0; i < sz && i < 8; i++) s.bytes[i] = (char)((v >> (8 * i)) & 0xFF);
        } else {
            s.bytes.clear();
        }
    }
    uint32_t sym_string(uint32_t node, const std::string& bytes) {
        return intern_symbol(SYM_STRING, "S:" + std::to_string(node), ".str_" + std::to_string(node), node, bytes);
    }
    uint32_t sym_typeinfo(uint32_t t) {
        std::string k = "T:" + std::to_string(t);
        auto it = sym_index_.find(k);
        if (it != sym_index_.end()) return it->second;
        std::string tn = info_type_name(t);
        if (tn.empty()) tn = "?";
        std::string str_bytes = tn; str_bytes.push_back('\0');
        uint32_t strid = intern_symbol(SYM_STRING, "TN:" + std::to_string(t), ".tn_" + std::to_string(t), 0, str_bytes);
        symbols_[strid].fixed = true; symbols_[strid].flags = 1;
        symbols_[strid].size = (uint32_t)str_bytes.size(); symbols_[strid].align = 1;
        uint32_t raw_len = 16 + (uint32_t)tn.size() + 2;
        uint32_t padded = (raw_len + 7u) & ~7u;
        std::string db(padded, '\0');
        db[16] = '.'; memcpy(&db[17], tn.data(), tn.size());
        uint32_t id = intern_symbol(SYM_DATA, k, "typeinfo@" + std::to_string(t), 0, "");
        Symbol& s = symbols_[id];
        s.bytes = db; s.size = padded; s.align = 8; s.flags = 1; s.fixed = true;
        s.relocs.push_back(DataReloc{ 8u, strid, 0 });
        return id;
    }
    uint32_t sym_guid(uint32_t off, const uint8_t g[16]) {
        std::string k = "G:" + std::to_string(off);
        std::string bytes((const char*)g, 16);
        uint32_t id = intern_symbol(SYM_DATA, k, "guid@" + std::to_string(off), 0, bytes);
        symbols_[id].size = 16; symbols_[id].align = 1; symbols_[id].flags = 1;
        return id;
    }
    uint32_t sym_static_local(uint32_t inst, uint32_t lid, const char* prefix, uint32_t d) {
        std::string k = std::string(prefix) + ":" + std::to_string(inst) + ":" + std::to_string(lid);
        std::string name = std::string(prefix == "LS" ? "static" : "guard") + "_" + std::to_string(inst) + "_" + std::to_string(d);
        return intern_symbol(SYM_DATA, k, name, inst, "");
    }
    uint32_t sym_static_dtor(uint32_t inst, uint32_t lid, uint32_t d) {
        std::string k = "DD:" + std::to_string(inst) + ":" + std::to_string(lid);
        std::string name = "__dtor_static_" + std::to_string(inst) + "_" + std::to_string(lid) + "_" + std::to_string(d);
        uint32_t id = intern_symbol(SYM_FUNC, k, name, inst);
        if (id < symbols_.size()) { symbols_[id].name = name; symbols_[id].flags = 1; symbols_[id].fixed = true; }
        return id;
    }
    uint32_t sym_helper(const char* name) {
        return intern_symbol(SYM_FUNC, std::string("H:") + name, name, UINT32_MAX);
    }
    static bool is_gx_helper_name(const std::string& name) {
        return name == "gx_wcslen" || name == "gx_wmemchr" || name == "gx_wmemcmp" ||
               name == "gx_inf" || name == "gx_inff" || name == "gx_nan" ||
               name == "gx_nanf" || name == "gx_nans" || name == "gx_nansf";
    }
    uint32_t sym_library(uint32_t rt_index) {
        static const char* const names[] = {
            "malloc", "free", "memcpy", "memset", "strlen", "gx_wcslen", "memcmp", "memchr",
            "gx_wmemchr", "gx_wmemcmp", "gx_inf", "gx_inff", "gx_nan", "gx_nanf", "gx_nans", "gx_nansf",
            "atexit", "_Init_thread_header", "_Init_thread_footer"
        };
        if (rt_index >= sizeof(names) / sizeof(names[0])) return UINT32_MAX;
        if (rt_index == 5 || (rt_index >= 8 && rt_index <= 15)) return sym_helper(names[rt_index]);
        return intern_symbol(SYM_LIBRARY, "L:" + std::to_string(rt_index), names[rt_index], UINT32_MAX);
    }

    // ------------------------------------------------------------ emit helpers
    uint32_t emit(FnCtx& f, uint8_t op, uint8_t r1 = 0, uint8_t r2 = 0, uint64_t imm = 0, uint32_t aux = 0) {
        IrOp o{};
        o.op = op; o.r1 = r1; o.r2 = r2; o.flags = 0; o.aux = aux; o.imm = imm;
        if (!f.pending.empty()) {
            o.flags |= 1;
            for (int id : f.pending) f.labels[(size_t)id] = (int64_t)f.ops.size();
            f.pending.clear();
        }
        f.ops.push_back(o);
        return (uint32_t)f.ops.size() - 1;
    }
    uint32_t new_label(FnCtx& f) { f.labels.push_back(-1); return (uint32_t)f.labels.size() - 1; }
    uint32_t user_label(FnCtx& f, uint32_t tok) {
        auto it = f.user_label.find(tok);
        if (it != f.user_label.end()) return (uint32_t)it->second;
        uint32_t id = new_label(f);
        f.user_label[tok] = (int)id;
        return id;
    }
    void bind_label(FnCtx& f, uint32_t l) { f.pending.push_back((int)l); }
    uint32_t emit_jmp(FnCtx& f, uint32_t label) {
        uint32_t at = emit(f, IR_JMP, 0, 0, 0);
        f.fixups.push_back({ at, (int)label });
        return at;
    }
    uint32_t emit_jcc(FnCtx& f, uint8_t cc, uint32_t label) {
        uint32_t at = emit(f, IR_JCC, cc, 0, 0);
        f.fixups.push_back({ at, (int)label });
        return at;
    }
    void emit_mov_ri64(FnCtx& f, uint8_t r, uint64_t v) { emit(f, IR_MOV_RI64, r, 0, v); }
    void emit_mov_rr64(FnCtx& f, uint8_t d, uint8_t s) { emit(f, IR_MOV_RR64, d, s); }
    void emit_mov_rr32(FnCtx& f, uint8_t d, uint8_t s) { emit(f, IR_MOV_RR32, d, s); }
    void emit_lea(FnCtx& f, uint8_t d, uint8_t b, int64_t disp) { emit(f, IR_LEA, d, b, (uint64_t)disp, 0); }
    void emit_mov_rm(FnCtx& f, uint8_t d, uint8_t b, int64_t disp) { emit(f, IR_MOV_RM64, d, b, (uint64_t)disp, 0); }
    void emit_mov_mr(FnCtx& f, uint8_t b, uint8_t s, int64_t disp) { emit(f, IR_MOV_MR64, b, s, (uint64_t)disp, 0); }
    void emit_add_ri64(FnCtx& f, uint8_t r, int64_t imm) { emit(f, IR_ADD_RI64, r, 0, (uint64_t)imm); }
    void emit_sub_ri64(FnCtx& f, uint8_t r, int64_t imm) { emit(f, IR_SUB_RI64, r, 0, (uint64_t)imm); }
    void emit_cmp_rr64(FnCtx& f, uint8_t a, uint8_t b) { emit(f, IR_CMP_RR64, a, b); }
    void emit_test_rr64(FnCtx& f, uint8_t a, uint8_t b) { emit(f, IR_TEST_RR64, a, b); }
    void emit_setcc(FnCtx& f, uint8_t cc) { emit(f, IR_SETCC, cc, RAX); }
    void emit_leave(FnCtx& f) { emit(f, IR_LEAVE); }
    void emit_ret(FnCtx& f) { emit(f, IR_RET, f.ret_kind); }
    void emit_push(FnCtx& f, uint8_t r) { emit(f, IR_PUSH, r); }
    void emit_pop(FnCtx& f, uint8_t r) { emit(f, IR_POP, r); }
    void emit_call1(FnCtx& f, uint32_t sym, uint8_t argreg) {
        // Matches lower_call's dynamic home-space reserve so optimizer frame shrink stays safe.
        emit_mov_rr64(f, R11, RSP);
        emit_sub_ri64(f, RSP, 16);
        emit(f, IR_AND_RI64, RSP, 0, (uint64_t)(int64_t)-16);
        emit(f, IR_MOV_MR64, RSP, R11, 0, 0);
        emit_sub_ri64(f, RSP, 32);
        emit_mov_rr64(f, argreg, RAX);
        emit(f, IR_CALL_SYM, 0, 0, sym, CALL_ARGS | 1u);
        emit_add_ri64(f, RSP, 32);
        emit(f, IR_MOV_RM64, RSP, RSP, 0, 0);
    }
    int64_t scratch_off(const FnCtx& f, uint32_t slot) const { return -(f.local_bytes + 8 * (int64_t)(slot + 1)); }
    int64_t argstage_off(const FnCtx& f, uint32_t slot) const { return -(f.local_bytes + 8 * (int64_t)SCRATCH_SLOTS + 8 * (int64_t)(slot + 1)); }
    int64_t retbuf_off(const FnCtx& f) const { return -(f.local_bytes + 8 * (int64_t)SCRATCH_SLOTS + 8 * (int64_t)ARGSTAGE_SLOTS + 16); }
    int64_t calltemp_base_mag(const FnCtx& f) const { return f.local_bytes + 8 * (int64_t)SCRATCH_SLOTS + 8 * (int64_t)ARGSTAGE_SLOTS + 32; }
    int64_t alloc_calltemp(FnCtx& f, int64_t size, int64_t align = 1) {
        if (size <= 0) size = 1;
        if (align < 1) align = 1;
        if (align > 16) align = 16;
        int64_t base = calltemp_base_mag(f);
        int64_t end = base + f.calltemp_used + size;
        int64_t mag = (end + align - 1) / align * align;
        f.calltemp_used = mag - base;
        return -mag;
    }
    static int64_t align16(int64_t v) { return (v + 15) & ~(int64_t)15; }
    void save_rax(FnCtx& f, uint32_t slot) { emit(f, IR_MOV_MR64, RBP, RAX, (uint64_t)scratch_off(f, slot), 0); }
    void load_rax(FnCtx& f, uint32_t slot) { emit(f, IR_MOV_RM64, RAX, RBP, (uint64_t)scratch_off(f, slot), 0); }
    bool alloc_scratch(FnCtx& f, uint32_t& slot) {
        if (f.sp >= SCRATCH_SLOTS) return gap(f, "scratch", "expression nesting exceeds prototype scratch slots");
        slot = f.sp++;
        return true;
    }
    void free_scratch(FnCtx& f) { if (f.sp) f.sp--; }

    // ------------------------------------------------------------ type helpers
    uint32_t enum_underlying(u32 t) {
        bool sb = bad; bad = false;
        u32 u = underlying(t);
        if (bad || !u) u = K_INT;
        bad = sb;
        return u;
    }
    uint32_t base_kind(u32 t) {
        t = nocv(t);
        if (ty(t).k == K_ENUM) t = nocv(enum_underlying(t));
        return ty(t).k;
    }
    int scalar_bytes(u32 t) {
        u32 u = nocv(t);
        if (ty(u).k == K_MEMPTR) return ty(nocv(ty(u).a)).k == K_FUNC ? 8 : 4;
        return (int)bits_of(base_kind(t));
    }
    bool type_unsigned(u32 t) {
        t = nocv(t);
        if (ty(t).k == K_ENUM) t = nocv(enum_underlying(t));
        return is_unsigned(t);
    }
    bool size_of(FnCtx& f, u32 t, int64_t& out) {
        bool sb = bad; bad = false; u32 al = 1;
        u32 z = sizeof_type(t, 1, al);
        bool failed = bad != 0;
        bad = sb;
        if (failed) return gap(f, "sizeof", "could not compute type size (incomplete or unsupported layout)");
        out = (int64_t)z;
        return true;
    }
    uint32_t common_safe(u32 a, u32 b) {
        bool sb = bad; bad = false;
        u32 c = common(a, b);
        bad = sb;
        return c;
    }
    bool normalize(FnCtx& f, u32 t) {
        uint32_t k = base_kind(t);
        switch (k) {
        case K_CHAR: case K_SCHAR: emit(f, IR_MOVSX_RR8, RAX, RAX); break;
        case K_UCHAR: emit(f, IR_MOVZX_RR8, RAX, RAX); break;
        case K_WCHAR: case K_CHAR16: case K_USHORT: emit(f, IR_MOVZX_RR16, RAX, RAX); break;
        case K_SHORT: emit(f, IR_MOVSX_RR16, RAX, RAX); break;
        case K_INT: case K_LONG: emit(f, IR_MOVSXD_RR, RAX, RAX); break;
        case K_UINT: case K_ULONG: case K_CHAR32: emit_mov_rr32(f, RAX, RAX); break;
        case K_BOOL: emit(f, IR_AND_RI32, RAX, 0, 1u); break;
        case K_LLONG: case K_ULLONG: case K_PTR: case K_NULLPTR: break;
        case K_MEMPTR: if (scalar_bytes(t) == 4) emit_mov_rr32(f, RAX, RAX); break;
        default: break;
        }
        return true;
    }
    bool load_scalar_from(FnCtx& f, u32 t, uint8_t base, int64_t disp) {
        if (base_kind(t) == K_MEMPTR) {
            emit(f, scalar_bytes(t) == 8 ? IR_MOV_RM64 : IR_MOV_RM32, RAX, base, (uint64_t)disp, 0);
            return true;
        }
        if (is_float(t)) {
            uint32_t k = base_kind(t);
            if (k == K_LDOUBLE) return gap(f, "X_TOK", "long double is not supported");
            if (k == K_FLOAT) emit(f, IR_MOVSS_XM, XMM0, base, (uint64_t)disp, 0);
            else emit(f, IR_MOVSD_XM, XMM0, base, (uint64_t)disp, 0);
            return true;
        }
        uint32_t k = base_kind(t);
        int sz = scalar_bytes(t);
        if (k == K_BOOL) { emit(f, IR_MOVZX_RM8, RAX, base, (uint64_t)disp, 0); return true; }
        if (sz == 8) { emit(f, IR_MOV_RM64, RAX, base, (uint64_t)disp, 0); return true; }
        if (sz == 4) {
            if (type_unsigned(t)) emit(f, IR_MOV_RM32, RAX, base, (uint64_t)disp, 0);
            else emit(f, IR_MOVSXD_RM, RAX, base, (uint64_t)disp, 0);
            return true;
        }
        if (sz == 2) {
            if (type_unsigned(t)) emit(f, IR_MOVZX_RM16, RAX, base, (uint64_t)disp, 0);
            else emit(f, IR_MOVSX_RM16, RAX, base, (uint64_t)disp, 0);
            return true;
        }
        if (sz == 1) {
            if (type_unsigned(t)) emit(f, IR_MOVZX_RM8, RAX, base, (uint64_t)disp, 0);
            else emit(f, IR_MOVSX_RM8, RAX, base, (uint64_t)disp, 0);
            return true;
        }
        return gap(f, "type", "unsupported scalar size");
    }
    bool store_scalar_to(FnCtx& f, u32 t, uint8_t base, int64_t disp) {
        if (base_kind(t) == K_MEMPTR) {
            emit(f, scalar_bytes(t) == 8 ? IR_MOV_MR64 : IR_MOV_MR32, base, RAX, (uint64_t)disp, 0);
            return true;
        }
        if (is_float(t)) {
            uint32_t k = base_kind(t);
            if (k == K_FLOAT) emit(f, IR_MOVSS_MX, base, XMM0, (uint64_t)disp, 0);
            else if (k == K_DOUBLE) emit(f, IR_MOVSD_MX, base, XMM0, (uint64_t)disp, 0);
            else return gap(f, "type", "long double is not supported");
            return true;
        }
        int sz = scalar_bytes(t);
        switch (sz) {
        case 8: emit(f, IR_MOV_MR64, base, RAX, (uint64_t)disp, 0); return true;
        case 4: emit(f, IR_MOV_MR32, base, RAX, (uint64_t)disp, 0); return true;
        case 2: emit(f, IR_MOV_MR16, base, RAX, (uint64_t)disp, 0); return true;
        case 1: emit(f, IR_MOV_MR8, base, RAX, (uint64_t)disp, 0); return true;
        default: return gap(f, "type", "unsupported scalar store size");
        }
    }
    bool load_class_bits(FnCtx& f, int64_t size) {
        // RAX = address; returns the small struct bits in RAX (Windows x64: 1/2/4/8 bytes in RAX).
        switch (size) {
        case 1: emit(f, IR_MOVZX_RM8, RAX, RAX, 0, 0); return true;
        case 2: emit(f, IR_MOVZX_RM16, RAX, RAX, 0, 0); return true;
        case 4: emit(f, IR_MOV_RM32, RAX, RAX, 0, 0); return true;
        case 8: emit(f, IR_MOV_RM64, RAX, RAX, 0, 0); return true;
        default: return gap(f, "class-return", "small class return size must be 1, 2, 4 or 8 bytes");
        }
    }
    bool save_value_slot(FnCtx& f, u32 slot, u32 t) {
        int64_t off = scratch_off(f, slot);
        if (is_float(t)) {
            if (base_kind(t) == K_FLOAT) emit(f, IR_MOVSS_MX, RBP, XMM0, (uint64_t)off, 0);
            else emit(f, IR_MOVSD_MX, RBP, XMM0, (uint64_t)off, 0);
        } else {
            emit(f, IR_MOV_MR64, RBP, RAX, (uint64_t)off, 0);
        }
        return true;
    }
    bool load_value_slot(FnCtx& f, u32 slot, u32 t) {
        int64_t off = scratch_off(f, slot);
        if (is_float(t)) {
            if (base_kind(t) == K_FLOAT) emit(f, IR_MOVSS_XM, XMM0, RBP, (uint64_t)off, 0);
            else emit(f, IR_MOVSD_XM, XMM0, RBP, (uint64_t)off, 0);
        } else {
            emit(f, IR_MOV_RM64, RAX, RBP, (uint64_t)off, 0);
        }
        return true;
    }

    // ------------------------------------------------------------ conversions
    bool convert_value(FnCtx& f, u32 from, u32 to) {
        if (!to || !from) return true;
        if (nocv(to) == K_VOID) return true;
        const bool from_ref = isref(from), to_ref = isref(to);
        const bool from_class = is_class(from), from_arr = is_arr(from);
        from = noref(from); to = noref(to);
        bool from_ptr = false, to_ptr = false;
        if (from_ref || from_arr) {
            from_ptr = true; // reference/array values lower to their address in RAX
        } else if (from_class) {
            // Class values also carry their address in RAX; internal sema casts can treat them as pointers.
            if (is_class(to)) return true;
            if (is_ptr(to) || base_kind(to) == K_BOOL) from_ptr = true;
            else return gap(f, "X_CAST", "cast between class/array and another type (kind " +
                std::to_string((int)ty(nocv(from)).k) + " -> " + std::to_string((int)ty(nocv(to)).k) + ")");
        }
        if (to_ref) to_ptr = true;
        bool ff = !from_ptr && is_float(from), tf = !to_ptr && is_float(to);
        uint32_t fk = from_ptr ? (uint32_t)K_PTR : base_kind(from);
        uint32_t tk = to_ptr ? (uint32_t)K_PTR : base_kind(to);
        if (tk == K_VOID) return true;
        if (tk == K_BOOL) {
            if (ff) {
                emit(f, IR_PXOR_XX, XMM1, XMM1);
                emit(f, fk == K_FLOAT ? IR_UCOMISS : IR_UCOMISD, XMM0, XMM1);
                emit_setcc(f, CC_NE);
            } else {
                emit_test_rr64(f, RAX, RAX);
                emit_setcc(f, CC_NE);
            }
            return true;
        }
        if (tf) {
            if (ff) {
                if (fk != tk) {
                    if (tk == K_FLOAT) emit(f, IR_CVTSD2SS, XMM0, XMM0);
                    else emit(f, IR_CVTSS2SD, XMM0, XMM0);
                }
                return true;
            }
            if (!from_ptr && (is_class(from) || is_arr(from))) return gap(f, "X_CAST", "conversion from class/array to float");
            if (tk == K_FLOAT) emit(f, IR_CVTSI2SS64, XMM0, RAX);
            else emit(f, IR_CVTSI2SD64, XMM0, RAX);
            return true;
        }
        if (ff) {
            if (fk == K_FLOAT) emit(f, IR_CVTTSS2SI64, RAX, XMM0);
            else emit(f, IR_CVTTSD2SI64, RAX, XMM0);
            return normalize(f, to);
        }
        if (!from_ptr && !to_ptr && (is_class(from) || is_class(to) || is_arr(from) || is_arr(to))) {
            if (is_arr(from) && is_ptr(to)) return true; // array-to-pointer decay: value is already the address
            if (nocv(from) == nocv(to)) return true;
            return gap(f, "X_CAST", "cast between class/array and another type (kind " +
                std::to_string((int)ty(nocv(from)).k) + " -> " + std::to_string((int)ty(nocv(to)).k) + ")");
        }
        return normalize(f, to);
    }

    // ------------------------------------------------------------ bit-fields
    void emit_load_unit_raw(FnCtx& f, u32 t, uint8_t base, int64_t disp) {
        int sz = scalar_bytes(t);
        if (sz == 8) emit(f, IR_MOV_RM64, RAX, base, (uint64_t)disp, 0);
        else if (sz == 4) emit(f, IR_MOV_RM32, RAX, base, (uint64_t)disp, 0);
        else if (sz == 2) emit(f, IR_MOVZX_RM16, RAX, base, (uint64_t)disp, 0);
        else emit(f, IR_MOVZX_RM8, RAX, base, (uint64_t)disp, 0);
    }
    bool bitfield_info(FnCtx& f, u32 cls, i32 mem, int64_t& out_off, int& out_bit, int& out_width, u32& out_type) {
        cls = nocv(cls);
        i32 d = def_of(cls);
        if (d < 0) return false;
        const bool sb = bad; bad = false;
        const u32 pk = win_pack_of(d);
        u32 off = 0, al = 1; bool any = false, pb = false;
        u32 b[8]; const u32 nb = bases(cls, b);
        for (u32 i = 0; i < nb; i++) pb |= poly(b[i]);
        if (poly(cls) && !pb) { off = al = 8; any = true; }
        u32 o[8]; layout(b, nb, o);
        for (u32 j = 0; j < nb && !bad; j++) {
            const u32 i = o[j]; u32 a = 1; const u32 z = sizeof_type(b[i], 1, a);
            u32 ea = a;
            if (pk) { const u32 c = a > pk ? pk : a; const u32 xa = win_xalign(b[i], 1); ea = xa > c ? xa : c; }
            if (is_empty(b[i])) continue;
            if (ea > al) al = ea; off = (off + ea - 1) / ea * ea + z; any = true;
        }
        u32 unit = 0, filled = 0;
        bool found = false;
        for (i32 m = en(d).child; m >= 0 && !bad; m = en(m).sib) {
            const Ent& e = en(m);
            if (e.kind != E_VAR || (e.flags & F_STATIC)) continue;
            u32 ft = var_type({ N_ENT, 0, m, cls, 0 });
            if (!ft) break;
            u32 a = 1; const u32 z = sizeof_type(ft, 1, a);
            if (bad) break;
            const u32 reqm = win_req_align((u32)m, cls, 1);
            if (bad) break;
            u32 ea = a;
            if (reqm) { if (reqm > ea) ea = reqm; }
            else if (pk) { const u32 c = a > pk ? pk : a; const u32 xa = win_xalign(ft, 1); ea = xa > c ? xa : c; }
            if (e.bits) {
                const u32 w = bit_width(m, cls);
                if (bad) break;
                if (!w) { unit = 0; filled = 0; continue; }
                any = true;
                if (en(d).flags & F_UNION) { if (z > off) off = z; continue; }
                if (unit == z && filled + w <= 8 * z) {
                    if (m == mem) {
                        out_off = (int64_t)(off - z); out_bit = (int)filled; out_width = (int)w; out_type = ft; found = true;
                        break;
                    }
                    filled += w; continue;
                }
                if (ea > al) al = ea;
                unit = z; filled = w; off = (off + ea - 1) / ea * ea + z;
                if (m == mem) {
                    out_off = (int64_t)(off - z); out_bit = 0; out_width = (int)w; out_type = ft; found = true;
                    break;
                }
                continue;
            }
            unit = 0; filled = 0;
            if (ea > al) al = ea;
            off = (off + ea - 1) / ea * ea + z; any = true;
        }
        bool ok = found && !bad;
        bad = sb;
        (void)f; (void)al; (void)any;
        return ok;
    }
    bool lower_bitfield_read(FnCtx& f, u32 n, const Node& x) {
        (void)n;
        u32 bt = nd(x.a).t;
        if (!bt) return gap(f, "bitfield", "bit-field base has no type");
        int64_t bo = 0; int bit = 0, width = 0; u32 ut = 0;
        if (!bitfield_info(f, bt, (i32)x.b, bo, bit, width, ut))
            return gap(f, "bitfield", "could not compute bit-field layout");
        if (!lower_addr(f, x.a)) return false;
        if (bo) emit_add_ri64(f, RAX, bo);
        emit_mov_rr64(f, RCX, RAX);
        emit_load_unit_raw(f, ut, RCX, 0);
        if (bit) { emit_mov_ri64(f, RCX, bit); emit(f, IR_SHR_CL64, RAX, 0); }
        uint64_t mask = width >= 64 ? ~0ull : ((1ull << width) - 1);
        emit(f, IR_AND_RI64, RAX, 0, mask);
        if (!type_unsigned(x.t) && width < 64) {
            int sh = 64 - width;
            emit_mov_ri64(f, RCX, sh); emit(f, IR_SHL_CL64, RAX, 0);
            emit_mov_ri64(f, RCX, sh); emit(f, IR_SAR_CL64, RAX, 0);
        }
        return normalize(f, x.t);
    }
    bool lower_bitfield_assign(FnCtx& f, const Node& x, u64 op) {
        if (op != '=') return gap(f, "X_ASSIGN", "bit-field compound assignment is not supported");
        const Node y = nd(x.a);
        u32 bt = nd(y.a).t;
        if (!bt) return gap(f, "bitfield", "bit-field base has no type");
        int64_t bo = 0; int bit = 0, width = 0; u32 ut = 0;
        if (!bitfield_info(f, bt, (i32)y.b, bo, bit, width, ut))
            return gap(f, "bitfield", "could not compute bit-field layout");
        u32 t = x.t ? x.t : ut;
        if (!lower_addr(f, y.a)) return false;
        if (bo) emit_add_ri64(f, RAX, bo);
        uint32_t a_s = 0, v_s = 0, r_s = 0;
        if (!alloc_scratch(f, a_s)) return false;
        if (!alloc_scratch(f, v_s)) { free_scratch(f); return false; }
        if (!alloc_scratch(f, r_s)) { free_scratch(f); free_scratch(f); return false; }
        save_rax(f, a_s);
        bool ok = lower_value(f, x.b) &&
                  convert_value(f, nd(x.b).t, t);
        if (!ok) { free_scratch(f); free_scratch(f); free_scratch(f); return false; }
        uint64_t fmask = width >= 64 ? ~0ull : ((1ull << width) - 1);
        emit(f, IR_AND_RI64, RAX, 0, fmask);
        save_rax(f, r_s);
        if (bit) { emit_mov_ri64(f, RCX, bit); emit(f, IR_SHL_CL64, RAX, 0); }
        save_rax(f, v_s);
        load_rax(f, a_s);
        emit_mov_rr64(f, RCX, RAX);
        emit_load_unit_raw(f, ut, RCX, 0); // old unit
        emit_mov_rr64(f, RDX, RAX);
        load_rax(f, v_s);
        emit_mov_rr64(f, R10, RAX); // new shifted bits
        emit_mov_rr64(f, RAX, RDX);
        uint64_t clear = ~(fmask << bit);
        emit(f, IR_AND_RI64, RAX, 0, clear);
        emit(f, IR_OR_RR64, RAX, R10);
        emit_mov_rr64(f, RDX, RAX);
        load_rax(f, a_s);
        emit_mov_rr64(f, RCX, RAX);
        emit_mov_rr64(f, RAX, RDX);
        ok = store_scalar_to(f, ut, RCX, 0);
        if (ok) {
            load_rax(f, r_s);
            if (!type_unsigned(t) && width < 64) {
                int sh = 64 - width;
                emit_mov_ri64(f, RCX, sh); emit(f, IR_SHL_CL64, RAX, 0);
                emit_mov_ri64(f, RCX, sh); emit(f, IR_SAR_CL64, RAX, 0);
            }
            ok = normalize(f, t);
        }
        free_scratch(f); free_scratch(f); free_scratch(f);
        return ok;
    }

    // ------------------------------------------------------------ address lowering
    bool lower_addr(FnCtx& f, u32 n) {
        if (f.gap_flag) return false;
        if (!n) return gap(f, "node", "empty lvalue node");
        if (++f.depth > 512) return gap(f, "depth", "lowering recursion too deep");
        const Node x = nd(n);
        bool ok = false;
        switch (x.op) {
        case X_DEREF:
            ok = lower_value(f, x.a);
            break;
        case X_LOCAL: {
            if (x.b) {
                auto mi = f.local_maybe_off.find(x.a);
                if (mi == f.local_maybe_off.end()) { ok = gap(f, "X_LOCAL", "maybe-built flag local has no stack slot"); break; }
                emit_lea(f, RAX, RBP, mi->second);
                ok = true;
                break;
            }
            auto its = f.local_static_sym.find(x.a);
            if (its != f.local_static_sym.end()) {
                emit(f, IR_LEA_RIP_RELOC, RAX, REL_SYM, its->second, 0);
                ok = true;
                break;
            }
            auto it = f.local_off.find(x.a);
            if (it == f.local_off.end()) { ok = gap(f, "X_LOCAL", "local has no stack slot (static or unsupported storage)"); break; }
            if (f.local_indirect.count(x.a)) emit_mov_rm(f, RAX, RBP, it->second);
            else emit_lea(f, RAX, RBP, it->second);
            ok = true;
            break;
        }
        case X_GLOBAL: {
            uint32_t sid = sym_data(x.a);
            emit(f, IR_LEA_RIP_RELOC, RAX, REL_SYM, sid, 0);
            ok = true;
            break;
        }
        case X_FIELD: {
            const Ent& m = en((i32)x.b);
            if (m.bits) { ok = gap(f, "bitfield", "bit-field access is not supported"); break; }
            const Node& bn = nd(x.a);
            bool bad_base = false;
            if (bn.op == X_BASE) {
                u32 objt = nd(bn.a).t;
                u32 bt0 = bn.t;
                bool sb0 = bad; bad = false;
                bool valid = objt && bt0 && ty(nocv(objt)).k == K_CLASS && ty(nocv(bt0)).k == K_CLASS &&
                             derives(nocv(objt), nocv(bt0));
                bad = sb0;
                bad_base = !valid;
            }
            if (bad_base) {
                // Work around an unsequenced-argument front artifact on X_BASE nodes built by
                // aggregate initialization: recover the base that owns the field from the object.
                u32 objt = nd(bn.a).t;
                u32 owner = 0; i64 boff = 0, foff = 0;
                bool found = false;
                if (objt && ty(nocv(objt)).k == K_CLASS) {
                    u32 qb[16]; u32 qn = 0;
                    u32 b[8]; const u32 nb = bases(nocv(objt), b);
                    for (u32 i = 0; i < nb && qn < 16; i++) qb[qn++] = b[i];
                    for (u32 qi = 0; qi < qn && !found; qi++) {
                        u32 cand = qb[qi];
                        bool sb = bad; bad = false;
                        i64 fo = offset(nocv(cand), (i32)x.b, 1);
                        bool okf = bad == 0; bad = sb;
                        if (!okf) {
                            u32 cb[8]; const u32 cnb = bases(nocv(cand), cb);
                            for (u32 j = 0; j < cnb && qn < 16; j++) qb[qn++] = cb[j];
                            continue;
                        }
                        sb = bad; bad = false;
                        i64 bo = base_off(nocv(objt), nocv(cand), 1);
                        bool okb = bad == 0; bad = sb;
                        if (okb) { owner = cand; boff = bo; foff = fo; found = true; }
                    }
                }
                if (!found) { ok = gap(f, "X_FIELD", "could not compute field offset"); break; }
                if (!lower_addr(f, bn.a)) { ok = false; break; }
                i64 total = boff + foff;
                if (total) {
                    if (total < -2147483648LL || total > 2147483647LL) { ok = gap(f, "X_FIELD", "field offset out of range"); break; }
                    emit_add_ri64(f, RAX, total);
                }
                (void)owner;
                ok = true;
                break;
            }
            if (!lower_addr(f, x.a)) { ok = false; break; }
            u32 bt = nd(x.a).t;
            if (!bt) { ok = gap(f, "X_FIELD", "field base has no type"); break; }
            bool sb = bad; bad = false;
            i64 off = offset(nocv(bt), (i32)x.b, 1);
            bool failed = bad != 0; bad = sb;
            if (failed) { ok = gap(f, "X_FIELD", "could not compute field offset"); break; }
            if (off) {
                if (off < -2147483648LL || off > 2147483647LL) { ok = gap(f, "X_FIELD", "field offset out of range"); break; }
                emit_add_ri64(f, RAX, off);
            }
            ok = true;
            break;
        }
        case X_BASE: {
            u32 whole = nd(x.a).t;
            if (!whole) { ok = gap(f, "X_BASE", "base object has no type"); break; }
            if (!lower_addr(f, x.a)) { ok = false; break; }
            if (!x.c) {
                bool sb = bad; bad = false;
                u32 wc = nocv(whole), bc = nocv(x.t);
                if (wc == bc) {
                    // no adjustment
                } else {
                    i64 off = base_off(wc, bc, 1);
                    if (bad || !off) { bad = sb; if (bad) { ok = gap(f, "X_BASE", "could not compute base offset"); break; } }
                    else emit_add_ri64(f, RAX, off);
                }
                bad = sb;
            }
            ok = true;
            break;
        }
        case X_HOLE:
            if (!x.a) { ok = gap(f, "unplaced-hole", "class value without storage (unplaced X_HOLE)"); break; }
            ok = lower_addr(f, x.a);
            break;
        case X_VPTR:
            ok = lower_addr(f, x.a);
            break;
        case X_STR: {
            if (!x.a || x.a >= D->ntok) { ok = gap(f, "X_STR", "bad string token"); break; }
            std::string bytes = decode_string_tokens(x.a, x.b, string_unit_bytes(x.t));
            uint32_t sid = sym_string(n, bytes);
            emit(f, IR_LEA_RIP_RELOC, RAX, REL_SYM, sid, 0);
            ok = true;
            break;
        }
        case X_UUIDOF: {
            uint8_t g[16];
            if (!win_guid_bytes(D->src + x.a, g)) { ok = gap(f, "X_UUIDOF", "bad uuid string"); break; }
            emit(f, IR_LEA_RIP_RELOC, RAX, REL_SYM, sym_guid(x.a, g), 0);
            ok = true;
            break;
        }
        case X_COMMA:
            if (!lower_value(f, x.a)) { ok = false; break; }
            ok = lower_addr(f, x.b);
            break;
        default:
            ok = gap_node(f, "unsupported lvalue", n);
            break;
        }
        f.depth--;
        return ok;
    }

    bool load_address_value(FnCtx& f, u32 t) {
        if (!t) return true; // vptr-ish access, leave address in RAX
        if (ty(nocv(t)).k == K_FUNC) return true; // function designator decays to its address
        if (isref(t)) { emit(f, IR_MOV_RM64, RAX, RAX, 0, 0); return true; } // reference value is the stored referent address
        if (is_float(t) || is_class(t) || is_arr(t)) {
            if (is_float(t)) return load_scalar_from(f, t, RAX, 0);
            return true; // class/array value is its address
        }
        return load_scalar_from(f, t, RAX, 0);
    }

    // ------------------------------------------------------------ value lowering
    bool lower_value(FnCtx& f, u32 n) {
        if (f.gap_flag) return false;
        if (!n) return gap(f, "node", "empty expression node");
        if (++f.depth > 512) return gap(f, "depth", "lowering recursion too deep");
        const Node x = nd(n);
        bool ok = false;
        switch (x.op) {
        case X_ICE:
            emit_mov_ri64(f, RAX, 0); ok = true; break;
        case X_INT: {
            uint64_t v = (uint64_t)x.a | ((uint64_t)x.b << 32);
            if (is_float(x.t)) {
                double d = 0.0; // print.cuh writes float X_INT as 0.0/0.0f
                uint64_t bits = 0; memcpy(&bits, &d, sizeof bits);
                emit_mov_ri64(f, RAX, bits);
                if (base_kind(x.t) == K_FLOAT) emit(f, IR_MOVD_XR, XMM0, RAX);
                else emit(f, IR_MOVQ_XR, XMM0, RAX);
            } else {
                emit_mov_ri64(f, RAX, v);
                normalize(f, x.t ? x.t : K_INT);
            }
            ok = true;
            break;
        }
        case X_TOK: {
            if (!x.a || x.a >= D->ntok) { ok = gap(f, "X_TOK", "bad token"); break; }
            std::string s = ntext(x.a);
            if (is_float(x.t)) {
                if (base_kind(x.t) == K_LDOUBLE) { ok = gap(f, "long-double", "long double literal is not supported"); break; }
                if (base_kind(x.t) == K_FLOAT) {
                    float fv = std::strtof(s.c_str(), nullptr);
                    uint32_t bits = 0; memcpy(&bits, &fv, sizeof bits);
                    emit_mov_ri64(f, RAX, bits);
                    emit(f, IR_MOVD_XR, XMM0, RAX);
                } else {
                    double dv = std::strtod(s.c_str(), nullptr);
                    uint64_t bits = 0; memcpy(&bits, &dv, sizeof bits);
                    emit_mov_ri64(f, RAX, bits);
                    emit(f, IR_MOVQ_XR, XMM0, RAX);
                }
            } else {
                unsigned long long v = std::strtoull(s.c_str(), nullptr, 0);
                emit_mov_ri64(f, RAX, (uint64_t)v);
                normalize(f, x.t ? x.t : K_INT);
            }
            ok = true;
            break;
        }
        case X_STR: {
            std::string bytes = decode_string_tokens(x.a, x.b, string_unit_bytes(x.t));
            uint32_t sid = sym_string(n, bytes);
            emit(f, IR_LEA_RIP_RELOC, RAX, REL_SYM, sid, 0);
            ok = true;
            break;
        }
        case X_LOCAL: {
            if (x.b) {
                auto mi = f.local_maybe_off.find(x.a);
                if (mi == f.local_maybe_off.end()) { ok = gap(f, "X_LOCAL", "maybe-built flag local has no stack slot"); break; }
                emit(f, IR_MOVZX_RM8, RAX, RBP, (uint64_t)(int64_t)mi->second, 0);
                ok = true;
                break;
            }
            const Node& lv = nd(x.a);
            auto its = f.local_static_sym.find(x.a);
            if (its != f.local_static_sym.end()) {
                emit(f, IR_LEA_RIP_RELOC, RAX, REL_SYM, its->second, 0);
                ok = load_address_value(f, lv.t ? lv.t : x.t);
                break;
            }
            auto it = f.local_off.find(x.a);
            if (it == f.local_off.end()) { ok = gap(f, "X_LOCAL", "local has no stack slot"); break; }
            if (f.local_indirect.count(x.a)) {
                emit_mov_rm(f, RAX, RBP, it->second); // slot holds the address of a by-value class parameter
                ok = true;
                break;
            }
            if (lv.c & LF_BYPTR) {
                emit_mov_rm(f, RAX, RBP, it->second); // slot holds a pointer
                ok = true;
                break;
            }
            emit_lea(f, RAX, RBP, it->second);
            ok = load_address_value(f, lv.t ? lv.t : x.t);
            break;
        }
        case X_SELF:
            if (!f.has_self) { ok = gap(f, "X_SELF", "self value in a function without self"); break; }
            emit_mov_rm(f, RAX, RBP, f.self_off);
            ok = true;
            break;
        case X_GLOBAL: {
            uint32_t sid = sym_data(x.a);
            emit(f, IR_LEA_RIP_RELOC, RAX, REL_SYM, sid, 0);
            ok = load_address_value(f, x.t);
            break;
        }
        case X_FN:
            emit(f, IR_LEA_RIP_RELOC, RAX, REL_SYM, sym_func(x.a), 0);
            ok = true;
            break;
        case X_ADDR:
            ok = lower_addr(f, x.a);
            break;
        case X_DEREF:
            if (!lower_value(f, x.a)) { ok = false; break; }
            ok = load_address_value(f, x.t);
            break;
        case X_FIELD:
            if (en((i32)x.b).bits) ok = lower_bitfield_read(f, n, x);
            else ok = lower_addr(f, n) && load_address_value(f, x.t);
            break;
        case X_BASE:
            ok = lower_addr(f, n);
            if (ok && !is_class(x.t)) ok = load_address_value(f, x.t);
            break;
        case X_HOLE:
            if (!x.a) { ok = gap(f, "unplaced-hole", "unplaced X_HOLE used as a value"); break; }
            ok = is_class(x.t) || is_arr(x.t) || !x.t ? lower_addr(f, x.a) : lower_value(f, x.a);
            break;
        case X_INIT:
            if (!x.a) { ok = gap(f, "X_INIT", "X_INIT without build expression"); break; }
            if (!lower_value(f, x.a)) { ok = false; break; }
            if (x.b && nd(x.b).op == X_HOLE && nd(x.b).a) ok = lower_addr(f, x.b);
            else ok = true;
            break;
        case X_VTABLE: {
            emit(f, IR_LEA_RIP_RELOC, RAX, REL_SYM, sym_data(x.a), 0);
            if (x.a < D->cnt[C_INST] && vtable_col_ok(D->inst[x.a])) emit_add_ri64(f, RAX, 8);
            ok = true;
            break;
        }
        case X_VPTR:
            ok = lower_addr(f, x.a);
            if (ok) { emit(f, IR_MOV_RM64, RAX, RAX, 0, 0); ok = true; }
            break;
        case X_UN:
            ok = lower_unary(f, n);
            break;
        case X_POST:
            ok = lower_incdec(f, n, false);
            break;
        case X_BIN:
            ok = lower_binary(f, n);
            break;
        case X_ASSIGN:
            ok = lower_assign(f, n);
            break;
        case X_COND:
            ok = lower_cond(f, n);
            break;
        case X_COMMA:
            ok = lower_value(f, x.a) && lower_value(f, x.b);
            break;
        case X_CALL:
            ok = lower_call(f, n);
            break;
        case X_CAST:
            ok = lower_cast(f, n);
            break;
        case X_ZERO:
            ok = lower_zero(f, n);
            break;
        case X_TYPEID:
            emit(f, IR_LEA_RIP_RELOC, RAX, REL_SYM, sym_typeinfo(x.a), 0);
            ok = true;
            break;
        case X_UUIDOF: {
            uint8_t g[16];
            if (!win_guid_bytes(D->src + x.a, g)) { ok = gap(f, "X_UUIDOF", "bad uuid string"); break; }
            emit(f, IR_LEA_RIP_RELOC, RAX, REL_SYM, sym_guid(x.a, g), 0);
            ok = true;
            break;
        }
        case X_COPYSTR:
            ok = lower_copystr(f, n);
            break;
        case X_SLOT:
            ok = lower_slot_value(f, n);
            break;
        default:
            ok = gap_node(f, "unsupported expression", n);
            break;
        }
        f.depth--;
        return ok;
    }

    bool lower_cast(FnCtx& f, u32 n) {
        const Node x = nd(n);
        if (!x.t) return lower_value(f, x.a);
        if (!x.a) return gap(f, "X_CAST", "cast without operand");
        u32 st = nd(x.a).t;
        if (nocv(x.t) == K_VOID) return lower_value(f, x.a);
        if (!lower_value(f, x.a)) return false;
        return convert_value(f, st, x.t);
    }

    bool lower_unary(FnCtx& f, u32 n) {
        const Node x = nd(n);
        if (!x.a) return gap_node(f, "unary operator without operand", n);
        u64 op = x.c & 0xFFFF;
        u32 ct = x.t ? x.t : nd(x.a).t;
        if (op == '+') {
            if (!lower_value(f, x.a)) return false;
            return convert_value(f, nd(x.a).t, ct);
        }
        if (op == '!') {
            if (!lower_value(f, x.a)) return false;
            u32 st = nd(x.a).t;
            if (is_float(st)) {
                emit(f, IR_PXOR_XX, XMM1, XMM1);
                emit(f, base_kind(st) == K_FLOAT ? IR_UCOMISS : IR_UCOMISD, XMM0, XMM1);
                emit_setcc(f, CC_E);
            } else {
                emit_test_rr64(f, RAX, RAX);
                emit_setcc(f, CC_E);
            }
            return true;
        }
        if (op == '-' || op == '~') {
            if (!lower_value(f, x.a)) return false;
            if (!convert_value(f, nd(x.a).t, ct)) return false;
            if (is_float(ct)) {
                if (op != '-') return gap_node(f, "bitwise not on float", n);
                uint64_t mask = base_kind(ct) == K_FLOAT ? 0x80000000ull : 0x8000000000000000ull;
                emit_mov_ri64(f, RCX, mask);
                if (base_kind(ct) == K_FLOAT) emit(f, IR_MOVD_XR, XMM1, RCX);
                else emit(f, IR_MOVQ_XR, XMM1, RCX);
                emit(f, IR_PXOR_XX, XMM0, XMM1);
                return true;
            }
            emit(f, op == '-' ? IR_NEG64 : IR_NOT64, RAX, 0);
            return normalize(f, ct);
        }
        if (op == P2('+', '+') || op == P2('-', '-')) return lower_incdec(f, n, true);
        return gap_node(f, "unsupported unary operator", n);
    }

    bool lower_incdec(FnCtx& f, u32 n, bool prefix) {
        const Node x = nd(n);
        bool inc = (x.c == P2('+', '+'));
        u32 t = x.t ? x.t : nd(x.a).t;
        if (is_float(t)) return gap(f, "float-incdec", "floating increment/decrement is not supported");
        int64_t delta = 1;
        if (is_ptr(t)) {
            u32 d = decay(t);
            if (ty(d).k != K_PTR) return gap(f, "incdec", "increment of non-pointer");
            int64_t esz = 0;
            if (!size_of(f, ty(d).a, esz)) return false;
            delta = esz ? esz : 1;
        }
        if (!lower_addr(f, x.a)) return false;
        uint32_t addr_slot = 0, old_slot = 0;
        if (!alloc_scratch(f, addr_slot)) return false;
        save_rax(f, addr_slot);
        emit_mov_rr64(f, RCX, RAX); // RCX = address
        if (!load_scalar_from(f, t, RCX, 0)) { free_scratch(f); return false; }
        if (!prefix) {
            if (!alloc_scratch(f, old_slot)) { free_scratch(f); return false; }
            save_rax(f, old_slot);
        }
        if (delta) emit(f, inc ? IR_ADD_RI64 : IR_SUB_RI64, RAX, 0, (uint64_t)delta);
        normalize(f, t);
        emit_mov_rr64(f, RDX, RAX); // RDX = new value
        load_rax(f, addr_slot); // RAX = address
        emit_mov_rr64(f, RCX, RAX);
        emit_mov_rr64(f, RAX, RDX);
        if (!store_scalar_to(f, t, RCX, 0)) { if (!prefix) free_scratch(f); free_scratch(f); return false; }
        if (!prefix) {
            load_rax(f, old_slot);
            free_scratch(f);
        }
        free_scratch(f);
        return normalize(f, t);
    }

    bool lower_binary(FnCtx& f, u32 n) {
        const Node x = nd(n);
        u32 an = x.a, bn = x.b;
        u64 op = x.c;
        if (!an || !bn) return gap(f, "X_BIN", "binary operator without both operands");
        if (op == P2('&', '&') || op == P2('|', '|')) {
            bool is_and = op == P2('&', '&');
            uint32_t short_lab = new_label(f), end_lab = new_label(f);
            if (!lower_value(f, an)) return false;
            emit_test_rr64(f, RAX, RAX);
            emit_jcc(f, is_and ? CC_E : CC_NE, short_lab);
            if (!lower_value(f, bn)) return false;
            emit_test_rr64(f, RAX, RAX);
            emit_setcc(f, CC_NE);
            emit_jmp(f, end_lab);
            bind_label(f, short_lab);
            emit_mov_ri64(f, RAX, is_and ? 0 : 1);
            bind_label(f, end_lab);
            return true;
        }
        u32 ta = nd(an).t, tb = nd(bn).t;
        if (is_class(ta) || is_class(tb))
            return gap(f, "class-binary", "binary operator on class value (expected lowered calls)");
        bool pa = is_ptr(ta), pb = is_ptr(tb);
        bool ma = (ty(nocv(ta)).k == K_MEMPTR), mb = (ty(nocv(tb)).k == K_MEMPTR);
        bool cmp = (op == P2('=', '=') || op == P2('!', '=') || op == '<' || op == '>' ||
                    op == P2('<', '=') || op == P2('>', '='));
        if ((ma || mb) && (op == P2('=', '=') || op == P2('!', '='))) {
            if (!lower_value(f, an)) return false;
            uint32_t s = 0;
            if (!alloc_scratch(f, s)) return false;
            save_rax(f, s);
            if (!lower_value(f, bn)) { free_scratch(f); return false; }
            emit_mov_rr64(f, RCX, RAX);
            load_rax(f, s); free_scratch(f);
            emit_cmp_rr64(f, RAX, RCX);
            emit_setcc(f, cc_for_cmp(op, true));
            return true;
        }
        if (pa || pb) return lower_pointer_binary(f, x, ta, tb, op, pa, pb, cmp);
        u32 ct = cmp ? common_safe(ta, tb) : x.t;
        if (!ct) ct = ta;
        if (is_float(ct) || is_float(ta) || is_float(tb)) return lower_float_binary(f, x, ta, tb, op, ct, cmp);
        bool shift = (op == P2('<', '<') || op == P2('>', '>'));
        if (!lower_value(f, an)) return false;
        if (!convert_value(f, ta, ct)) return false;
        uint32_t s = 0;
        if (!alloc_scratch(f, s)) return false;
        save_rax(f, s);
        if (!lower_value(f, bn)) { free_scratch(f); return false; }
        if (shift) {
            emit_mov_rr64(f, RCX, RAX);
            load_rax(f, s);
            free_scratch(f);
            if (!emit_int_binop(f, op, ct, true)) return false;
            return true;
        }
        if (!convert_value(f, tb, ct)) { free_scratch(f); return false; }
        emit_mov_rr64(f, RCX, RAX);
        load_rax(f, s);
        free_scratch(f);
        if (cmp) {
            emit_cmp_rr64(f, RAX, RCX);
            emit_setcc(f, cc_for_cmp(op, type_unsigned(ct)));
            return true;
        }
        return emit_int_binop(f, op, ct, false);
    }

    uint8_t cc_for_cmp(u64 op, bool uns) {
        if (op == P2('=', '=')) return CC_E;
        if (op == P2('!', '=')) return CC_NE;
        if (op == '<') return uns ? CC_B : CC_L;
        if (op == '>') return uns ? CC_A : CC_G;
        if (op == P2('<', '=')) return uns ? CC_BE : CC_LE;
        if (op == P2('>', '=')) return uns ? CC_AE : CC_GE;
        return CC_E;
    }

    bool emit_int_binop(FnCtx& f, u64 op, u32 ct, bool shift) {
        if (shift) {
            bool wide = scalar_bytes(ct) == 8;
            if (op == P2('<', '<')) emit(f, wide ? IR_SHL_CL64 : IR_SHL_CL32, RAX, 0);
            else if (type_unsigned(ct)) emit(f, wide ? IR_SHR_CL64 : IR_SHR_CL32, RAX, 0);
            else emit(f, wide ? IR_SAR_CL64 : IR_SAR_CL32, RAX, 0);
            return normalize(f, ct);
        }
        switch (op) {
        case '+': emit(f, IR_ADD_RR64, RAX, RCX); break;
        case '-': emit(f, IR_SUB_RR64, RAX, RCX); break;
        case '*': emit(f, IR_IMUL_RR64, RAX, RCX); break;
        case '&': emit(f, IR_AND_RR64, RAX, RCX); break;
        case '|': emit(f, IR_OR_RR64, RAX, RCX); break;
        case '^': emit(f, IR_XOR_RR64, RAX, RCX); break;
        case '/': case '%':
            if (type_unsigned(ct)) {
                emit(f, IR_XOR_RR32, RDX, RDX);
                emit(f, IR_DIV64, RCX);
            } else {
                emit(f, IR_CQO);
                emit(f, IR_IDIV64, RCX);
            }
            if (op == '%') emit_mov_rr64(f, RAX, RDX);
            break;
        default:
            return gap(f, "X_BIN", "unsupported binary operator");
        }
        return normalize(f, ct);
    }

    bool lower_pointer_binary(FnCtx& f, const Node& x, u32 ta, u32 tb, u64 op, bool pa, bool pb, bool cmp) {
        auto elem_size = [&](u32 pt, int64_t& esz) -> bool {
            u32 d = decay(pt);
            if (ty(d).k != K_PTR) return gap(f, "pointer", "pointer arithmetic on non-pointer");
            return size_of(f, ty(d).a, esz);
        };
        if (pa && pb) {
            if (cmp) {
                if (!lower_value(f, x.a)) return false;
                uint32_t s = 0;
                if (!alloc_scratch(f, s)) return false;
                save_rax(f, s);
                if (!lower_value(f, x.b)) { free_scratch(f); return false; }
                emit_mov_rr64(f, RCX, RAX);
                load_rax(f, s); free_scratch(f);
                emit_cmp_rr64(f, RAX, RCX);
                emit_setcc(f, cc_for_cmp(op, true));
                return true;
            }
            if (op == '-') {
                int64_t esz = 1;
                if (!elem_size(ta, esz)) return false;
                if (!lower_value(f, x.a)) return false;
                uint32_t s = 0;
                if (!alloc_scratch(f, s)) return false;
                save_rax(f, s);
                if (!lower_value(f, x.b)) { free_scratch(f); return false; }
                emit_mov_rr64(f, RCX, RAX);
                load_rax(f, s); free_scratch(f);
                emit(f, IR_SUB_RR64, RAX, RCX);
                if (esz != 1) {
                    if (esz <= 0 || esz > 0x7fffffffLL) return gap(f, "pointer", "element size out of range");
                    emit(f, IR_CQO);
                    emit_mov_ri64(f, RCX, (uint64_t)esz);
                    emit(f, IR_IDIV64, RCX);
                }
                return true;
            }
            return gap(f, "pointer", "unsupported pointer-pointer binary operator");
        }
        if (pa && !pb) {
            int64_t esz = 1;
            if (cmp) {
                if (!lower_value(f, x.a)) return false;
                uint32_t s = 0;
                if (!alloc_scratch(f, s)) return false;
                save_rax(f, s);
                if (!lower_value(f, x.b)) { free_scratch(f); return false; }
                emit_mov_rr64(f, RCX, RAX);
                load_rax(f, s); free_scratch(f);
                emit_cmp_rr64(f, RAX, RCX);
                emit_setcc(f, cc_for_cmp(op, true));
                return true;
            }
            if (op == '+' || op == '-') {
                if (!elem_size(ta, esz)) return false;
                if (!lower_value(f, x.a)) return false;
                uint32_t s = 0;
                if (!alloc_scratch(f, s)) return false;
                save_rax(f, s);
                if (!lower_value(f, x.b)) { free_scratch(f); return false; }
                if (esz != 1) {
                    if (esz <= 0 || esz > 0x7fffffffLL) { free_scratch(f); return gap(f, "pointer", "element size out of range"); }
                    emit(f, IR_IMUL_RRI64, RAX, RAX, (uint64_t)esz);
                }
                emit_mov_rr64(f, RCX, RAX);
                load_rax(f, s); free_scratch(f);
                emit(f, op == '+' ? IR_ADD_RR64 : IR_SUB_RR64, RAX, RCX);
                return true;
            }
            return gap(f, "pointer", "unsupported pointer-int operator");
        }
        // !pa && pb
        if (cmp) {
            if (!lower_value(f, x.a)) return false;
            uint32_t s = 0;
            if (!alloc_scratch(f, s)) return false;
            save_rax(f, s);
            if (!lower_value(f, x.b)) { free_scratch(f); return false; }
            emit_mov_rr64(f, RCX, RAX);
            load_rax(f, s); free_scratch(f);
            emit_cmp_rr64(f, RAX, RCX);
            emit_setcc(f, cc_for_cmp(op, true));
            return true;
        }
        if (op == '+') {
            int64_t esz = 1;
            if (!elem_size(tb, esz)) return false;
            if (!lower_value(f, x.a)) return false;
            if (esz != 1) {
                if (esz <= 0 || esz > 0x7fffffffLL) return gap(f, "pointer", "element size out of range");
                emit(f, IR_IMUL_RRI64, RAX, RAX, (uint64_t)esz);
            }
            uint32_t s = 0;
            if (!alloc_scratch(f, s)) return false;
            save_rax(f, s);
            if (!lower_value(f, x.b)) { free_scratch(f); return false; }
            emit_mov_rr64(f, RCX, RAX);
            load_rax(f, s); free_scratch(f);
            emit(f, IR_ADD_RR64, RAX, RCX);
            return true;
        }
        return gap(f, "pointer", "unsupported int-pointer operator");
    }

    bool lower_float_binary(FnCtx& f, const Node& x, u32 ta, u32 tb, u64 op, u32 ct, bool cmp) {
        if (base_kind(ct) == K_LDOUBLE) return gap(f, "long-double", "long double expression is not supported");
        bool is32 = base_kind(ct) == K_FLOAT;
        if (!lower_value(f, x.a)) return false;
        if (!convert_value(f, ta, ct)) return false;
        uint32_t s = 0;
        if (!alloc_scratch(f, s)) return false;
        save_value_slot(f, s, ct);
        if (!lower_value(f, x.b)) { free_scratch(f); return false; }
        if (!convert_value(f, tb, ct)) { free_scratch(f); return false; }
        emit(f, is32 ? IR_MOVSS_RR : IR_MOVSD_RR, XMM1, XMM0);
        load_value_slot(f, s, ct);
        free_scratch(f);
        if (cmp) {
            emit(f, is32 ? IR_UCOMISS : IR_UCOMISD, XMM0, XMM1);
            emit_setcc(f, cc_for_cmp(op, true));
            return true;
        }
        switch (op) {
        case '+': emit(f, is32 ? IR_ADDSS : IR_ADDSD, XMM0, XMM1); return true;
        case '-': emit(f, is32 ? IR_SUBSS : IR_SUBSD, XMM0, XMM1); return true;
        case '*': emit(f, is32 ? IR_MULSS : IR_MULSD, XMM0, XMM1); return true;
        case '/': emit(f, is32 ? IR_DIVSS : IR_DIVSD, XMM0, XMM1); return true;
        default: return gap(f, "float-binop", "unsupported floating point operator");
        }
    }

    bool lower_cond(FnCtx& f, u32 n) {
        const Node x = nd(n);
        if (!lower_value(f, x.a)) return false;
        uint32_t els = new_label(f), end = new_label(f);
        emit_test_rr64(f, RAX, RAX);
        emit_jcc(f, CC_E, els);
        if (!lower_value(f, x.b)) return false;
        emit_jmp(f, end);
        bind_label(f, els);
        if (!lower_value(f, x.c)) return false;
        bind_label(f, end);
        return true;
    }

    bool emit_memcpy_const(FnCtx& f, uint8_t dst, uint8_t src, int64_t bytes) {
        if (bytes < 0 || bytes > 4096) return gap(f, "memcpy", "static copy larger than prototype limit");
        uint8_t chunk = dst; (void)chunk;
        int64_t off = 0;
        while (bytes - off >= 8) {
            emit(f, IR_MOV_RM64, RAX, src, (uint64_t)off, 0);
            emit(f, IR_MOV_MR64, dst, RAX, (uint64_t)off, 0);
            off += 8;
        }
        while (bytes - off >= 4) {
            emit(f, IR_MOV_RM32, RAX, src, (uint64_t)off, 0);
            emit(f, IR_MOV_MR32, dst, RAX, (uint64_t)off, 0);
            off += 4;
        }
        while (bytes - off >= 2) {
            emit(f, IR_MOVZX_RM16, RAX, src, (uint64_t)off, 0);
            emit(f, IR_MOV_MR16, dst, RAX, (uint64_t)off, 0);
            off += 2;
        }
        while (bytes - off >= 1) {
            emit(f, IR_MOVZX_RM8, RAX, src, (uint64_t)off, 0);
            emit(f, IR_MOV_MR8, dst, RAX, (uint64_t)off, 0);
            off += 1;
        }
        return true;
    }

    bool emit_memset_zero(FnCtx& f, uint8_t base, int64_t bytes) {
        if (bytes < 0 || bytes > 4096) return gap(f, "memset", "static zeroing larger than prototype limit");
        emit_mov_ri64(f, RAX, 0);
        int64_t off = 0;
        while (bytes - off >= 8) { emit(f, IR_MOV_MR64, base, RAX, (uint64_t)off, 0); off += 8; }
        while (bytes - off >= 4) { emit(f, IR_MOV_MR32, base, RAX, (uint64_t)off, 0); off += 4; }
        while (bytes - off >= 2) { emit(f, IR_MOV_MR16, base, RAX, (uint64_t)off, 0); off += 2; }
        while (bytes - off >= 1) { emit(f, IR_MOV_MR8, base, RAX, (uint64_t)off, 0); off += 1; }
        return true;
    }

    bool lower_zero(FnCtx& f, u32 n) {
        const Node x = nd(n);
        if (!x.a) return gap(f, "X_ZERO", "zeroing without target");
        int64_t sz = 0;
        if (!size_of(f, x.t, sz)) return false;
        if (!lower_addr(f, x.a)) return false;
        emit_mov_rr64(f, RCX, RAX);
        if (!emit_memset_zero(f, RCX, sz)) return false;
        emit_mov_rr64(f, RAX, RCX);
        return true;
    }

    bool lower_copystr(FnCtx& f, u32 n) {
        const Node x = nd(n);
        if (!x.a || !x.b) return gap(f, "X_COPYSTR", "string copy without operands");
        int64_t dstsz = 0;
        if (!size_of(f, x.t, dstsz)) return false;
        u32 st = nd(x.b).t;
        if (!st || !is_arr(st)) return gap(f, "X_COPYSTR", "source is not a string array");
        u32 have = ty(nocv(st)).n;
        uint32_t el = ty(nocv(x.t)).a;
        int64_t esz = 0;
        if (!size_of(f, el, esz)) return false;
        int64_t ncopy = (int64_t)have * esz;
        if (ncopy > dstsz) ncopy = dstsz;
        if (!lower_addr(f, x.a)) return false;
        emit_mov_rr64(f, RCX, RAX);
        if (!lower_value(f, x.b)) return false;
        emit_mov_rr64(f, RDX, RAX);
        if (!emit_memset_zero(f, RCX, dstsz)) return false;
        if (!emit_memcpy_const(f, RCX, RDX, ncopy)) return false;
        emit_mov_rr64(f, RAX, RCX);
        return true;
    }

    bool lower_slot_value(FnCtx& f, u32 n) {
        const Node x = nd(n);
        if (!lower_addr(f, x.a)) return false;
        emit_mov_rr64(f, RCX, RAX); // object address
        emit(f, IR_MOV_RM64, RAX, RCX, 0, 0); // vptr
        int64_t off = (int64_t)x.b * 8;
        emit(f, IR_MOV_RM64, RAX, RAX, (uint64_t)off, 0); // slot function pointer
        return true;
    }

    bool lower_assign(FnCtx& f, u32 n) {
        const Node x = nd(n);
        if (!x.a || !x.b) return gap(f, "X_ASSIGN", "assignment without operands");
        u32 t = x.t;
        u64 op = x.c;
        if (isref(t)) {
            // Binding a reference local/parameter: the slot stores the referent address.
            if (!lower_addr(f, x.a)) return false;
            uint32_t s = 0;
            if (!alloc_scratch(f, s)) return false;
            save_rax(f, s);
            if (!lower_value(f, x.b)) { free_scratch(f); return false; }
            emit_mov_rr64(f, RDX, RAX);
            load_rax(f, s); free_scratch(f);
            emit_mov_rr64(f, RCX, RAX);
            emit(f, IR_MOV_MR64, RCX, RDX, 0, 0);
            emit_mov_rr64(f, RAX, RDX);
            return true;
        }
        if (nd(x.a).op == X_FIELD && en((i32)nd(x.a).b).bits)
            return lower_bitfield_assign(f, x, op);
        if (!t) {
            // vptr assignment: 8-byte pointer store
            if (!lower_addr(f, x.a)) return false;
            uint32_t s = 0;
            if (!alloc_scratch(f, s)) return false;
            save_rax(f, s);
            if (!lower_value(f, x.b)) { free_scratch(f); return false; }
            emit_mov_rr64(f, RDX, RAX);
            load_rax(f, s); free_scratch(f);
            emit_mov_rr64(f, RCX, RAX);
            emit(f, IR_MOV_MR64, RCX, RDX, 0, 0);
            emit_mov_rr64(f, RAX, RDX);
            return true;
        }
        t = noref(t);
        if (is_class(t)) {
            if (op != '=') return gap(f, "X_ASSIGN", "class compound assignment was not lowered to a call");
            if (!is_class(t) || is_arr(t)) return gap(f, "X_ASSIGN", "unsupported aggregate assignment");
            int64_t sz = 0;
            if (!size_of(f, t, sz)) return false;
            if (is_empty(t) || sz == 0) {
                // Still evaluate the RHS for side effects, then yield the destination address.
                if (!lower_addr(f, x.a)) return false;
                uint32_t s = 0;
                if (!alloc_scratch(f, s)) return false;
                save_rax(f, s);
                if (!lower_value(f, x.b)) { free_scratch(f); return false; }
                load_rax(f, s); free_scratch(f);
                return true;
            }
            if (!lower_addr(f, x.a)) return false;
            uint32_t s = 0;
            if (!alloc_scratch(f, s)) return false;
            save_rax(f, s);
            if (!lower_value(f, x.b)) { free_scratch(f); return false; }
            emit_mov_rr64(f, RDX, RAX); // source address
            load_rax(f, s); free_scratch(f);
            emit_mov_rr64(f, RCX, RAX); // destination address
            if (!emit_memcpy_const(f, RCX, RDX, sz)) return false;
            emit_mov_rr64(f, RAX, RCX);
            return true;
        }
        if (is_arr(t) || (!is_float(t) && !is_scalar(t))) {
            std::string ln;
            if (nd(x.a).op == X_LOCAL) {
                const Node& lv = nd(nd(x.a).a);
                ln = " local " + (lv.a && lv.a < D->ntok ? ntext(lv.a) : ("#" + std::to_string(lv.d)));
            }
            return gap(f, "X_ASSIGN", "assignment target is not scalar (kind " +
                std::to_string((int)ty(nocv(t)).k) + ", node " + op_name(nd(x.a).op) + ln +
                ", rhs " + op_name(nd(x.b).op) + ", node " + std::to_string(n) + ")");
        }

        if (op == '=') {
            if (!lower_addr(f, x.a)) return false;
            uint32_t s = 0;
            if (!alloc_scratch(f, s)) return false;
            save_rax(f, s);
            if (!lower_value(f, x.b)) { free_scratch(f); return false; }
            if (!convert_value(f, nd(x.b).t, t)) { free_scratch(f); return false; }
            // keep assigned value while loading the destination address
            if (is_float(t)) {
                load_rax(f, s); free_scratch(f);
                emit_mov_rr64(f, RCX, RAX);
                if (base_kind(t) == K_FLOAT) emit(f, IR_MOVSS_MX, RCX, XMM0, 0, 0);
                else emit(f, IR_MOVSD_MX, RCX, XMM0, 0, 0);
                return true;
            }
            emit_mov_rr64(f, RDX, RAX); // value
            load_rax(f, s); free_scratch(f);
            emit_mov_rr64(f, RCX, RAX); // address
            if (scalar_bytes(t) == 8) { emit(f, IR_MOV_MR64, RCX, RDX, 0, 0); emit_mov_rr64(f, RAX, RDX); }
            else if (scalar_bytes(t) == 4) { emit(f, IR_MOV_MR32, RCX, RDX, 0, 0); emit_mov_rr64(f, RAX, RDX); }
            else if (scalar_bytes(t) == 2) { emit(f, IR_MOV_MR16, RCX, RDX, 0, 0); emit_mov_rr64(f, RAX, RDX); }
            else { emit(f, IR_MOV_MR8, RCX, RDX, 0, 0); emit_mov_rr64(f, RAX, RDX); }
            return true;
        }

        // compound assignment
        u64 bop = op;
        if ((op >> 16) != 0) bop = op & 0xFFFF;
        else if ((op >> 8) == '=') bop = op & 0xFF;
        else return gap(f, "X_ASSIGN", "unsupported compound assignment operator");
        if (is_float(t)) {
            if (!lower_addr(f, x.a)) return false;
            uint32_t as = 0, vs = 0;
            if (!alloc_scratch(f, as)) return false;
            save_rax(f, as);
            load_rax(f, as);
            if (!load_scalar_from(f, t, RAX, 0)) { free_scratch(f); return false; }
            if (!alloc_scratch(f, vs)) { free_scratch(f); return false; }
            save_value_slot(f, vs, t);
            if (!lower_value(f, x.b)) { free_scratch(f); free_scratch(f); return false; }
            if (!convert_value(f, nd(x.b).t, t)) { free_scratch(f); free_scratch(f); return false; }
            emit(f, base_kind(t) == K_FLOAT ? IR_MOVSS_RR : IR_MOVSD_RR, XMM1, XMM0);
            load_value_slot(f, vs, t);
            free_scratch(f); // vs
            bool is32 = base_kind(t) == K_FLOAT;
            switch (bop) {
            case '+': emit(f, is32 ? IR_ADDSS : IR_ADDSD, XMM0, XMM1); break;
            case '-': emit(f, is32 ? IR_SUBSS : IR_SUBSD, XMM0, XMM1); break;
            case '*': emit(f, is32 ? IR_MULSS : IR_MULSD, XMM0, XMM1); break;
            case '/': emit(f, is32 ? IR_DIVSS : IR_DIVSD, XMM0, XMM1); break;
            default: free_scratch(f); return gap(f, "X_ASSIGN", "unsupported float compound operator");
            }
            load_rax(f, as); free_scratch(f); // as
            emit_mov_rr64(f, RCX, RAX);
            if (is32) emit(f, IR_MOVSS_MX, RCX, XMM0, 0, 0);
            else emit(f, IR_MOVSD_MX, RCX, XMM0, 0, 0);
            return true;
        }
        if (is_ptr(t)) {
            if (bop != '+' && bop != '-') return gap(f, "X_ASSIGN", "unsupported pointer compound assignment");
            u32 d = decay(t);
            if (ty(d).k != K_PTR) return gap(f, "X_ASSIGN", "compound assignment on non-pointer");
            int64_t esz = 0;
            if (!size_of(f, ty(d).a, esz)) return false;
            if (!lower_addr(f, x.a)) return false;
            uint32_t as = 0;
            if (!alloc_scratch(f, as)) return false;
            save_rax(f, as);
            // evaluate rhs first (into RAX), scale
            if (!lower_value(f, x.b)) { free_scratch(f); return false; }
            if (esz != 1) {
                if (esz <= 0 || esz > 0x7fffffffLL) { free_scratch(f); return gap(f, "X_ASSIGN", "pointer step out of range"); }
                emit(f, IR_IMUL_RRI64, RAX, RAX, (uint64_t)esz);
            }
            emit_mov_rr64(f, RCX, RAX); // delta
            load_rax(f, as); // address (as still live)
            emit_mov_rr64(f, RDX, RAX);
            emit(f, IR_MOV_RM64, RAX, RDX, 0, 0); // current pointer
            emit(f, bop == '+' ? IR_ADD_RR64 : IR_SUB_RR64, RAX, RCX);
            emit(f, IR_MOV_MR64, RDX, RAX, 0, 0);
            free_scratch(f);
            return true;
        }
        // integer compound
        if (is_float(nd(x.b).t)) return gap(f, "X_ASSIGN", "compound assignment mixing float rhs into integer lhs");
        if (!lower_addr(f, x.a)) return false;
        uint32_t as = 0;
        if (!alloc_scratch(f, as)) return false;
        save_rax(f, as);
        emit_mov_rr64(f, RDX, RAX);
        if (!load_scalar_from(f, t, RDX, 0)) { free_scratch(f); return false; }
        uint32_t vs = 0;
        if (!alloc_scratch(f, vs)) { free_scratch(f); return false; }
        save_rax(f, vs);
        if (!lower_value(f, x.b)) { free_scratch(f); free_scratch(f); return false; }
        if (!convert_value(f, nd(x.b).t, t)) { free_scratch(f); free_scratch(f); return false; }
        emit_mov_rr64(f, RCX, RAX);
        load_rax(f, vs); free_scratch(f); // vs
        bool shift = (bop == P2('<', '<') || bop == P2('>', '>'));
        if (!emit_int_binop(f, bop, t, shift)) { free_scratch(f); return false; }
        emit_mov_rr64(f, RDX, RAX); // result
        load_rax(f, as); free_scratch(f); // as -> address
        emit_mov_rr64(f, RCX, RAX);
        if (scalar_bytes(t) == 8) emit(f, IR_MOV_MR64, RCX, RDX, 0, 0);
        else if (scalar_bytes(t) == 4) emit(f, IR_MOV_MR32, RCX, RDX, 0, 0);
        else if (scalar_bytes(t) == 2) emit(f, IR_MOV_MR16, RCX, RDX, 0, 0);
        else emit(f, IR_MOV_MR8, RCX, RDX, 0, 0);
        emit_mov_rr64(f, RAX, RDX);
        return true;
    }

    // ------------------------------------------------------------ calls
    bool lower_call(FnCtx& f, u32 n) {
        const Node x = nd(n);
        bool direct = false;
        uint32_t call_sym = UINT32_MAX;
        bool indirect = false;
        uint32_t target_slot = 0;
        bool use_slot = false;
        if (!x.a) {
            uint32_t rt = x.c ? x.c - 1 : 0;
            uint32_t s = sym_library(rt);
            if (s == UINT32_MAX) return gap(f, "X_CALL", "unknown library call index");
            call_sym = s; direct = true;
        } else if (nd(x.a).op == X_FN) {
            const uint32_t callee = nd(x.a).a;
            call_sym = sym_func(callee);
            const Inst& CI = D->inst[callee];
            uint32_t ce = (uint32_t)CI.ent & ~(uint32_t)(EMIT | RESULT | PICK);
            const bool imported = !CI.root && ce < D->cnt[C_ENT] &&
                (D->ent[ce].dll & 2) && !(D->ent[ce].flags & F_CTOR);
            if (imported) {
                // dllimport call target is a pointer slot (__imp_...): load it, then call indirectly.
                emit(f, IR_LEA_RIP_RELOC, RAX, REL_SYM, call_sym, 0);
                emit(f, IR_MOV_RM64, RAX, RAX, 0, 0);
                if (!alloc_scratch(f, target_slot)) return false;
                save_rax(f, target_slot); use_slot = true;
            } else direct = true;
        } else if (nd(x.a).op == X_SLOT) {
            if (!lower_value(f, x.a)) return false;
            if (!alloc_scratch(f, target_slot)) return false;
            save_rax(f, target_slot); use_slot = true;
        } else {
            if (!lower_value(f, x.a)) return false;
            if (!alloc_scratch(f, target_slot)) return false;
            save_rax(f, target_slot); use_slot = true;
        }
        indirect = !direct;

        u32 rt = x.t;
        bool ret_hidden = false;
        int64_t ret_sz = 0;
        if (rt && (is_class(rt) || is_arr(rt))) {
            if (is_class(rt) && sret_type(rt))
                return gap(f, "class-return", "unexpected sret class call result in value context");
            if (!size_of(f, rt, ret_sz)) return false;
            if (ret_sz > 8) ret_hidden = true;
            else if (ret_sz == 0 || (ret_sz != 1 && ret_sz != 2 && ret_sz != 4 && ret_sz != 8))
                return gap(f, "class-return", "trivial class return size " + std::to_string(ret_sz) + " is not supported");
        }
        int shift = ret_hidden ? 1 : 0;

        std::vector<u32> arg_types;
        std::vector<u32> arg_nodes;
        for (u32 q = x.b; q; q = nd(q).next) {
            if (arg_nodes.size() + 1 + (size_t)shift > ARGSTAGE_SLOTS)
                return gap(f, "X_CALL", "call has too many arguments for prototype staging");
            arg_nodes.push_back(q);
            u32 at = nd(q).t;
            if (nd(q).op == X_CAST && at == 0 && nd(q).a) {
                at = nd(nd(q).a).t;
                if (!at && nd(nd(q).a).op == X_FN) at = K_ULLONG; // pointer-sized value; K_PTR is a kind, not a type id
            }
            if (!at && nd(q).op == X_FN) at = K_ULLONG;
            if (!at) return gap(f, "X_CALL", "call argument has no type (node " + op_name(nd(q).op) +
                (nd(q).a ? ", inner " + op_name(nd(nd(q).a).op) : std::string()) + ")");
            if (is_float(at) && base_kind(at) == K_LDOUBLE) return gap(f, "long-double", "long double argument is not supported");
            if (is_class(at) || is_arr(at)) {
                int64_t sz = 0;
                if (!size_of(f, at, sz)) return false;
                if (sz == 0) return gap(f, "class-arg", "class/array passed by value has zero size");
                if (sz <= 8 && sz != 1 && sz != 2 && sz != 4 && sz != 8)
                    return gap(f, "class-arg", "class/array by value size must be 1, 2, 4 or 8");
            }
            arg_types.push_back(at);
        }
        std::vector<int64_t> arg_sizes(arg_nodes.size(), 0);
        std::vector<bool> arg_large(arg_nodes.size(), false);
        for (size_t i = 0; i < arg_nodes.size(); i++) {
            u32 at = arg_types[i];
            if (is_class(at) || is_arr(at)) {
                if (!size_of(f, at, arg_sizes[i])) return false;
                arg_large[i] = arg_sizes[i] > 8;
            }
        }
        int64_t ret_temp_off = 0;
        if (ret_hidden) ret_temp_off = alloc_calltemp(f, ret_sz, 16);
        std::vector<int64_t> arg_offs(arg_nodes.size(), 0);
        for (size_t i = 0; i < arg_nodes.size(); i++) {
            int64_t asz = (is_class(arg_types[i]) || is_arr(arg_types[i])) ? (arg_sizes[i] > 8 ? arg_sizes[i] : 8) : 8;
            arg_offs[i] = alloc_calltemp(f, asz, 8);
        }
        for (size_t i = 0; i < arg_nodes.size(); i++) {
            u32 q = arg_nodes[i];
            u32 at = arg_types[i];
            if (!lower_value(f, q)) return false;
            int64_t off = arg_offs[i];
            if (is_float(at)) {
                if (base_kind(at) == K_FLOAT) emit(f, IR_MOVSS_MX, RBP, XMM0, (uint64_t)off, 0);
                else emit(f, IR_MOVSD_MX, RBP, XMM0, (uint64_t)off, 0);
            } else if (is_class(at) || is_arr(at)) {
                if (is_class(at) && by_ptr(at)) {
                    // Non-trivial classes travel by hidden pointer to the object built by the caller.
                    emit(f, IR_MOV_MR64, RBP, RAX, (uint64_t)off, 0);
                } else if (arg_large[i]) {
                    int64_t toff = alloc_calltemp(f, arg_sizes[i], 16);
                    emit_mov_rr64(f, RDX, RAX); // source object address
                    emit_lea(f, RCX, RBP, toff);
                    if (!emit_memcpy_const(f, RCX, RDX, arg_sizes[i])) return false;
                    emit_lea(f, RAX, RBP, toff);
                    emit(f, IR_MOV_MR64, RBP, RAX, (uint64_t)off, 0);
                } else {
                    // value in RAX is the object address; load its bytes into RAX
                    if (!load_class_bits(f, arg_sizes[i])) return false;
                    emit(f, IR_MOV_MR64, RBP, RAX, (uint64_t)off, 0);
                }
            } else {
                emit(f, IR_MOV_MR64, RBP, RAX, (uint64_t)off, 0);
            }
        }
        uint32_t mask = 0;
        // Win64: dynamically reserve 32-byte home space plus any stack arguments below RSP so the
        // optimizer's frame shrink cannot make outgoing calls overlap locals/call temps/callee saves.
        size_t nslots = arg_nodes.size() + (size_t)shift;
        size_t extra_stack = nslots > 4 ? nslots - 4 : 0;
        int64_t stack_bytes = 32 + (int64_t)(((extra_stack * 8 + 15) & ~(size_t)15));
        emit_mov_rr64(f, R11, RSP);
        emit_sub_ri64(f, RSP, 16);
        emit(f, IR_AND_RI64, RSP, 0, (uint64_t)(int64_t)-16);
        emit(f, IR_MOV_MR64, RSP, R11, 0, 0);
        emit_sub_ri64(f, RSP, stack_bytes);
        // stack arguments (positions 4..31)
        for (size_t i = 0; i < arg_nodes.size(); i++) {
            size_t pos = i + (size_t)shift;
            if (pos < 4) continue;
            int64_t off = arg_offs[i];
            int64_t stackdisp = 32 + 8 * (int64_t)(pos - 4);
            emit(f, IR_MOV_RM64, RAX, RBP, (uint64_t)off, 0);
            emit(f, IR_MOV_MR64, RSP, RAX, (uint64_t)stackdisp, 0);
        }
        if (ret_hidden) {
            emit_lea(f, GP_ARG[0], RBP, ret_temp_off);
            mask |= 1u << 0;
        }
        for (size_t i = 0; i < arg_nodes.size(); i++) {
            size_t pos = i + (size_t)shift;
            if (pos >= 4) break;
            int64_t off = arg_offs[i];
            if (is_float(arg_types[i])) {
                if (base_kind(arg_types[i]) == K_FLOAT) {
                    emit(f, IR_MOVSS_XM, (uint8_t)XMM_ARG[pos], RBP, (uint64_t)off, 0);
                    // Windows x64 duplicates floating-point varargs in the integer register slot too.
                    emit(f, IR_MOVD_RX, GP_ARG[pos], (uint8_t)XMM_ARG[pos]);
                } else {
                    emit(f, IR_MOVSD_XM, (uint8_t)XMM_ARG[pos], RBP, (uint64_t)off, 0);
                    emit(f, IR_MOVQ_RX, GP_ARG[pos], (uint8_t)XMM_ARG[pos]);
                }
                mask |= (1u << (4 + pos)) | (1u << pos);
            } else {
                emit(f, IR_MOV_RM64, GP_ARG[pos], RBP, (uint64_t)off, 0);
                mask |= 1u << pos;
            }
        }
        uint32_t aux = CALL_ARGS | mask;
        if (direct) {
            emit(f, IR_CALL_SYM, 0, 0, call_sym, aux);
        } else {
            load_rax(f, target_slot);
            emit(f, IR_CALL_R64, RAX, 0, 0, aux);
            free_scratch(f); // target_slot
        }
        emit_add_ri64(f, RSP, stack_bytes);
        emit(f, IR_MOV_RM64, RSP, RSP, 0, 0);
        if (ret_hidden) {
            emit_lea(f, RAX, RBP, ret_temp_off);
            return true;
        }
        if (!rt || nocv(rt) == K_VOID) return true;
        if (is_class(rt) || is_arr(rt)) {
            if (is_class(rt) && sret_type(rt)) return gap(f, "class-return", "unexpected sret class call result in value context");
            int64_t sz = 0;
            if (!size_of(f, rt, sz)) return false;
            if (sz > 8) return gap(f, "class-return", "trivial class return larger than 8 bytes is not supported");
            // RAX holds struct bits; spill them into a small return buffer and yield its address
            int64_t off = retbuf_off(f);
            emit(f, IR_MOV_MR64, RBP, RAX, (uint64_t)off, 0);
            emit_lea(f, RAX, RBP, off);
            return true;
        }
        if (is_float(rt)) return true; // result already in XMM0
        return normalize(f, rt);
    }

    // ------------------------------------------------------------ statements
    bool lower_stmts(FnCtx& f, u32 n) {
        for (; n; n = nd(n).next) if (!lower_stmt(f, n)) return false;
        return true;
    }

    bool lower_stmt(FnCtx& f, u32 n) {
        if (f.gap_flag) return false;
        if (++f.depth > 512) return gap(f, "depth", "statement lowering recursion too deep");
        const Node x = nd(n);
        bool ok = false;
        switch (x.op) {
        case S_EXPR:
            if (x.a) ok = lower_value(f, x.a);
            else ok = true;
            break;
        case S_BLOCK:
            ok = lower_stmts(f, x.a);
            break;
        case S_IF: {
            if (!lower_value(f, x.a)) { ok = false; break; }
            uint32_t els = new_label(f), end = new_label(f);
            emit_test_rr64(f, RAX, RAX);
            emit_jcc(f, CC_E, els);
            if (!lower_stmts(f, x.b)) { ok = false; break; }
            if (x.c) {
                emit_jmp(f, end);
                bind_label(f, els);
                if (!lower_stmts(f, x.c)) { ok = false; break; }
                bind_label(f, end);
            } else {
                bind_label(f, els);
            }
            ok = true;
            break;
        }
        case S_WHILE: {
            uint32_t cond = new_label(f), end = new_label(f);
            bind_label(f, cond);
            if (!lower_value(f, x.a)) { ok = false; break; }
            emit_test_rr64(f, RAX, RAX);
            emit_jcc(f, CC_E, end);
            f.flow.push_back({ (int)end, (int)cond });
            if (!lower_stmts(f, x.b)) { f.flow.pop_back(); ok = false; break; }
            f.flow.pop_back();
            emit_jmp(f, cond);
            bind_label(f, end);
            ok = true;
            break;
        }
        case S_DO: {
            uint32_t top = new_label(f), cond = new_label(f), end = new_label(f);
            bind_label(f, top);
            f.flow.push_back({ (int)end, (int)cond });
            if (!lower_stmts(f, x.b)) { f.flow.pop_back(); ok = false; break; }
            f.flow.pop_back();
            bind_label(f, cond);
            if (!lower_value(f, x.a)) { ok = false; break; }
            emit_test_rr64(f, RAX, RAX);
            emit_jcc(f, CC_NE, top);
            bind_label(f, end);
            ok = true;
            break;
        }
        case S_FOR: {
            uint32_t cond = new_label(f), inc = new_label(f), end = new_label(f);
            bind_label(f, cond);
            if (x.b) {
                if (!lower_value(f, x.b)) { ok = false; break; }
                emit_test_rr64(f, RAX, RAX);
                emit_jcc(f, CC_E, end);
            }
            f.flow.push_back({ (int)end, (int)inc });
            if (!lower_stmts(f, x.d)) { f.flow.pop_back(); ok = false; break; }
            f.flow.pop_back();
            bind_label(f, inc);
            if (x.c) { if (!lower_value(f, x.c)) { ok = false; break; } }
            emit_jmp(f, cond);
            bind_label(f, end);
            ok = true;
            break;
        }
        case S_RET:
            ok = lower_return(f, x);
            break;
        case S_BREAK: {
            if (f.flow.empty() || f.flow.back().brk < 0) { ok = gap(f, "S_BREAK", "break outside lowered loop/switch"); break; }
            emit_jmp(f, (uint32_t)f.flow.back().brk);
            ok = true;
            break;
        }
        case S_CONT: {
            int target = -1;
            for (size_t i = f.flow.size(); i-- > 0;) if (f.flow[i].cont >= 0) { target = f.flow[i].cont; break; }
            if (target < 0) { ok = gap(f, "S_CONT", "continue outside lowered loop"); break; }
            emit_jmp(f, (uint32_t)target);
            ok = true;
            break;
        }
        case S_SWITCH:
            ok = lower_switch(f, n);
            break;
        case S_CASE:
        case S_DEFAULT: {
            auto it = f.case_label.find(n);
            if (it == f.case_label.end()) { ok = gap_node(f, "case/default outside lowered switch", n); break; }
            bind_label(f, (uint32_t)it->second);
            ok = true;
            break;
        }
        case S_ONCE: {
            const Node y = nd(x.a);
            if (y.op != L_VAR || !(y.c & LF_STATIC)) { ok = gap_node(f, "S_ONCE without static local", n); break; }
            uint32_t gid = sym_static_local(f.inst, x.a, "LG", y.d);
            symbols_[gid].size = 4; symbols_[gid].align = 4; symbols_[gid].flags = 1;
            uint32_t skip = new_label(f);
            emit(f, IR_LEA_RIP_RELOC, RCX, REL_SYM, gid, 0);
            uint32_t init_hdr = sym_library(17);
            emit_sub_ri64(f, RSP, 32);
            emit(f, IR_CALL_SYM, 0, 0, init_hdr, CALL_ARGS | 1u);
            emit_add_ri64(f, RSP, 32);
            // _Init_thread_header returns void: it owns initialization only when it set the
            // guard to -1 (being_initialized); otherwise another thread already finished.
            emit(f, IR_LEA_RIP_RELOC, RAX, REL_SYM, gid, 0);
            emit(f, IR_MOV_RM32, RAX, RAX, 0, 0);
            emit(f, IR_CMP_RI32, RAX, 0, (uint64_t)(uint32_t)(int32_t)-1);
            emit_jcc(f, CC_NE, skip);
            if (x.b && !lower_stmt(f, x.b)) { ok = false; break; }
            if (y.c & LF_DTOR) {
                uint64_t tk = ((uint64_t)f.inst << 32) | (uint64_t)x.a;
                auto ti = thunk_index_.find(tk);
                uint32_t dsym = UINT32_MAX;
                if (ti == thunk_index_.end()) {
                    dsym = sym_static_dtor(f.inst, x.a, y.d);
                    thunk_index_[tk] = dsym;
                    pending_thunks_.push_back({ f.inst, x.a, dsym });
                } else {
                    dsym = ti->second;
                }
                emit(f, IR_LEA_RIP_RELOC, RAX, REL_SYM, dsym, 0);
                uint32_t at_exit = sym_library(16);
                emit_call1(f, at_exit, RCX);
            }
            emit(f, IR_LEA_RIP_RELOC, RCX, REL_SYM, gid, 0);
            uint32_t init_ftr = sym_library(18);
            emit_sub_ri64(f, RSP, 32);
            emit(f, IR_CALL_SYM, 0, 0, init_ftr, CALL_ARGS | 1u);
            emit_add_ri64(f, RSP, 32);
            bind_label(f, skip);
            ok = true;
            break;
        }
        case S_GOTO:
            emit_jmp(f, user_label(f, x.c));
            ok = true;
            break;
        case S_LABEL:
            bind_label(f, user_label(f, x.a));
            ok = true;
            break;
        default:
            ok = gap_node(f, "unsupported statement", n);
            break;
        }
        f.depth--;
        return ok;
    }

    void collect_cases(u32 first, std::vector<u32>& out) {
        for (u32 n = first; n; n = nd(n).next) {
            const Node& y = nd(n);
            if (y.op == S_CASE || y.op == S_DEFAULT) out.push_back(n);
            else if (y.op == S_BLOCK) collect_cases(y.a, out);
            else if (y.op == S_IF) { collect_cases(y.b, out); collect_cases(y.c, out); }
        }
    }

    bool lower_switch(FnCtx& f, u32 n) {
        const Node x = nd(n);
        if (!lower_value(f, x.a)) return false;
        uint32_t sw_slot = 0;
        if (!alloc_scratch(f, sw_slot)) return false;
        emit(f, IR_MOV_MR64, RBP, RAX, (uint64_t)scratch_off(f, sw_slot), 0);
        u32 body_start = x.b;
        if (body_start && nd(body_start).op == S_BLOCK) body_start = nd(body_start).a;
        std::vector<u32> cases;
        collect_cases(body_start, cases);
        int end_lab = (int)new_label(f);
        int default_node = -1;
        auto old_cases = f.case_label;
        for (u32 c : cases) {
            int lab = (int)new_label(f);
            f.case_label[c] = lab;
            if (nd(c).op == S_DEFAULT) default_node = (int)c;
        }
        // dispatch chain
        for (u32 c : cases) {
            if (nd(c).op != S_CASE) continue;
            const Node& ce = nd(c);
            if (!ce.a || nd(ce.a).op != X_INT) {
                f.case_label = old_cases;
                free_scratch(f);
                return gap(f, "S_CASE", "non-integer case value");
            }
            const Node& val = nd(ce.a);
            int64_t v = (int64_t)((uint64_t)val.a | ((uint64_t)val.b << 32));
            emit(f, IR_MOV_RM64, RAX, RBP, (uint64_t)scratch_off(f, sw_slot), 0);
            if (v >= -2147483648LL && v <= 2147483647LL) {
                emit(f, IR_CMP_RI64, RAX, 0, (uint64_t)v);
            } else {
                emit_mov_ri64(f, RCX, (uint64_t)v);
                emit_cmp_rr64(f, RAX, RCX);
            }
            emit_jcc(f, CC_E, (uint32_t)f.case_label[c]);
        }
        if (default_node >= 0) emit_jmp(f, (uint32_t)f.case_label[(u32)default_node]);
        else emit_jmp(f, (uint32_t)end_lab);
        f.flow.push_back({ end_lab, -1 });
        bool ok = lower_stmts(f, body_start);
        f.flow.pop_back();
        bind_label(f, (uint32_t)end_lab);
        f.case_label = old_cases;
        free_scratch(f);
        return ok;
    }

    bool lower_return(FnCtx& f, const Node& x) {
        u32 rt = f.ret_type;
        if (x.a) {
            u32 xt = nd(x.a).t;
            if (f.ret_byptr) {
                if (!lower_value(f, x.a)) return false;
            } else if (f.ret_void) {
                if (!lower_value(f, x.a)) return false;
            } else if (isref(rt)) {
                // Reference returns carry the referent address directly in RAX.
                if (!lower_value(f, x.a)) return false;
            } else if (f.ret_class_small) {
                if (!lower_value(f, x.a)) return false;
                int64_t sz = 0;
                if (!size_of(f, rt, sz)) return false;
                if (!load_class_bits(f, sz)) return false;
            } else if (f.ret_fp) {
                if (!lower_value(f, x.a)) return false;
                if (!convert_value(f, xt, rt)) return false;
            } else {
                if (!lower_value(f, x.a)) return false;
                if (!convert_value(f, xt, rt)) return false;
            }
        } else {
            if (!f.is_ctor && !f.ret_void && !f.ret_byptr && !f.ret_class_small && !f.is_main)
                return gap(f, "S_RET", "non-void return without a value");
            if (f.is_main && !f.ret_byptr) emit_mov_ri64(f, RAX, 0);
        }
        if (f.has_retv) emit_mov_rm(f, RAX, RBP, f.retv_off);
        if (f.is_ctor) emit_mov_rm(f, RAX, RBP, f.self_off);
        emit_leave(f);
        emit_ret(f);
        return true;
    }

    // ------------------------------------------------------------ function lowering
    bool determine_self(FnCtx& f, u32 self_cls) {
        if (!self_cls) return true;
        f.has_self = true;
        f.low += 8;
        f.self_off = -f.low;
        return true;
    }

    bool declare_locals(FnCtx& f, u32 vars) {
        for (u32 l = vars; l; l = nd(l).e) {
            if (nd(l).op != L_VAR) continue;
            const Node& v = nd(l);
            if (v.c & LF_STATIC) {
                uint32_t sid = sym_static_local(f.inst, l, "LS", v.d);
                f.local_static_sym[l] = sid;
                bool sb = bad; bad = false; u32 al = 1; u32 z = sizeof_type(v.t, 1, al); bool failed = bad != 0; bad = sb;
                if (failed) {
                    if (is_class(v.t) && is_empty(v.t)) { z = 1; al = 1; }
                    else { z = 8; al = 8; }
                }
                symbols_[sid].size = z ? z : 1;
                symbols_[sid].align = al ? al : 1;
                symbols_[sid].flags = 1;
                continue;
            }
            bool byptr = (v.c & LF_BYPTR) != 0 || isref(v.t);
            int64_t sz = 8;
            if ((v.c & LF_PARAM) && is_class(v.t) && !byptr) {
                int64_t class_sz = 0;
                if (!size_of(f, v.t, class_sz)) return false;
                if (class_sz > 8) {
                    f.local_indirect[l] = true;
                    sz = 8;
                } else if (class_sz == 1 || class_sz == 2 || class_sz == 4 || class_sz == 8) {
                    sz = (class_sz + 7) & ~(int64_t)7;
                    if (sz < 8) sz = 8;
                } else {
                    return gap(f, "class-arg", "class passed by value size " + std::to_string(class_sz) + " is not supported");
                }
            } else if (!byptr) {
                bool sb = bad; bad = false; u32 al = 1; u32 z = sizeof_type(v.t, 1, al); bool failed = bad != 0; bad = sb;
                if (failed) {
                    if (is_class(v.t) && is_empty(v.t)) { z = 1; failed = false; }
                    else {
                        std::string ln = v.a && v.a < D->ntok ? ntext(v.a) : ("#local" + std::to_string(v.d));
                        u32 k = ty(nocv(v.t)).k;
                        std::string extra;
                        if (k == K_CLASS) {
                            u32 ent = ty(nocv(v.t)).a;
                            if (ent < D->cnt[C_ENT] && en((i32)ent).name && en((i32)ent).name < D->ntok)
                                extra = " class " + ntext(en((i32)ent).name);
                        }
                        return gap(f, "local-type", "could not size local variable type (kind " +
                            std::to_string((int)k) + ", local " + ln + extra + ")");
                    }
                }
                sz = (z + 7) & ~(int64_t)7;
                if (sz < 8) sz = 8;
            }
            f.low += sz;
            f.local_off[l] = -f.low;
            f.local_size[l] = (uint32_t)sz;
            if (v.c & LF_MAYBE) {
                f.low += 8;
                f.local_maybe_off[l] = -f.low;
            }
        }
        return true;
    }

    bool prepare_function(FnCtx& f) {
        const Inst& I = *f.I;
        u32 ret = I.ret ? I.ret : K_VOID;
        f.ret_type = ret;
        f.is_main = I.args < Sema::SPECIAL && !((u32)I.ent & (u32)EMIT) &&
                    ((u32)I.ent & ~(u32)(EMIT | RESULT | PICK)) < D->cnt[C_ENT] &&
                    en(((u32)I.ent & ~(u32)(EMIT | RESULT | PICK))).h == h_main &&
                    en(((u32)I.ent & ~(u32)(EMIT | RESULT | PICK))).scope == GLOBAL;
        if (isref(ret)) {
            f.ret_void = false; f.ret_fp = false; f.ret_kind = RET_INT;
        } else if (is_class(ret)) {
            if (sret_type(ret)) {
                // Hidden sret returns must leave the return-buffer pointer in RAX.
                // The IR optimizer only keeps RAX live at IR_RET for RET_INT/RET_FP,
                // so mark the sret return as RET_INT while still using ret_byptr/ret_void.
                f.ret_byptr = true; f.ret_void = true; f.ret_kind = RET_INT;
            } else if (trivial(ret, 0) && trivial(ret, F_DTOR)) {
                int64_t sz = 0;
                bool sb = bad; bad = false; u32 al = 1; u32 z = sizeof_type(ret, 1, al); bool failed = bad != 0; bad = sb;
                if (failed) return gap(f, "ret-type", "could not size class return type");
                sz = z;
                if (sz == 1 || sz == 2 || sz == 4 || sz == 8) {
                    f.ret_class_small = true; f.ret_void = false; f.ret_kind = RET_INT;
                } else {
                    return gap(f, "class-return", "trivial class return size " + std::to_string(sz) + " is not supported");
                }
            } else {
                return gap(f, "class-return", "non-trivial class by-value return");
            }
        } else if (nocv(ret) == K_VOID) {
            f.ret_void = true; f.ret_kind = RET_VOID;
        } else if (is_float(ret)) {
            if (base_kind(ret) == K_LDOUBLE) return gap(f, "long-double", "long double return is not supported");
            f.ret_fp = true; f.ret_void = false; f.ret_kind = RET_FP;
        } else {
            f.ret_void = false; f.ret_kind = RET_INT;
        }

        u32 self_cls = 0;
        if (I.args >= Sema::SPECIAL) {
            if ((I.args & 15) != Sema::SP_STATIC) self_cls = I.cls;
        } else {
            u32 ent = (u32)I.ent & ~(u32)(EMIT | RESULT | PICK);
            if (ent < D->cnt[C_ENT]) {
                const Ent& e = D->ent[ent];
                if (e.flags & F_CTOR) { f.is_ctor = true; f.ret_kind = RET_INT; }
                if (I.cls && !(e.flags & (F_STATIC | F_FRIEND))) self_cls = I.cls;
            }
        }
        if (!determine_self(f, self_cls)) return false;

        // Pre-allocate all locals / detect unsupported storage.
        if (!declare_locals(f, I.vars)) return false;
        // Explicit sret parameter is the first node of I.params when sret_type(ret).
        u32 params = I.params;
        if (f.ret_byptr) {
            if (!params) return gap(f, "ret-type", "explicit sret parameter missing");
            u32 lid = nd(params).a;
            auto it = f.local_off.find(lid);
            if (it == f.local_off.end()) return gap(f, "ret-type", "sret parameter local has no slot");
            f.has_retv = true; f.retv_local = lid; f.retv_off = it->second;
            params = nd(params).next;
        }
        f.local_bytes = f.low;
        f.frame_size = align16(calltemp_base_mag(f) + 32 + STACK_ARG_BYTES);

        // Prologue
        emit_push(f, RBP);
        emit_mov_rr64(f, RBP, RSP);
        emit(f, IR_PROLOGUE_SUB_RSP, RSP, 0, (uint64_t)f.frame_size);

        // Copy incoming arguments in positional slots.
        int pos = 0;
        auto store_incoming_gp = [&](int slot_index, uint32_t lid, int64_t slot_off, bool small_class, int64_t class_sz) -> bool {
            if (pos < 4) {
                if (small_class && class_sz != 8) {
                    // store full 8-byte register into the 8-byte local slot (upper bits ignored by typed loads)
                }
                emit(f, IR_MOV_MR64, RBP, GP_ARG[pos], (uint64_t)slot_off, 0);
            } else {
                int64_t src = 16 + 8 * pos; // return address + saved rbp, 32-byte home area, then stack args
                emit(f, IR_MOV_RM64, RAX, RBP, (uint64_t)src, 0);
                emit(f, IR_MOV_MR64, RBP, RAX, (uint64_t)slot_off, 0);
            }
            (void)slot_index; (void)lid;
            return true;
        };
        if (f.has_self) {
            if (pos < 4) {
                emit(f, IR_MOV_MR64, RBP, GP_ARG[pos], (uint64_t)f.self_off, 0);
            } else {
                emit(f, IR_MOV_RM64, RAX, RBP, (uint64_t)(16 + 8 * pos), 0);
                emit(f, IR_MOV_MR64, RBP, RAX, (uint64_t)f.self_off, 0);
            }
            pos++;
        }
        if (f.has_retv) {
            emit(f, IR_MOV_MR64, RBP, GP_ARG[pos], (uint64_t)f.retv_off, 0);
            pos++;
        }
        for (u32 pn = params; pn; pn = nd(pn).next) {
            u32 lid = nd(pn).a;
            if (nd(pn).op != X_LOCAL) return gap(f, "params", "unexpected parameter node");
            const Node& v = nd(lid);
            if (v.op != L_VAR) return gap(f, "params", "parameter is not L_VAR");
            auto it = f.local_off.find(lid);
            if (it == f.local_off.end()) return gap(f, "params", "parameter local has no slot");
            int64_t slot_off = it->second;
            bool byptr = (v.c & LF_BYPTR) != 0 || isref(v.t);
            int64_t csz = 0;
            bool small_class = false;
            if (byptr) {
                // pointer in a GP slot
            } else if (f.local_indirect.count(lid)) {
                // trivial class by value > 8 bytes: caller passes a pointer in a GP slot
            } else if (is_class(v.t)) {
                int64_t sz = 0;
                if (!size_of(f, v.t, sz)) return false;
                if (!trivial(v.t, 0) || !trivial(v.t, F_DTOR) || sz > 8 || (sz != 1 && sz != 2 && sz != 4 && sz != 8))
                    return gap(f, "class-arg", "class passed by value size " + std::to_string(sz) + " is not supported");
                small_class = true; csz = sz;
            } else if (is_float(v.t)) {
                if (base_kind(v.t) == K_LDOUBLE) return gap(f, "long-double", "long double parameter is not supported");
                if (pos < 4) {
                    uint8_t xr = XMM_ARG[pos];
                    if (base_kind(v.t) == K_FLOAT) emit(f, IR_MOVSS_MX, RBP, xr, (uint64_t)slot_off, 0);
                    else emit(f, IR_MOVSD_MX, RBP, xr, (uint64_t)slot_off, 0);
                } else {
                    int64_t src = 16 + 8 * pos;
                    emit(f, IR_MOV_RM64, RAX, RBP, (uint64_t)src, 0);
                    emit(f, IR_MOV_MR64, RBP, RAX, (uint64_t)slot_off, 0);
                }
                pos++;
                continue;
            }
            if (!store_incoming_gp(pos, lid, slot_off, small_class, csz)) return false;
            pos++;
        }
        for (const auto& mi : f.local_maybe_off) {
            emit_mov_ri64(f, RAX, 0);
            emit(f, IR_MOV_MR8, RBP, RAX, (uint64_t)mi.second, 0);
        }
        return true;
    }

    bool lower_one(FnCtx& f) {
        if (!prepare_function(f)) return false;
        const Inst& I = *f.I;
        if (!lower_stmts(f, I.root)) return false;
        // Final epilogue (also absorbs any label bound at the end of the body).
        if (f.is_main && !f.ret_byptr) emit_mov_ri64(f, RAX, 0);
        if (f.has_retv) emit_mov_rm(f, RAX, RBP, f.retv_off);
        if (f.is_ctor) emit_mov_rm(f, RAX, RBP, f.self_off);
        emit_leave(f);
        emit_ret(f);
        // Resolve branch targets.
        for (auto& fx : f.fixups) {
            int64_t target = f.labels[(size_t)fx.second];
            if (target < 0) return gap(f, "branch", "internal label was never bound");
            if (target >= (int64_t)f.ops.size()) return gap(f, "branch", "branch target out of range");
            f.ops[fx.first].imm = (uint64_t)target;
            if (!(f.ops[(size_t)target].flags & 1)) f.ops[(size_t)target].flags |= 1;
        }
        // Final frame size includes call temporaries allocated during lowering.
        f.frame_size = align16(calltemp_base_mag(f) + f.calltemp_used + 32 + STACK_ARG_BYTES);
        if (f.ops.size() > 2 && f.ops[2].op == IR_PROLOGUE_SUB_RSP) f.ops[2].imm = (uint64_t)f.frame_size;
        return true;
    }

    bool lower_thunk(FnCtx& f, u32 owner_inst, u32 lid) {
        const Node& v = nd(lid);
        f.inst = owner_inst;
        f.ret_type = K_VOID;
        f.ret_void = true;
        f.ret_kind = RET_VOID;
        f.local_static_sym[lid] = sym_static_local(owner_inst, lid, "LS", v.d);
        f.local_bytes = 0;
        f.frame_size = align16(calltemp_base_mag(f) + 32 + STACK_ARG_BYTES);
        emit_push(f, RBP);
        emit_mov_rr64(f, RBP, RSP);
        emit(f, IR_PROLOGUE_SUB_RSP, RSP, 0, (uint64_t)f.frame_size);
        if (!lower_stmts(f, nd(lid).next)) return false;
        emit_leave(f);
        emit_ret(f);
        for (auto& fx : f.fixups) {
            int64_t target = f.labels[(size_t)fx.second];
            if (target < 0) return gap(f, "branch", "internal label was never bound");
            if (target >= (int64_t)f.ops.size()) return gap(f, "branch", "branch target out of range");
            f.ops[fx.first].imm = (uint64_t)target;
            if (!(f.ops[(size_t)target].flags & 1)) f.ops[(size_t)target].flags |= 1;
        }
        f.frame_size = align16(calltemp_base_mag(f) + f.calltemp_used + 32 + STACK_ARG_BYTES);
        if (f.ops.size() > 2 && f.ops[2].op == IR_PROLOGUE_SUB_RSP) f.ops[2].imm = (uint64_t)f.frame_size;
        return true;
    }

    bool resolve_fixups(FnCtx& f) {
        for (auto& fx : f.fixups) {
            int64_t target = f.labels[(size_t)fx.second];
            if (target < 0) return gap(f, "branch", "internal label was never bound");
            if (target >= (int64_t)f.ops.size()) return gap(f, "branch", "branch target out of range");
            f.ops[fx.first].imm = (uint64_t)target;
            if (!(f.ops[(size_t)target].flags & 1)) f.ops[(size_t)target].flags |= 1;
        }
        return true;
    }

    bool lower_global_body(uint32_t gv, u32 body, bool reg_fini, uint32_t fini_sym, FnCtx& f) {
        const Inst& I = D->inst[gv];
        f.inst = gv; f.I = &I;
        f.ret_type = K_VOID; f.ret_void = true; f.ret_kind = RET_VOID;
        if (!declare_locals(f, I.vars)) return false;
        f.local_bytes = f.low;
        f.frame_size = align16(calltemp_base_mag(f) + 32 + STACK_ARG_BYTES);
        emit_push(f, RBP);
        emit_mov_rr64(f, RBP, RSP);
        emit(f, IR_PROLOGUE_SUB_RSP, RSP, 0, (uint64_t)f.frame_size);
        if (body && !lower_stmts(f, body)) return false;
        if (reg_fini && fini_sym != UINT32_MAX) {
            emit(f, IR_LEA_RIP_RELOC, RAX, REL_SYM, fini_sym, 0);
            uint32_t at_exit = sym_library(16);
            emit_call1(f, at_exit, RCX);
        }
        emit_leave(f);
        emit_ret(f);
        if (!resolve_fixups(f)) return false;
        f.frame_size = align16(calltemp_base_mag(f) + f.calltemp_used + 32 + STACK_ARG_BYTES);
        if (f.ops.size() > 2 && f.ops[2].op == IR_PROLOGUE_SUB_RSP) f.ops[2].imm = (uint64_t)f.frame_size;
        return true;
    }

    bool lower_helper_ir(FnCtx& f, const std::string& name) {
        auto start = [&](uint8_t rk) {
            f.ret_kind = rk;
            f.ret_void = (rk == RET_VOID);
            f.ret_fp = (rk == RET_FP);
            f.local_bytes = 0; f.low = 0; f.calltemp_used = 0;
            f.frame_size = align16(calltemp_base_mag(f) + 32 + STACK_ARG_BYTES);
            emit_push(f, RBP);
            emit_mov_rr64(f, RBP, RSP);
            emit(f, IR_PROLOGUE_SUB_RSP, RSP, 0, (uint64_t)f.frame_size);
        };
        auto finish = [&]() -> bool {
            emit_leave(f);
            emit_ret(f);
            if (!resolve_fixups(f)) return false;
            f.frame_size = align16(calltemp_base_mag(f) + f.calltemp_used + 32 + STACK_ARG_BYTES);
            if (f.ops.size() > 2 && f.ops[2].op == IR_PROLOGUE_SUB_RSP) f.ops[2].imm = (uint64_t)f.frame_size;
            return true;
        };

        if (name == "gx_inf" || name == "gx_nan" || name == "gx_nans" || name == "gx_inff" || name == "gx_nanf" || name == "gx_nansf") {
            start(RET_FP);
            uint64_t bits = 0; bool single = false;
            if (name == "gx_inf") bits = 0x7FF0000000000000ull;
            else if (name == "gx_nan") bits = 0x7FF8000000000000ull;
            else if (name == "gx_nans") bits = 0x7FF0000000000001ull;
            else if (name == "gx_inff") { bits = 0x7F800000ull; single = true; }
            else if (name == "gx_nanf") { bits = 0x7FC00000ull; single = true; }
            else { bits = 0x7F800001ull; single = true; }
            emit_mov_ri64(f, RAX, bits);
            emit(f, single ? IR_MOVD_XR : IR_MOVQ_XR, XMM0, RAX);
            return finish();
        }
        if (name == "gx_wcslen") {
            start(RET_INT);
            emit_mov_rr64(f, R10, RCX);
            emit_mov_ri64(f, RAX, 0);
            uint32_t loop = new_label(f), done = new_label(f);
            bind_label(f, loop);
            emit(f, IR_MOVZX_RM16, RCX, R10, 0, 0);
            emit_test_rr64(f, RCX, RCX);
            emit_jcc(f, CC_E, done);
            emit_add_ri64(f, R10, 2);
            emit_add_ri64(f, RAX, 1);
            emit_jmp(f, loop);
            bind_label(f, done);
            return finish();
        }
        if (name == "gx_wmemchr") {
            start(RET_INT);
            emit_mov_rr64(f, R10, RCX);
            emit_mov_rr64(f, R11, RDX);
            emit(f, IR_AND_RI64, R11, 0, 0xFFFF);
            emit_mov_rr64(f, RAX, R8);
            uint32_t loop = new_label(f), found = new_label(f), nullp = new_label(f), done = new_label(f);
            bind_label(f, loop);
            emit_test_rr64(f, RAX, RAX);
            emit_jcc(f, CC_E, nullp);
            emit(f, IR_MOVZX_RM16, RCX, R10, 0, 0);
            emit_cmp_rr64(f, RCX, R11);
            emit_jcc(f, CC_E, found);
            emit_add_ri64(f, R10, 2);
            emit_sub_ri64(f, RAX, 1);
            emit_jmp(f, loop);
            bind_label(f, found);
            emit_mov_rr64(f, RAX, R10);
            emit_jmp(f, done);
            bind_label(f, nullp);
            emit_mov_ri64(f, RAX, 0);
            bind_label(f, done);
            return finish();
        }
        if (name == "gx_wmemcmp") {
            start(RET_INT);
            emit_mov_rr64(f, R10, RCX);
            emit_mov_rr64(f, R11, RDX);
            emit_mov_rr64(f, RAX, R8);
            uint32_t loop = new_label(f), zero = new_label(f), diff = new_label(f), less = new_label(f), done = new_label(f);
            bind_label(f, loop);
            emit_test_rr64(f, RAX, RAX);
            emit_jcc(f, CC_E, zero);
            emit(f, IR_MOVZX_RM16, RCX, R10, 0, 0);
            emit(f, IR_MOVZX_RM16, RDX, R11, 0, 0);
            emit_cmp_rr64(f, RCX, RDX);
            emit_jcc(f, CC_NE, diff);
            emit_add_ri64(f, R10, 2);
            emit_add_ri64(f, R11, 2);
            emit_sub_ri64(f, RAX, 1);
            emit_jmp(f, loop);
            bind_label(f, diff);
            emit_cmp_rr64(f, RCX, RDX);
            emit_jcc(f, CC_B, less);
            emit_mov_ri64(f, RAX, 1);
            emit_jmp(f, done);
            bind_label(f, less);
            emit_mov_ri64(f, RAX, ~0ull);
            emit_jmp(f, done);
            bind_label(f, zero);
            emit_mov_ri64(f, RAX, 0);
            bind_label(f, done);
            return finish();
        }
        if (name == "_ReadWriteBarrier") {
            start(RET_VOID);
            return finish();
        }
        if (name.rfind("__iso_volatile_", 0) == 0) {
            bool store = name.rfind("__iso_volatile_store", 0) == 0;
            int width = 0;
            if (name.size() >= 2 && name.compare(name.size() - 2, 2, "64") == 0) width = 64;
            else if (name.size() >= 2 && name.compare(name.size() - 2, 2, "16") == 0) width = 16;
            else if (name.size() >= 1 && name.back() == '8') width = 8;
            else width = 32;
            if (store) {
                start(RET_VOID);
                emit_mov_rr64(f, RAX, RDX);
                if (width == 64) emit(f, IR_MOV_MR64, RCX, RAX, 0, 0);
                else if (width == 32) emit(f, IR_MOV_MR32, RCX, RAX, 0, 0);
                else if (width == 16) emit(f, IR_MOV_MR16, RCX, RAX, 0, 0);
                else emit(f, IR_MOV_MR8, RCX, RAX, 0, 0);
                return finish();
            } else {
                start(RET_INT);
                if (width == 64) load_scalar_from(f, K_LLONG, RCX, 0);
                else if (width == 32) load_scalar_from(f, K_INT, RCX, 0);
                else if (width == 16) load_scalar_from(f, K_SHORT, RCX, 0);
                else load_scalar_from(f, K_CHAR, RCX, 0);
                return finish();
            }
        }
        if (name == "_byteswap_ushort") {
            start(RET_INT);
            emit_mov_rr64(f, RAX, RCX);
            emit(f, IR_AND_RI64, RAX, 0, 0xFFFF);
            emit_mov_rr64(f, R10, RAX);
            emit(f, IR_SHR_I64, RAX, 8, 0, 0);
            emit(f, IR_SHL_I64, R10, 8, 0, 0);
            emit(f, IR_OR_RR64, RAX, R10);
            emit(f, IR_AND_RI64, RAX, 0, 0xFFFF);
            return finish();
        }
        if (name == "_byteswap_ulong") {
            start(RET_INT);
            emit_mov_rr32(f, RAX, RCX);
            emit(f, IR_BSWAP32, RAX, 0, 0, 0);
            emit_mov_rr32(f, RAX, RAX);
            return finish();
        }
        if (name == "_byteswap_uint64") {
            start(RET_INT);
            emit_mov_rr64(f, RAX, RCX);
            emit(f, IR_BSWAP64, RAX, 0, 0, 0);
            return finish();
        }
        if (name.rfind("_BitScan", 0) == 0) {
            bool rev = name.find("Reverse") != std::string::npos;
            bool wide = name.size() >= 2 && name.compare(name.size() - 2, 2, "64") == 0;
            start(RET_INT);
            emit_mov_rr64(f, R10, RCX);
            if (wide) emit_mov_rr64(f, R11, RDX); else emit_mov_rr32(f, R11, RDX);
            uint32_t zero = new_label(f), loop = new_label(f), done = new_label(f), end = new_label(f);
            emit_test_rr64(f, R11, R11);
            emit_jcc(f, CC_E, zero);
            emit_mov_ri64(f, RAX, 0);
            bind_label(f, loop);
            if (!rev) {
                emit_mov_rr64(f, RDX, R11);
                emit(f, IR_AND_RI64, RDX, 0, 1);
                emit_test_rr64(f, RDX, RDX);
                emit_jcc(f, CC_NE, done);
                emit(f, IR_SHR_I64, R11, 1, 0, 0);
                emit_add_ri64(f, RAX, 1);
                emit_jmp(f, loop);
            } else {
                emit(f, IR_SHR_I64, R11, 1, 0, 0);
                emit_jcc(f, CC_E, done);
                emit_add_ri64(f, RAX, 1);
                emit_jmp(f, loop);
            }
            bind_label(f, done);
            emit(f, IR_MOV_MR32, R10, RAX, 0, 0);
            emit_mov_ri64(f, RAX, 1);
            emit_jmp(f, end);
            bind_label(f, zero);
            emit_mov_ri64(f, RAX, 0);
            bind_label(f, end);
            return finish();
        }
        if (name.rfind("_Interlocked", 0) == 0) {
            std::string rest = name.substr(std::strlen("_Interlocked"));
            int width = 32; bool pointer = false;
            if (rest.size() >= 7 && rest.compare(rest.size() - 7, 7, "Pointer") == 0) {
                pointer = true; width = 64; rest.resize(rest.size() - 7);
            } else if (rest.size() >= 2 && rest.compare(rest.size() - 2, 2, "64") == 0) {
                width = 64; rest.resize(rest.size() - 2);
            } else if (rest.size() >= 2 && rest.compare(rest.size() - 2, 2, "16") == 0) {
                width = 16; rest.resize(rest.size() - 2);
            } else if (!rest.empty() && rest.back() == '8') {
                width = 8; rest.pop_back();
            }
            u32 t = pointer ? K_ULLONG : width == 8 ? K_CHAR : width == 16 ? K_SHORT : width == 32 ? K_LONG : K_LLONG;
            start(RET_INT);
            if (rest == "Increment" || rest == "Decrement") {
                load_scalar_from(f, t, RCX, 0);
                emit(f, rest == "Increment" ? IR_ADD_RI64 : IR_SUB_RI64, RAX, 0, 1);
                store_scalar_to(f, t, RCX, 0);
                normalize(f, t);
                return finish();
            }
            if (rest == "Exchange") {
                load_scalar_from(f, t, RCX, 0);
                emit_mov_rr64(f, R10, RAX);
                emit_mov_rr64(f, RAX, RDX);
                normalize(f, t);
                store_scalar_to(f, t, RCX, 0);
                emit_mov_rr64(f, RAX, R10);
                normalize(f, t);
                return finish();
            }
            if (rest == "ExchangeAdd") {
                load_scalar_from(f, t, RCX, 0);
                emit_mov_rr64(f, R10, RAX);
                emit_mov_rr64(f, RAX, RDX);
                normalize(f, t);
                emit(f, IR_ADD_RR64, RAX, R10);
                store_scalar_to(f, t, RCX, 0);
                emit_mov_rr64(f, RAX, R10);
                normalize(f, t);
                return finish();
            }
            if (rest == "CompareExchange") {
                load_scalar_from(f, t, RCX, 0);
                emit_mov_rr64(f, R10, RAX);
                emit_mov_rr64(f, RAX, R8);
                normalize(f, t);
                emit_cmp_rr64(f, RAX, R10);
                uint32_t skip = new_label(f);
                emit_jcc(f, CC_NE, skip);
                emit_mov_rr64(f, RAX, RDX);
                normalize(f, t);
                store_scalar_to(f, t, RCX, 0);
                bind_label(f, skip);
                emit_mov_rr64(f, RAX, R10);
                normalize(f, t);
                return finish();
            }
            if (rest == "And" || rest == "Or" || rest == "Xor") {
                load_scalar_from(f, t, RCX, 0);
                emit_mov_rr64(f, R10, RAX);
                emit_mov_rr64(f, RAX, RDX);
                normalize(f, t);
                if (rest == "And") emit(f, IR_AND_RR64, RAX, R10);
                else if (rest == "Or") emit(f, IR_OR_RR64, RAX, R10);
                else emit(f, IR_XOR_RR64, RAX, R10);
                store_scalar_to(f, t, RCX, 0);
                emit_mov_rr64(f, RAX, R10);
                normalize(f, t);
                return finish();
            }
            return false;
        }
        return false;
    }

    // ------------------------------------------------------------ validation
    void add_err(FnReport& r, const std::string& e) { r.errors.push_back(e); }
    bool is_mem_op(uint8_t op) {
        return (op >= IR_MOV_RM64 && op <= IR_MOV_MR8) || op == IR_LEA || op == IR_MOVSD_XM || op == IR_MOVSD_MX ||
               op == IR_MOVSS_XM || op == IR_MOVSS_MX || op == IR_MOVUPS_XM || op == IR_MOVUPS_MX;
    }
    void validate(const std::vector<IrOp>& ops, const std::vector<Symbol>& syms, FnReport& r) {
        const uint32_t n = (uint32_t)ops.size();
        if (n == 0) { add_err(r, "empty IR"); return; }
        if (n >= 3 && (ops[0].op != IR_PUSH || ops[0].r1 != RBP || ops[1].op != IR_MOV_RR64 ||
            ops[1].r1 != RBP || ops[1].r2 != RSP || ops[2].op != IR_PROLOGUE_SUB_RSP || ops[2].r1 != RSP)) {
            add_err(r, "missing standard prologue (push rbp; mov rbp,rsp; sub rsp,frame)");
        }
        if (n >= 3 && ops[2].op == IR_PROLOGUE_SUB_RSP && (ops[2].imm % 16 != 0)) add_err(r, "frame size is not 16-byte aligned");
        if (ops[n - 1].op != IR_RET) add_err(r, "function does not end with IR_RET");
        const int64_t frame = (n >= 3 && ops[2].op == IR_PROLOGUE_SUB_RSP) ? (int64_t)ops[2].imm : 0;
        auto check_rbp_disp = [&](uint32_t i, uint8_t base, uint64_t imm) {
            if (base != RBP) return;
            const int64_t disp = (int64_t)imm;
            if (disp < 0) {
                if (-disp > frame) add_err(r, "op " + std::to_string(i) + ": RBP displacement outside frame");
            } else if (disp >= 16 && disp <= 16 + 8 * (int64_t)ARGSTAGE_SLOTS) {
                // incoming stack arguments live above the return address, saved RBP and 32-byte home area
            } else {
                add_err(r, "op " + std::to_string(i) + ": unexpected positive RBP displacement");
            }
        };
        for (uint32_t i = 0; i < n; i++) {
            const IrOp& o = ops[i];
            if (o.op >= IR__COUNT) { add_err(r, "op " + std::to_string(i) + ": invalid opcode " + std::to_string(o.op)); continue; }
            switch (o.op) {
            case IR_JMP:
                if (o.imm >= n) add_err(r, "op " + std::to_string(i) + ": JMP target out of range");
                else if (!(ops[(size_t)o.imm].flags & 1)) add_err(r, "op " + std::to_string(i) + ": JMP target not marked");
                if (o.r1 != 0) add_err(r, "op " + std::to_string(i) + ": JMP r1 should be 0");
                break;
            case IR_JCC:
                if (o.imm >= n) add_err(r, "op " + std::to_string(i) + ": JCC target out of range");
                else if (!(ops[(size_t)o.imm].flags & 1)) add_err(r, "op " + std::to_string(i) + ": JCC target not marked");
                if (o.r1 > 15) add_err(r, "op " + std::to_string(i) + ": JCC condition code out of range");
                break;
            case IR_RET:
                if (o.r1 > RET_FP) add_err(r, "op " + std::to_string(i) + ": RET return-kind out of range");
                if (i == 0 || ops[i - 1].op != IR_LEAVE) add_err(r, "op " + std::to_string(i) + ": RET without immediately preceding LEAVE");
                break;
            case IR_CALL_SYM:
                if (o.imm >= syms.size()) add_err(r, "op " + std::to_string(i) + ": CALL_SYM symbol out of range");
                else if (syms[(size_t)o.imm].kind != SYM_FUNC && syms[(size_t)o.imm].kind != SYM_LIBRARY)
                    add_err(r, "op " + std::to_string(i) + ": CALL_SYM target is not a function/library symbol");
                if ((o.aux & CALL_ARGS) == 0) add_err(r, "op " + std::to_string(i) + ": CALL_SYM aux lacks CALL_ARGS");
                break;
            case IR_CALL_R64:
                if (o.r1 >= 16) add_err(r, "op " + std::to_string(i) + ": CALL_R64 register out of range");
                if ((o.aux & CALL_ARGS) == 0) add_err(r, "op " + std::to_string(i) + ": CALL_R64 aux lacks CALL_ARGS");
                break;
            case IR_LEA_RIP_RELOC:
                if (o.r1 >= 16) add_err(r, "op " + std::to_string(i) + ": LEA_RIP_RELOC register out of range");
                if (o.r2 != REL_SYM) add_err(r, "op " + std::to_string(i) + ": LEA_RIP_RELOC target kind not REL_SYM");
                if (o.imm >= syms.size()) add_err(r, "op " + std::to_string(i) + ": LEA_RIP_RELOC symbol out of range");
                break;
            case IR_SETCC:
                if (o.r1 > 15) add_err(r, "op " + std::to_string(i) + ": SETCC condition code out of range");
                if (o.r2 >= 16) add_err(r, "op " + std::to_string(i) + ": SETCC register out of range");
                break;
            case IR_PUSH: case IR_POP:
                if (o.r1 >= 16) add_err(r, "op " + std::to_string(i) + ": PUSH/POP register out of range");
                break;
            case IR_PROLOGUE_SUB_RSP:
                break;
            default:
                if (is_mem_op(o.op)) {
                    if (o.r1 >= 16 || o.r2 >= 16) add_err(r, "op " + std::to_string(i) + ": memory operand register out of range");
                    if (o.aux != 0) add_err(r, "op " + std::to_string(i) + ": unexpected aux on memory operand");
                    if (o.op == IR_LEA || (o.op >= IR_MOV_RM64 && o.op <= IR_MOV_RM32) || (o.op >= IR_MOVSXD_RM && o.op <= IR_MOVZX_RM16) ||
                        o.op == IR_MOVSD_XM || o.op == IR_MOVSS_XM || o.op == IR_MOVUPS_XM)
                        check_rbp_disp(i, o.r2, o.imm);
                    else
                        check_rbp_disp(i, o.r1, o.imm);
                } else if (o.op == IR_MOV_RI64 || o.op == IR_MOV_RI32 || o.op == IR_ADD_RI64 || o.op == IR_SUB_RI64 ||
                           o.op == IR_AND_RI64 || o.op == IR_OR_RI64 || o.op == IR_XOR_RI64 || o.op == IR_CMP_RI64 ||
                           o.op == IR_IMUL_RRI64 || o.op == IR_SHL_I32 || o.op == IR_SHR_I32 || o.op == IR_SAR_I32 ||
                           o.op == IR_ADD_RI32 || o.op == IR_SUB_RI32 || o.op == IR_AND_RI32 || o.op == IR_OR_RI32 ||
                           o.op == IR_XOR_RI32 || o.op == IR_CMP_RI32) {
                    if (o.r1 >= 16) add_err(r, "op " + std::to_string(i) + ": immediate-op register out of range");
                } else {
                    if (o.r1 >= 16 || o.r2 >= 16) add_err(r, "op " + std::to_string(i) + ": register operand out of range");
                }
                break;
            }
        }
    }
    void validate_fn(const FnCtx& f, FnReport& r) {
        validate(f.ops, symbols_, r);
        if (!r.errors.empty()) r.valid = false;
        else r.valid = true;
    }
};

inline JsonReport ToIr::lower_all(Db* db) {
    JsonReport rep;
    start(db, 0);
    symbols_.clear();
    sym_index_.clear();
    pending_thunks_.clear();
    thunk_index_.clear();
    global_insts_.clear();
    auto push_synth = [&](FnReport& fr, FnCtx& f) {
        if (!f.gap_flag) {
            fr.lowered = true;
            fr.ops = (uint32_t)f.ops.size();
            fr.frame = (uint32_t)f.frame_size;
            fr.ret_kind = f.ret_kind;
            fr.code = f.ops;
            validate_fn(f, fr);
            rep.total_ops += fr.ops;
            for (const IrOp& o : f.ops) if (o.op < IR__COUNT) rep.hist.counts[o.op]++;
            if (!fr.errors.empty()) rep.validation_errors += (uint32_t)fr.errors.size();
        } else {
            fr.lowered = false;
            fr.valid = false;
            fr.gap_kind = f.gap_kind.empty() ? "synthetic" : f.gap_kind;
            fr.gap = f.gapmsg.empty() ? "synthetic lowering failed" : f.gapmsg;
            rep.functions_with_gap++;
        }
        rep.functions.push_back(fr);
    };
    uint32_t ni = D->cnt[C_INST];
    for (uint32_t id = 1; id < ni; id++) {
        const Inst& I = D->inst[id];
        if (I.status != I_DONE) continue;
        if (I.args >= Sema::SPECIAL) {
            if ((I.args & 15) == Sema::SP_VTABLE) { sym_data(id); continue; }
        } else if ((u32)I.ent & (u32)EMIT) {
            sym_data(id);
            global_insts_.push_back(id);
            continue;
        }
        if (!I.root) continue;
        bool is_func = false;
        if (I.args >= Sema::SPECIAL) {
            uint32_t k = (I.args - Sema::SPECIAL) & 15;
            is_func = (k != Sema::SP_VTABLE);
        } else {
            u32 ent = (u32)I.ent & ~(u32)(EMIT | RESULT | PICK);
            if (ent < D->cnt[C_ENT] && D->ent[ent].kind == E_FUNC) is_func = true;
        }
        if (!is_func) continue;
        if (skip_fn_body(I)) continue;
        rep.functions_total++;
        FnCtx f;
        f.inst = id;
        f.I = &I;
        FnReport fr;
        fr.inst = id;
        fr.name = inst_name(id);
        // make sure symbols used by lowered functions exist even if a call target was not lowered yet
        fr.sym = sym_func(id);
        bool lowered = lower_one(f);
        if (lowered && !f.gap_flag) {
            fr.lowered = true;
            fr.ops = (uint32_t)f.ops.size();
            fr.frame = (uint32_t)f.frame_size;
            fr.ret_kind = f.ret_kind;
            fr.code = f.ops;
            validate_fn(f, fr);
            rep.functions_lowered++;
            rep.total_ops += fr.ops;
            for (const IrOp& o : f.ops) if (o.op < IR__COUNT) rep.hist.counts[o.op]++;
            if (!fr.errors.empty()) rep.validation_errors += (uint32_t)fr.errors.size();
        } else {
            fr.lowered = false;
            fr.valid = false;
            fr.gap_kind = f.gap_kind.empty() ? "internal" : f.gap_kind;
            fr.gap = f.gapmsg.empty() ? "lowering failed" : f.gapmsg;
            rep.functions_with_gap++;
        }
        rep.functions.push_back(fr);
    }
    // Static-local destructor thunks (synthetic functions referenced by atexit in S_ONCE).
    for (const PendingThunk& pt : pending_thunks_) {
        FnCtx tf;
        tf.I = &D->inst[pt.owner_inst];
        FnReport tr;
        tr.inst = pt.owner_inst;
        tr.name = "dtor_static_" + std::to_string(pt.owner_inst) + "_" + std::to_string(pt.lid);
        tr.synthetic = true;
        tr.sym = pt.sym;
        if (tr.sym < symbols_.size()) { symbols_[tr.sym].name = tr.name; symbols_[tr.sym].flags = 1; }
        bool ok = lower_thunk(tf, pt.owner_inst, pt.lid);
        if (ok && !tf.gap_flag) {
            tr.lowered = true;
            tr.ops = (uint32_t)tf.ops.size();
            tr.frame = (uint32_t)tf.frame_size;
            tr.ret_kind = tf.ret_kind;
            tr.code = tf.ops;
            validate_fn(tf, tr);
            rep.total_ops += tr.ops;
            for (const IrOp& o : tf.ops) if (o.op < IR__COUNT) rep.hist.counts[o.op]++;
            if (!tr.errors.empty()) rep.validation_errors += (uint32_t)tr.errors.size();
        } else {
            tr.lowered = false;
            tr.valid = false;
            tr.gap_kind = tf.gap_kind.empty() ? "static-local-dtor" : tf.gap_kind;
            tr.gap = tf.gapmsg.empty() ? "static local destructor thunk lowering failed" : tf.gapmsg;
            for (FnReport& owner : rep.functions) {
                if (owner.inst == pt.owner_inst && !owner.synthetic && owner.lowered) {
                    owner.lowered = false;
                    owner.valid = false;
                    owner.gap_kind = tr.gap_kind;
                    owner.gap = tr.gap;
                    rep.functions_lowered--;
                    rep.functions_with_gap++;
                    break;
                }
            }
        }
        rep.functions.push_back(tr);
    }
    // Global variable initializers and destructors, in the order MSVC/generated-C start_ uses.
    std::vector<uint32_t> starts;
    for (uint32_t gid : global_insts_) {
        const Inst& I = D->inst[gid];
        if (!(I.params == 3 && (I.root || I.fini))) continue;
        uint32_t ent = (uint32_t)I.ent & ~(uint32_t)(EMIT | RESULT | PICK);
        bool dup = false;
        if (ent < D->cnt[C_ENT]) {
            const Ent& xe = D->ent[ent];
            if (xe.kind == E_VAR && xe.name < D->ntok) {
                const Tok& xt = D->tok[xe.name];
                const char* nm = D->src + xt.off;
                const bool is_helper = (xt.len == 37 && std::memcmp(nm, "_gde_engine_class_registration_helper", 37) == 0);
                const bool is_callbacks = (xt.len == 22 && std::memcmp(nm, "_gde_binding_callbacks", 22) == 0);
                // constexpr/inline data members (e.g. hash_table_size_primes, MAX_OCCUPANCY) have no
                // separate static initializer emitted elsewhere; keep their runtime initializers so
                // they do not remain zeroed BSS.
                const bool is_constexpr = (xe.flags & F_CONSTEXPR) != 0;
                if (xe.parent >= 0 && xe.parent < (i32)D->cnt[C_ENT]) {
                    // Side-effect class static members pulled in by class instantiation are not emitted
                    // as global init entries; keep EngineClassRegistration helpers and the callbacks
                    // they register (direct-IR emits the callback table as runtime-initialized data).
                    if (is_constexpr) {
                        // keep constexpr data member initializers
                    }
                    else if (!is_helper && !is_callbacks) {
                        // Keep out-of-line static data member definitions from this TU (mangled
                        // external symbols); drop header class-instantiation artifacts.
                        if (!is_export_var(I)) dup = true;
                    }
                    else if (is_callbacks) {
                        // Each class has its own callback table; keep every unique one.
                    }
                    else {
                        const u64 ph = D->ent[xe.parent].h;
                        for (uint32_t prev : starts) {
                            const Inst& P = D->inst[prev];
                            uint32_t pe = (uint32_t)P.ent & ~(uint32_t)(EMIT | RESULT | PICK);
                            if (pe >= D->cnt[C_ENT]) continue;
                            const Ent& ye = D->ent[pe];
                            if (!(ye.kind == E_VAR && ye.parent >= 0 && ye.parent < (i32)D->cnt[C_ENT] && ye.name < D->ntok)) continue;
                            if (D->ent[ye.parent].h != ph) continue;
                            const Tok& yt = D->tok[ye.name];
                            if (yt.len == xt.len && std::memcmp(D->src + yt.off, D->src + xt.off, xt.len) == 0) { dup = true; break; }
                        }
                    }
                } else {
                    // Keep all non-member global initializers: user TUs rely on them for
                    // static containers and constexpr tables (e.g. s_key_scopes,
                    // hash_table_size_primes, ds_resource_format_loader).
                }
            }
        }
        if (!dup) starts.push_back(gid);
    }
    std::stable_sort(starts.begin(), starts.end(), [&](uint32_t a, uint32_t b) {
        uint32_t ea = (uint32_t)D->inst[a].ent & ~(uint32_t)EMIT;
        uint32_t eb = (uint32_t)D->inst[b].ent & ~(uint32_t)EMIT;
        uint32_t na = ea < D->cnt[C_ENT] ? (uint32_t)D->ent[ea].name : 0;
        uint32_t nb = eb < D->cnt[C_ENT] ? (uint32_t)D->ent[eb].name : 0;
        return na < nb;
    });
    for (uint32_t gid : starts) {
        const Inst& I = D->inst[gid];
        uint32_t fini_sym = UINT32_MAX;
        if (I.fini) {
            fini_sym = intern_symbol(SYM_FUNC, "GF:" + std::to_string(gid), "__gfini_" + std::to_string(gid), UINT32_MAX);
            symbols_[fini_sym].kind = SYM_FUNC; symbols_[fini_sym].flags = 1; symbols_[fini_sym].fixed = true;
            FnCtx ff; ff.inst = gid; ff.I = &I;
            FnReport fr; fr.inst = gid; fr.name = "__gfini_" + std::to_string(gid);
            fr.synthetic = true; fr.sym = fini_sym;
            bool ok = lower_global_body(gid, I.fini, false, UINT32_MAX, ff);
            if (!ok && !ff.gap_flag) { ff.gap_flag = true; ff.gap_kind = "global-fini"; ff.gapmsg = "global destructor lowering failed"; }
            push_synth(fr, ff);
        }
        uint32_t init_sym = intern_symbol(SYM_FUNC, "GI:" + std::to_string(gid), "__ginit_" + std::to_string(gid), UINT32_MAX);
        symbols_[init_sym].kind = SYM_FUNC; symbols_[init_sym].flags = 1; symbols_[init_sym].fixed = true;
        FnCtx fi; fi.inst = gid; fi.I = &I;
        FnReport ir; ir.inst = gid; ir.name = "__ginit_" + std::to_string(gid);
        ir.synthetic = true; ir.init_fn = true; ir.sym = init_sym;
        bool ok = lower_global_body(gid, I.root, I.fini != 0, fini_sym, fi);
        if (!ok && !fi.gap_flag) { fi.gap_flag = true; fi.gap_kind = "global-init"; fi.gapmsg = "global initializer lowering failed"; }
        push_synth(ir, fi);
    }
    // Runtime helper definitions (gx_* and MSVC intrinsic helpers) emitted as local functions.
    std::vector<uint32_t> helper_ids;
    for (uint32_t i = 0; i < (uint32_t)symbols_.size(); i++) {
        const Symbol& s = symbols_[i];
        if (s.fixed || s.kind != SYM_FUNC) continue;
        if (s.inst == UINT32_MAX) {
            if (is_gx_helper_name(s.name)) helper_ids.push_back(i);
        } else if (s.inst < D->cnt[C_INST] && !D->inst[s.inst].root && is_intrinsic_helper(D->inst[s.inst])) {
            helper_ids.push_back(i);
        }
    }
    for (uint32_t sid : helper_ids) {
        std::string hname = symbols_[sid].inst == UINT32_MAX ? symbols_[sid].name : raw_inst_name(symbols_[sid].inst);
        uint32_t hinst = symbols_[sid].inst;
        symbols_[sid].name = hname; symbols_[sid].fixed = true; symbols_[sid].flags = 1;
        FnCtx hf;
        FnReport hr; hr.inst = hinst == UINT32_MAX ? 0 : hinst; hr.name = hname;
        hr.synthetic = true; hr.sym = sid;
        bool ok = lower_helper_ir(hf, hname);
        if (!ok && !hf.gap_flag) { hf.gap_flag = true; hf.gap_kind = "helper"; hf.gapmsg = "unsupported runtime helper " + hname; }
        push_synth(hr, hf);
    }
    finalize_symbols();
    rep.symbols = symbols_;
    return rep;
}

inline std::string json_escape(const std::string& s) {
    std::string o;
    o.reserve(s.size() + 8);
    for (unsigned char c : s) {
        switch (c) {
        case '"': o += "\\\""; break;
        case '\\': o += "\\\\"; break;
        case '\n': o += "\\n"; break;
        case '\r': o += "\\r"; break;
        case '\t': o += "\\t"; break;
        default:
            if (c < 32 || c >= 127) { char b[8]; snprintf(b, sizeof b, "\\u%04x", (unsigned)c); o += b; }
            else o += (char)c;
            break;
        }
    }
    return o;
}

inline std::string ToIr::to_bundle(const JsonReport& r) {
    std::string o;
    uint32_t nf = 0, no = 0;
    for (const FnReport& f : r.functions) if (f.lowered && f.valid) { nf++; no += (uint32_t)f.code.size(); }
    o.append("GXIRBND1", 8);
    bundle_u32(o, 2u);
    bundle_u32(o, (uint32_t)r.symbols.size());
    bundle_u32(o, nf);
    bundle_u32(o, no);
    bundle_u32(o, 0u);
    for (const Symbol& s : r.symbols) {
        bundle_u32(o, (uint32_t)s.kind);
        bundle_u32(o, (uint32_t)s.name.size());
        bundle_u32(o, (uint32_t)s.bytes.size());
        bundle_u32(o, s.inst);
        bundle_u32(o, s.size);
        bundle_u32(o, s.align);
        bundle_u32(o, s.flags);
        bundle_u32(o, (uint32_t)s.relocs.size());
        o.append(s.name);
        o.append(s.bytes);
        for (const DataReloc& rl : s.relocs) {
            bundle_u64(o, rl.offset);
            bundle_u32(o, rl.target);
            bundle_u32(o, (uint32_t)rl.addend);
        }
    }
    for (const FnReport& f : r.functions) {
        if (!(f.lowered && f.valid)) continue;
        bundle_u32(o, f.sym);
        bundle_u32(o, (f.synthetic ? 1u : 0u) | (f.init_fn ? 2u : 0u));
        bundle_u32(o, (uint32_t)f.code.size());
        bundle_u32(o, f.frame);
        bundle_u32(o, (uint32_t)f.ret_kind);
        bundle_u32(o, f.inst);
        for (const IrOp& op : f.code) {
            uint64_t lo = (uint64_t)op.op | ((uint64_t)op.r1 << 8) | ((uint64_t)op.r2 << 16) |
                          ((uint64_t)op.flags << 24) | ((uint64_t)op.aux << 32);
            bundle_u64(o, lo);
            bundle_u64(o, op.imm);
        }
    }
    return o;
}

inline std::string ToIr::to_json(const JsonReport& r) {
    std::string o;
    o.reserve(4096 + r.functions.size() * 160);
    char buf[128];
    o += "{";
    snprintf(buf, sizeof buf, "\"functions_total\":%u,\"functions_lowered\":%u,\"functions_with_gap\":%u,\"total_ops\":%u,\"validation_errors\":%u,\"symbols\":%u,",
             r.functions_total, r.functions_lowered, r.functions_with_gap, r.total_ops, r.validation_errors, (unsigned)r.symbols.size());
    o += buf;
    o += "\"op_hist\":{";
    bool first = true;
    for (int i = 0; i < (int)IR__COUNT; i++) {
        if (!r.hist.counts[i]) continue;
        if (!first) o += ",";
        first = false;
        o += "\""; o += OPCODE_NAMES[i]; o += "\":";
        snprintf(buf, sizeof buf, "%llu", (unsigned long long)r.hist.counts[i]);
        o += buf;
    }
    o += "},\"functions\":[";
    for (size_t i = 0; i < r.functions.size(); i++) {
        const FnReport& f = r.functions[i];
        if (i) o += ",";
        o += "{\"inst\":"; snprintf(buf, sizeof buf, "%u", f.inst); o += buf;
        o += ",\"name\":\""; o += json_escape(f.name); o += "\"";
        o += ",\"lowered\":"; o += f.lowered ? "true" : "false";
        o += ",\"valid\":"; o += f.valid ? "true" : "false";
        o += ",\"ops\":"; snprintf(buf, sizeof buf, "%u", f.ops); o += buf;
        o += ",\"frame\":"; snprintf(buf, sizeof buf, "%u", f.frame); o += buf;
        o += ",\"gap_kind\":\""; o += json_escape(f.gap_kind); o += "\"";
        o += ",\"gap\":\""; o += json_escape(f.gap); o += "\"";
        o += ",\"errors\":[";
        for (size_t k = 0; k < f.errors.size(); k++) {
            if (k) o += ",";
            o += "\""; o += json_escape(f.errors[k]); o += "\"";
        }
        o += "]}";
    }
    o += "]}";
    return o;
}

#endif // !__CUDA_ARCH__

} // namespace toir
