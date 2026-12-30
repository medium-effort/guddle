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

struct Symbol {
    SymbolKind kind;
    std::string name;
    uint32_t inst;
    std::string bytes; // raw data bytes for string/guid symbols
    uint32_t size = 0;
    uint32_t align = 1;
    uint32_t flags = 0; // bit 0: defined in this object, bit 1: external linkage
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
        std::unordered_map<uint32_t, bool> local_indirect;
        int64_t low = 0;        // positive byte magnitude used by locals below rbp
        int64_t local_bytes = 0;
        int64_t calltemp_used = 0;
        int64_t self_off = 0;
        bool has_self = false;
        int64_t retv_off = 0;
        bool has_retv = false;
        uint32_t retv_local = 0;
        bool ret_class_sret_trivial = false;
        int64_t frame_size = 0;
        uint32_t sp = 0;
        std::vector<int64_t> labels;
        std::vector<std::pair<uint32_t, int>> fixups;
        std::vector<int> pending;
        std::vector<Flow> flow;
        std::unordered_map<uint32_t, int> case_label;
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

    std::string decode_string_tokens(uint32_t first_tok, uint32_t count) const {
        std::string out;
        for (uint32_t i = 0; i < count && first_tok + i < D->ntok; i++) {
            const Tok& t = tk(first_tok + i);
            const char* s = D->src + t.off;
            uint32_t n = t.len, p = 0;
            while (p < n && s[p] != '"') p++;
            if (p >= n) continue;
            p++;
            while (p < n) {
                unsigned char c = (unsigned char)s[p++];
                if (c == '"') break;
                if (c != '\\') { out.push_back((char)c); continue; }
                if (p >= n) break;
                char e = s[p++];
                switch (e) {
                case 'n': out.push_back('\n'); break;
                case 't': out.push_back('\t'); break;
                case 'r': out.push_back('\r'); break;
                case 'a': out.push_back('\a'); break;
                case 'b': out.push_back('\b'); break;
                case 'f': out.push_back('\f'); break;
                case 'v': out.push_back('\v'); break;
                case '\\': out.push_back('\\'); break;
                case '\'': out.push_back('\''); break;
                case '"': out.push_back('"'); break;
                case '?': out.push_back('?'); break;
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
                    if (k) out.push_back((char)(v & 0xFF));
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
                    break;
                }
                default:
                    if (e >= '0' && e <= '7') {
                        unsigned v = (unsigned)(e - '0'); int k = 1;
                        while (k < 3 && p < n && s[p] >= '0' && s[p] <= '7') {
                            v = v * 8u + (unsigned)(s[p++] - '0'); k++;
                        }
                        out.push_back((char)(v & 0xFF));
                    } else {
                        out.push_back(e);
                    }
                    break;
                }
            }
        }
        out.push_back('\0');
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
            if (s.kind == SYM_LIBRARY) {
                s.flags = 2; s.size = 0; s.align = 1;
            } else if (s.kind == SYM_STRING) {
                s.flags = 1; s.size = (uint32_t)s.bytes.size(); s.align = 1;
            } else if (s.kind == SYM_DATA) {
                if (s.bytes.empty() && s.size == 0) { s.size = 8; s.align = 8; }
                if (!s.flags) s.flags = 1;
            } else if (s.kind == SYM_FUNC) {
                bool has_body = s.inst < D->cnt[C_INST] && D->inst[s.inst].root != 0;
                if (has_body) {
                    bool is_main_fn = false;
                    const Inst& I = D->inst[s.inst];
                    if (I.args < Sema::SPECIAL && !((u32)I.ent & (u32)EMIT)) {
                        u32 ent = (u32)I.ent & ~(u32)(EMIT | RESULT | PICK);
                        if (ent < D->cnt[C_ENT]) {
                            const Ent& e = D->ent[ent];
                            if (e.h == h_main && e.scope == GLOBAL && s.name.rfind("main@", 0) == 0) is_main_fn = true;
                        }
                    }
                    if (is_main_fn) { s.name = "main"; s.flags = 3; }
                    else { s.flags = 1; }
                } else {
                    s.name = raw_inst_name(s.inst);
                    s.flags = 2;
                }
            }
        }
    }

    static void bundle_u32(std::string& o, uint32_t v) { o.append((const char*)&v, 4); }
    static void bundle_u64(std::string& o, uint64_t v) { o.append((const char*)&v, 8); }
    std::vector<Symbol> symbols_;
    std::string cur_file_;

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
    uint32_t sym_func(uint32_t inst) {
        return intern_symbol(SYM_FUNC, "F:" + std::to_string(inst), inst_name(inst), inst);
    }
    uint32_t sym_data(uint32_t inst) {
        std::string n = "global@" + std::to_string(inst);
        uint32_t ent = (uint32_t)D->inst[inst].ent & ~(uint32_t)(EMIT | RESULT | PICK);
        if (ent < D->cnt[C_ENT]) {
            const Ent& e = D->ent[ent];
            if (e.name && e.name < D->ntok) n = ntext(e.name) + "@" + std::to_string(inst);
        }
        return intern_symbol(SYM_DATA, "D:" + std::to_string(inst), n, inst);
    }
    uint32_t sym_string(uint32_t node, const std::string& bytes) {
        return intern_symbol(SYM_STRING, "S:" + std::to_string(node), ".str_" + std::to_string(node), node, bytes);
    }
    uint32_t sym_typeinfo(uint32_t t) {
        std::string k = "T:" + std::to_string(t);
        return intern_symbol(SYM_DATA, k, "typeinfo@" + std::to_string(t), 0, "");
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
        std::string name = "d_" + std::to_string(inst) + "_" + std::to_string(d);
        return intern_symbol(SYM_FUNC, k, name, inst);
    }
    uint32_t sym_library(uint32_t rt_index) {
        static const char* const names[] = {
            "malloc", "free", "memcpy", "memset", "strlen", "gx_wcslen", "memcmp", "memchr",
            "gx_wmemchr", "gx_wmemcmp", "gx_inf", "gx_inff", "gx_nan", "gx_nanf", "gx_nans", "gx_nansf",
            "atexit"
        };
        if (rt_index >= sizeof(names) / sizeof(names[0])) return UINT32_MAX;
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
            std::string bytes = decode_string_tokens(x.a, x.b);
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
        if (is_float(t) || is_class(t) || is_arr(t) || ty(nocv(t)).k == K_LREF || ty(nocv(t)).k == K_RREF) {
            if (is_float(t)) return load_scalar_from(f, t, RAX, 0);
            return true; // class/array/reference value is its address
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
            std::string bytes = decode_string_tokens(x.a, x.b);
            uint32_t sid = sym_string(n, bytes);
            emit(f, IR_LEA_RIP_RELOC, RAX, REL_SYM, sid, 0);
            ok = true;
            break;
        }
        case X_LOCAL: {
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
            const Inst& gi = D->inst[x.a];
            if (gi.params == 1 && gi.root && nd(gi.root).op == X_INT && x.t && !is_float(x.t) && !is_class(x.t) && !is_arr(x.t)) {
                const Node& k = nd(gi.root);
                emit_mov_ri64(f, RAX, (uint64_t)k.a | ((uint64_t)k.b << 32));
                normalize(f, x.t);
                ok = true;
                break;
            }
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
        case X_VTABLE:
            emit(f, IR_LEA_RIP_RELOC, RAX, REL_SYM, sym_data(x.a), 0);
            ok = true;
            break;
        case X_VPTR:
            ok = lower_addr(f, x.a);
            if (ok) ok = load_scalar_from(f, K_PTR, RAX, 0);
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
        bool cmp = (op == P2('=', '=') || op == P2('!', '=') || op == '<' || op == '>' ||
                    op == P2('<', '=') || op == P2('>', '='));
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
            call_sym = sym_func(nd(x.a).a); direct = true;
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
            if (is_class(rt) && by_ptr(rt))
                return gap(f, "class-return", "unexpected class-by-pointer call result in value context");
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
                if (!at && nd(nd(q).a).op == X_FN) at = K_PTR;
            }
            if (!at && nd(q).op == X_FN) at = K_PTR;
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
                if (arg_large[i]) {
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
            if (is_class(rt) && by_ptr(rt)) return gap(f, "class-return", "unexpected class-by-pointer call result in value context");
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
            symbols_[gid].size = 1; symbols_[gid].align = 1; symbols_[gid].flags = 1;
            uint32_t skip = new_label(f);
            emit(f, IR_LEA_RIP_RELOC, RAX, REL_SYM, gid, 0);
            emit(f, IR_MOVZX_RM8, RAX, RAX, 0, 0);
            emit_test_rr64(f, RAX, RAX);
            emit_jcc(f, CC_NE, skip);
            emit(f, IR_LEA_RIP_RELOC, RAX, REL_SYM, gid, 0);
            emit_mov_ri64(f, RCX, 1);
            emit(f, IR_MOV_MR8, RAX, RCX, 0, 0);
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
                emit_mov_rr64(f, RCX, RAX);
                uint32_t at_exit = sym_library(16);
                emit(f, IR_CALL_SYM, 0, 0, at_exit, CALL_ARGS | 1u);
            }
            bind_label(f, skip);
            ok = true;
            break;
        }
        case S_GOTO:
        case S_LABEL:
            ok = gap_node(f, "unsupported statement", n);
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
                if (!f.ret_class_sret_trivial)
                    return gap(f, "S_RET", "value returned from hidden-pointer class return");
                int64_t sz = 0;
                if (!size_of(f, rt, sz)) return false;
                if (!lower_value(f, x.a)) return false;
                emit_mov_rr64(f, RDX, RAX); // source object address
                emit_mov_rm(f, RCX, RBP, f.retv_off); // hidden return pointer
                if (!emit_memcpy_const(f, RCX, RDX, sz)) return false;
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
            if (!f.ret_void && !f.ret_byptr && !f.ret_class_small && !f.is_main)
                return gap(f, "S_RET", "non-void return without a value");
            if (f.is_main && !f.ret_byptr) emit_mov_ri64(f, RAX, 0);
        }
        if (f.has_retv) emit_mov_rm(f, RAX, RBP, f.retv_off);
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
            if (by_ptr(ret)) {
                f.ret_byptr = true; f.ret_void = true; f.ret_kind = RET_VOID;
            } else if (trivial(ret, 0) && trivial(ret, F_DTOR)) {
                int64_t sz = 0;
                bool sb = bad; bad = false; u32 al = 1; u32 z = sizeof_type(ret, 1, al); bool failed = bad != 0; bad = sb;
                if (failed) return gap(f, "ret-type", "could not size class return type");
                sz = z;
                if (sz == 1 || sz == 2 || sz == 4 || sz == 8) {
                    f.ret_class_small = true; f.ret_void = false; f.ret_kind = RET_INT;
                } else if (sz > 8) {
                    f.ret_byptr = true; f.ret_class_sret_trivial = true; f.ret_void = true; f.ret_kind = RET_VOID;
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
                if (I.cls && !(e.flags & (F_STATIC | F_FRIEND))) self_cls = I.cls;
            }
        }
        if (!determine_self(f, self_cls)) return false;

        // Pre-allocate all locals / detect unsupported storage.
        for (u32 l = I.vars; l; l = nd(l).e) {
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
        }
        // Hidden class-return pointer is the first node of I.params when by_ptr(ret).
        u32 params = I.params;
        if (f.ret_byptr && !f.ret_class_sret_trivial) {
            if (!params) return gap(f, "ret-type", "hidden class-return parameter missing");
            u32 lid = nd(params).a;
            auto it = f.local_off.find(lid);
            if (it == f.local_off.end()) return gap(f, "ret-type", "hidden class-return local has no slot");
            f.has_retv = true; f.retv_local = lid; f.retv_off = it->second;
            params = nd(params).next;
        } else if (f.ret_class_sret_trivial) {
            f.low += 8;
            f.retv_off = -f.low;
            f.has_retv = true;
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
                int64_t src = 16 + 8 * (pos - 4);
                emit(f, IR_MOV_RM64, RAX, RBP, (uint64_t)src, 0);
                emit(f, IR_MOV_MR64, RBP, RAX, (uint64_t)slot_off, 0);
            }
            (void)slot_index; (void)lid;
            return true;
        };
        if (f.has_retv) {
            emit(f, IR_MOV_MR64, RBP, GP_ARG[pos], (uint64_t)f.retv_off, 0);
            pos++;
        }
        if (f.has_self) {
            if (pos < 4) {
                emit(f, IR_MOV_MR64, RBP, GP_ARG[pos], (uint64_t)f.self_off, 0);
            } else {
                emit(f, IR_MOV_RM64, RAX, RBP, (uint64_t)(16 + 8 * (pos - 4)), 0);
                emit(f, IR_MOV_MR64, RBP, RAX, (uint64_t)f.self_off, 0);
            }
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
                    int64_t src = 16 + 8 * (pos - 4);
                    emit(f, IR_MOV_RM64, RAX, RBP, (uint64_t)src, 0);
                    emit(f, IR_MOV_MR64, RBP, RAX, (uint64_t)slot_off, 0);
                }
                pos++;
                continue;
            }
            if (!store_incoming_gp(pos, lid, slot_off, small_class, csz)) return false;
            pos++;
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
            } else if (disp >= 16 && disp <= 16 + STACK_ARG_BYTES) {
                // incoming stack arguments live above the return address and saved RBP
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
    uint32_t ni = D->cnt[C_INST];
    for (uint32_t id = 1; id < ni; id++) {
        const Inst& I = D->inst[id];
        if (I.status != I_DONE || !I.root) continue;
        bool is_func = false;
        if (I.args >= Sema::SPECIAL) {
            uint32_t k = (I.args - Sema::SPECIAL) & 15;
            is_func = (k != Sema::SP_VTABLE);
        } else {
            if ((u32)I.ent & (u32)EMIT) {
                is_func = false; // global variable initializer, not a function body
            } else {
                u32 ent = (u32)I.ent & ~(u32)(EMIT | RESULT | PICK);
                if (ent < D->cnt[C_ENT] && D->ent[ent].kind == E_FUNC && I.root) is_func = true;
            }
        }
        if (!is_func) continue;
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
        tr.name = symbols_[(size_t)pt.sym].name;
        tr.synthetic = true;
        tr.sym = pt.sym;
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
    bundle_u32(o, 1u);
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
        bundle_u32(o, 0u);
        o.append(s.name);
        o.append(s.bytes);
    }
    for (const FnReport& f : r.functions) {
        if (!(f.lowered && f.valid)) continue;
        bundle_u32(o, f.sym);
        bundle_u32(o, (f.synthetic ? 1u : 0u));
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
