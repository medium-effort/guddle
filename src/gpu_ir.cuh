#pragma once
#include "common.cuh"
#include "gpu_x86_enc.cuh"

// ============================================================
// Architecture D: Compact Typed Micro-Op IR (16 bytes/op)
// + GPU Peephole Optimizer, Compare-Branch Fusion, & Callee-Saved RegAlloc
// + Parallel x86-64 Lowering Kernel
// ============================================================

enum IrOpcode : uint8_t {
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
    IR_DIV_CONST,    // division by a constant, see emit_div_const()
    IR_NEG64, IR_NOT64, IR_NEG32, IR_NOT32,
    IR_SHL_CL64, IR_SHR_CL64, IR_SAR_CL64,
    IR_SHL_CL32, IR_SHR_CL32, IR_SAR_CL32,
    IR_SHL_I64,  IR_SHR_I64,  IR_SAR_I64,
    IR_SHL_I32,  IR_SHR_I32,  IR_SAR_I32,
    IR_ROR_I32,  IR_ROR_I64,
    IR_SETCC,
    IR_JMP,          // target_ir_idx in imm
    IR_JCC,          // r1 = cc, target_ir_idx in imm
    IR_JMP_TABLE,    // jump to entry number r1 of the table that follows; r2 is changed too
    IR_TABLE_ENTRY,  // one entry: target_ir_idx in imm, number in aux
    IR_CALL_SYM,     // imm = sym_id, aux = argument registers (CALL_ARGS)
    IR_CALL_R64,     // r1 = reg, aux as above
    IR_REP_MOVSB,
    IR_REP_STOSB,
    IR_BSWAP32, IR_BSWAP64, IR_BSR32, IR_BSR64, IR_BSF32, IR_BSF64, IR_POPCNT32, IR_POPCNT64,
    // SSE2 scalar FP
    IR_MOVSD_RR, IR_MOVSS_RR,
    IR_MOVSD_XM, IR_MOVSD_MX, IR_MOVSS_XM, IR_MOVSS_MX,
    IR_MOVUPS_XM, IR_MOVUPS_MX, // 16 bytes
    IR_MOVQ_XR,  IR_MOVQ_RX,  IR_MOVD_XR,  IR_MOVD_RX,
    IR_ADDSD, IR_SUBSD, IR_MULSD, IR_DIVSD,
    IR_ADDSS, IR_SUBSS, IR_MULSS, IR_DIVSS,
    IR_UCOMISD, IR_UCOMISS, IR_PXOR_XX,
    IR_CVTSS2SD, IR_CVTSD2SS,
    IR_CVTSI2SD64, IR_CVTSI2SS64, IR_CVTTSD2SI64, IR_CVTTSS2SI64,
    // Frame placeholder (patched with aligned frame size!)
    IR_PROLOGUE_SUB_RSP,
    // Inline assembly & symbolic C labels for asm goto
    IR_ASM_BARRIER,
    IR_INLINE_ASM,   // imm = ((uint64_t)len << 32) | off in env.asm_text
    IR_CLABEL,       // imm = ((uint64_t)len << 32) | off in ts.d_src
    IR_RAW_BYTES     // r1 = len (1..8), imm = packed LE machine bytes (Tier-1 GPU inline asm!)
};

// aux of a call: the argument registers it reads. Bits 0-3: RCX, RDX, R8, R9; bits 4-7: XMM0-3. 0 = unknown.
constexpr uint32_t CALL_ARGS = 0x80000000u;
// aux of a stack slot access: the slot holds a call argument, written once and read once.
constexpr uint32_t ARG_TEMP = 0x40000000u;

struct alignas(16) IrOp {
    uint8_t  op;
    uint8_t  r1;      // dst / base / cc / tkind
    uint8_t  r2;      // src / aux
    uint8_t  flags;   // bit 0 = is_branch_target
    uint32_t aux;     // addend, index register of a memory operand (MEM_INDEX) or another secondary field
    uint64_t imm;     // imm64, disp32, target IR idx, or sym_id
};

// ============================================================
// X64IrRec: Drop-in IR Recorder matching X64Asm's API for Kernel D1
// ============================================================
struct X64IrRec {
    IrOp*    ops;
    uint32_t pos;        // current IR instruction count
    uint32_t cap;
    uint32_t num_relocs; // unused in IR stage (relocs emitted in Kernel D3!)
    bool     overflow;
    uint8_t  next_seg;   // 0=none, 1=%gs:, 2=%fs: (applied to next emitted IrOp!)
    // Where the parser is. Only set for functions with FJ_VOLATILE_PARTS, see volatile_flag().
    const TokenStreamSoA* const* words;
    const uint32_t* word;

    __device__ __forceinline__ void set_next_seg(uint8_t seg) { next_seg = seg; }

    __device__ __noinline__ uint8_t volatile_flag(uint8_t op, uint8_t r1, uint8_t r2) const;
    __device__ __forceinline__ uint32_t emit_ir(uint8_t op, uint8_t r1 = 0, uint8_t r2 = 0, uint64_t imm = 0, uint32_t aux = 0) {
        uint32_t idx = pos;
        uint8_t fl = (uint8_t)((next_seg & 3u) << 4);
        next_seg = 0;
        if (words && !fl) fl = volatile_flag(op, r1, r2);
        if (pos < cap) {
            uint64_t lo = (uint64_t)op | ((uint64_t)r1 << 8) | ((uint64_t)r2 << 16) |
                          ((uint64_t)fl << 24) | ((uint64_t)aux << 32);
            reinterpret_cast<ulonglong2*>(ops)[pos] = make_ulonglong2(lo, imm);
        } else {
            overflow = true;
        }
        pos++;
        return idx;
    }

    // Special raw-byte hooks used only by prologue `sub rsp, imm32` in compile_function():
    __device__ __forceinline__ void emit8(uint8_t) {}
    __device__ __forceinline__ void rex(bool, uint8_t, uint8_t, uint8_t) {}
    __device__ __forceinline__ void modrm(uint8_t, uint8_t, uint8_t) {}
    __device__ __forceinline__ void emit32(uint32_t imm) { emit_ir(IR_PROLOGUE_SUB_RSP, RSP, 0, imm); }
    __device__ __forceinline__ void patch32(uint32_t at, uint32_t v) {
        if (at < cap) ops[at].imm = v;
    }
    __device__ __forceinline__ bool try_get_single_imm(uint32_t start_pos, int64_t& out_val) const {
        if (!overflow && pos == start_pos + 1u && start_pos < cap) {
            const IrOp& o = ops[start_pos];
            if ((o.op == IR_MOV_RI64 || o.op == IR_MOV_RI32) && o.r1 == RAX) {
                out_val = (int64_t)o.imm;
                return true;
            }
        }
        return false;
    }
    __device__ __forceinline__ bool try_pop_rax_load(uint32_t start_pos) {
        if (!overflow && pos > start_pos && pos <= cap) {
            const IrOp& o = ops[pos - 1u];
            if (((o.op == IR_MOV_RM64 || o.op == IR_MOV_RM32 || o.op == IR_MOVSXD_RM ||
                  o.op == IR_MOVSX_RM8 || o.op == IR_MOVZX_RM8 || o.op == IR_MOVSX_RM16 || o.op == IR_MOVZX_RM16) &&
                 o.r1 == RAX && o.r2 == RAX && o.imm == 0) ||
                ((o.op == IR_MOVSD_XM || o.op == IR_MOVSS_XM) &&
                 o.r1 == XMM0 && o.r2 == RAX && o.imm == 0)) {
                pos--;
                return true;
            }
        }
        return false;
    }

    __device__ __forceinline__ void nop()   { emit_ir(IR_NOP); }
    __device__ __forceinline__ void ud2()   { emit_ir(IR_UD2); }
    __device__ __forceinline__ void asm_barrier() { emit_ir(IR_ASM_BARRIER); }
    __device__ __forceinline__ void inline_asm(uint32_t off, uint32_t len) {
        emit_ir(IR_INLINE_ASM, 0, 0, ((uint64_t)len << 32) | (uint64_t)off);
    }
    __device__ __forceinline__ void clabel(uint32_t off, uint32_t len, uint32_t inline_id = 0) {
        emit_ir(IR_CLABEL, 0, 0, ((uint64_t)len << 32) | (uint64_t)off, inline_id);
    }
    __device__ __forceinline__ void ret()   { emit_ir(IR_RET); }
    __device__ __forceinline__ void leave() { emit_ir(IR_LEAVE); }
    __device__ __forceinline__ void push(uint8_t r) { emit_ir(IR_PUSH, r); }
    __device__ __forceinline__ void pop(uint8_t r)  { emit_ir(IR_POP, r); }

    __device__ __forceinline__ void mov_rr64(uint8_t d, uint8_t s) { emit_ir(IR_MOV_RR64, d, s); }
    __device__ __forceinline__ void mov_rr32(uint8_t d, uint8_t s) { emit_ir(IR_MOV_RR32, d, s); }
    __device__ __forceinline__ void mov_ri64(uint8_t d, uint64_t imm) { emit_ir(IR_MOV_RI64, d, 0, imm); }
    __device__ __forceinline__ void mov_ri32(uint8_t d, uint32_t imm) { emit_ir(IR_MOV_RI32, d, 0, imm); }

    __device__ __forceinline__ void mov_rm64(uint8_t d, uint8_t b, int32_t disp)   { emit_ir(IR_MOV_RM64, d, b, (uint64_t)(int64_t)disp); }
    __device__ __forceinline__ void mov_rm32(uint8_t d, uint8_t b, int32_t disp)   { emit_ir(IR_MOV_RM32, d, b, (uint64_t)(int64_t)disp); }
    __device__ __forceinline__ void movsxd_rm(uint8_t d, uint8_t b, int32_t disp)  { emit_ir(IR_MOVSXD_RM, d, b, (uint64_t)(int64_t)disp); }
    __device__ __forceinline__ void movsx_rm8(uint8_t d, uint8_t b, int32_t disp)  { emit_ir(IR_MOVSX_RM8, d, b, (uint64_t)(int64_t)disp); }
    __device__ __forceinline__ void movzx_rm8(uint8_t d, uint8_t b, int32_t disp)  { emit_ir(IR_MOVZX_RM8, d, b, (uint64_t)(int64_t)disp); }
    __device__ __forceinline__ void movsx_rm16(uint8_t d, uint8_t b, int32_t disp) { emit_ir(IR_MOVSX_RM16, d, b, (uint64_t)(int64_t)disp); }
    __device__ __forceinline__ void movzx_rm16(uint8_t d, uint8_t b, int32_t disp) { emit_ir(IR_MOVZX_RM16, d, b, (uint64_t)(int64_t)disp); }

    __device__ __forceinline__ void mov_mr64(uint8_t b, int32_t disp, uint8_t s) { emit_ir(IR_MOV_MR64, b, s, (uint64_t)(int64_t)disp); }
    __device__ __forceinline__ void mov_mr32(uint8_t b, int32_t disp, uint8_t s) { emit_ir(IR_MOV_MR32, b, s, (uint64_t)(int64_t)disp); }
    __device__ __forceinline__ void mov_mr16(uint8_t b, int32_t disp, uint8_t s) { emit_ir(IR_MOV_MR16, b, s, (uint64_t)(int64_t)disp); }
    __device__ __forceinline__ void mov_mr8(uint8_t b, int32_t disp, uint8_t s)  { emit_ir(IR_MOV_MR8,  b, s, (uint64_t)(int64_t)disp); }

    __device__ __forceinline__ void movsx_rr8(uint8_t d, uint8_t s)  { emit_ir(IR_MOVSX_RR8, d, s); }
    __device__ __forceinline__ void movzx_rr8(uint8_t d, uint8_t s)  { emit_ir(IR_MOVZX_RR8, d, s); }
    __device__ __forceinline__ void movsx_rr16(uint8_t d, uint8_t s) { emit_ir(IR_MOVSX_RR16, d, s); }
    __device__ __forceinline__ void movzx_rr16(uint8_t d, uint8_t s) { emit_ir(IR_MOVZX_RR16, d, s); }
    __device__ __forceinline__ void movsxd_rr(uint8_t d, uint8_t s)  { emit_ir(IR_MOVSXD_RR, d, s); }

    __device__ __forceinline__ void lea(uint8_t d, uint8_t b, int32_t disp, uint32_t obj_sz = 0) { emit_ir(IR_LEA, d, b, (uint64_t)(int64_t)disp, obj_sz); }
    __device__ __forceinline__ void lea_rip_reloc(uint8_t d, uint32_t tid, int32_t addend, uint8_t tkind) {
        emit_ir(IR_LEA_RIP_RELOC, d, tkind, tid, (uint32_t)addend);
    }
    __device__ __forceinline__ void mov_rip_got(uint8_t d, uint32_t sym_id) { emit_ir(IR_MOV_RIP_GOT, d, 0, sym_id); }
    __device__ __forceinline__ void mov_sym_32s(uint8_t d, uint32_t sym_id) { emit_ir(IR_MOV_SYM_32S, d, 0, sym_id); }

    __device__ __forceinline__ void add_rr64(uint8_t d, uint8_t s)  { emit_ir(IR_ADD_RR64, d, s); }
    __device__ __forceinline__ void sub_rr64(uint8_t d, uint8_t s)  { emit_ir(IR_SUB_RR64, d, s); }
    __device__ __forceinline__ void and_rr64(uint8_t d, uint8_t s)  { emit_ir(IR_AND_RR64, d, s); }
    __device__ __forceinline__ void or_rr64(uint8_t d, uint8_t s)   { emit_ir(IR_OR_RR64, d, s); }
    __device__ __forceinline__ void xor_rr64(uint8_t d, uint8_t s)  { emit_ir(IR_XOR_RR64, d, s); }
    __device__ __forceinline__ void cmp_rr64(uint8_t d, uint8_t s)  { emit_ir(IR_CMP_RR64, d, s); }
    __device__ __forceinline__ void test_rr64(uint8_t d, uint8_t s) { emit_ir(IR_TEST_RR64, d, s); }

    __device__ __forceinline__ void add_rr32(uint8_t d, uint8_t s)  { emit_ir(IR_ADD_RR32, d, s); }
    __device__ __forceinline__ void sub_rr32(uint8_t d, uint8_t s)  { emit_ir(IR_SUB_RR32, d, s); }
    __device__ __forceinline__ void and_rr32(uint8_t d, uint8_t s)  { emit_ir(IR_AND_RR32, d, s); }
    __device__ __forceinline__ void or_rr32(uint8_t d, uint8_t s)   { emit_ir(IR_OR_RR32, d, s); }
    __device__ __forceinline__ void xor_rr32(uint8_t d, uint8_t s)  { emit_ir(IR_XOR_RR32, d, s); }
    __device__ __forceinline__ void cmp_rr32(uint8_t d, uint8_t s)  { emit_ir(IR_CMP_RR32, d, s); }
    __device__ __forceinline__ void test_rr32(uint8_t d, uint8_t s) { emit_ir(IR_TEST_RR32, d, s); }

    __device__ __forceinline__ void add_ri64(uint8_t d, int32_t imm) { emit_ir(IR_ADD_RI64, d, 0, (uint64_t)(int64_t)imm); }
    __device__ __forceinline__ void or_ri64(uint8_t d, int32_t imm)  { emit_ir(IR_OR_RI64,  d, 0, (uint64_t)(int64_t)imm); }
    __device__ __forceinline__ void and_ri64(uint8_t d, int32_t imm) { emit_ir(IR_AND_RI64, d, 0, (uint64_t)(int64_t)imm); }
    __device__ __forceinline__ void sub_ri64(uint8_t d, int32_t imm) { emit_ir(IR_SUB_RI64, d, 0, (uint64_t)(int64_t)imm); }
    __device__ __forceinline__ void xor_ri64(uint8_t d, int32_t imm) { emit_ir(IR_XOR_RI64, d, 0, (uint64_t)(int64_t)imm); }
    __device__ __forceinline__ void cmp_ri64(uint8_t d, int32_t imm) { emit_ir(IR_CMP_RI64, d, 0, (uint64_t)(int64_t)imm); }
    __device__ __forceinline__ void add_ri32(uint8_t d, int32_t imm) { emit_ir(IR_ADD_RI32, d, 0, (uint64_t)(int64_t)imm); }
    __device__ __forceinline__ void or_ri32(uint8_t d, int32_t imm)  { emit_ir(IR_OR_RI32,  d, 0, (uint64_t)(int64_t)imm); }
    __device__ __forceinline__ void and_ri32(uint8_t d, int32_t imm) { emit_ir(IR_AND_RI32, d, 0, (uint64_t)(int64_t)imm); }
    __device__ __forceinline__ void sub_ri32(uint8_t d, int32_t imm) { emit_ir(IR_SUB_RI32, d, 0, (uint64_t)(int64_t)imm); }
    __device__ __forceinline__ void xor_ri32(uint8_t d, int32_t imm) { emit_ir(IR_XOR_RI32, d, 0, (uint64_t)(int64_t)imm); }
    __device__ __forceinline__ void cmp_ri32(uint8_t d, int32_t imm) { emit_ir(IR_CMP_RI32, d, 0, (uint64_t)(int64_t)imm); }

    __device__ __forceinline__ void imul_rr64(uint8_t d, uint8_t s) { emit_ir(IR_IMUL_RR64, d, s); }
    __device__ __forceinline__ void imul_rr32(uint8_t d, uint8_t s) { emit_ir(IR_IMUL_RR32, d, s); }
    __device__ __forceinline__ void imul_rri64(uint8_t d, uint8_t s, int32_t imm) { emit_ir(IR_IMUL_RRI64, d, s, (uint64_t)(int64_t)imm); }

    __device__ __forceinline__ void cqo() { emit_ir(IR_CQO); }
    __device__ __forceinline__ void cdq() { emit_ir(IR_CDQ); }
    __device__ __forceinline__ void idiv64(uint8_t r) { emit_ir(IR_IDIV64, r); }
    __device__ __forceinline__ void div64(uint8_t r)  { emit_ir(IR_DIV64, r); }
    __device__ __forceinline__ void mul64(uint8_t r)  { emit_ir(IR_MUL64, r); }
    __device__ __forceinline__ void idiv32(uint8_t r) { emit_ir(IR_IDIV32, r); }
    __device__ __forceinline__ void div32(uint8_t r)  { emit_ir(IR_DIV32, r); }
    __device__ __forceinline__ void neg64(uint8_t r)  { emit_ir(IR_NEG64, r); }
    __device__ __forceinline__ void not64(uint8_t r)  { emit_ir(IR_NOT64, r); }
    __device__ __forceinline__ void neg32(uint8_t r)  { emit_ir(IR_NEG32, r); }
    __device__ __forceinline__ void not32(uint8_t r)  { emit_ir(IR_NOT32, r); }

    __device__ __forceinline__ void shl_cl64(uint8_t d) { emit_ir(IR_SHL_CL64, d); }
    __device__ __forceinline__ void shr_cl64(uint8_t d) { emit_ir(IR_SHR_CL64, d); }
    __device__ __forceinline__ void sar_cl64(uint8_t d) { emit_ir(IR_SAR_CL64, d); }
    __device__ __forceinline__ void shl_cl32(uint8_t d) { emit_ir(IR_SHL_CL32, d); }
    __device__ __forceinline__ void shr_cl32(uint8_t d) { emit_ir(IR_SHR_CL32, d); }
    __device__ __forceinline__ void sar_cl32(uint8_t d) { emit_ir(IR_SAR_CL32, d); }
    __device__ __forceinline__ void shl_i64(uint8_t d, uint8_t i) { emit_ir(IR_SHL_I64, d, i); }
    __device__ __forceinline__ void shr_i64(uint8_t d, uint8_t i) { emit_ir(IR_SHR_I64, d, i); }
    __device__ __forceinline__ void sar_i64(uint8_t d, uint8_t i) { emit_ir(IR_SAR_I64, d, i); }

    __device__ __forceinline__ void setcc(uint8_t cc, uint8_t d) { emit_ir(IR_SETCC, cc, d); }
    __device__ __forceinline__ uint32_t jmp_rel32(int32_t = 0) { return emit_ir(IR_JMP, 0, 0, UINT32_MAX); }
    __device__ __forceinline__ uint32_t jcc_rel32(uint8_t cc, int32_t = 0) { return emit_ir(IR_JCC, cc, 0, UINT32_MAX); }
    __device__ __forceinline__ void patch_branch(uint32_t br_idx, uint32_t target_ir_idx) {
        if (br_idx < cap) ops[br_idx].imm = target_ir_idx;
    }
    __device__ __forceinline__ void call_sym(uint32_t sym_id, uint32_t args = 0) { emit_ir(IR_CALL_SYM, 0, 0, sym_id, args); }
    __device__ __forceinline__ void call_r64(uint8_t r, uint32_t args = 0) { emit_ir(IR_CALL_R64, r, 0, 0, args); }
    // Marks the stack slot access just emitted as a call argument.
    __device__ __forceinline__ void mark_arg_temp() { if (pos > 0 && pos <= cap) ops[pos - 1u].aux = ARG_TEMP; }
    __device__ __forceinline__ void rep_movsb() { emit_ir(IR_REP_MOVSB); }
    __device__ __forceinline__ void rep_stosb() { emit_ir(IR_REP_STOSB); }

    __device__ __forceinline__ void bswap32(uint8_t r) { emit_ir(IR_BSWAP32, r); }
    __device__ __forceinline__ void bswap64(uint8_t r) { emit_ir(IR_BSWAP64, r); }
    __device__ __forceinline__ void bsr32(uint8_t d, uint8_t s) { emit_ir(IR_BSR32, d, s); }
    __device__ __forceinline__ void bsr64(uint8_t d, uint8_t s) { emit_ir(IR_BSR64, d, s); }
    __device__ __forceinline__ void bsf32(uint8_t d, uint8_t s) { emit_ir(IR_BSF32, d, s); }
    __device__ __forceinline__ void bsf64(uint8_t d, uint8_t s) { emit_ir(IR_BSF64, d, s); }
    __device__ __forceinline__ void popcnt32(uint8_t d, uint8_t s) { emit_ir(IR_POPCNT32, d, s); }
    __device__ __forceinline__ void popcnt64(uint8_t d, uint8_t s) { emit_ir(IR_POPCNT64, d, s); }

    __device__ __forceinline__ void movsd_rr(uint8_t d, uint8_t s) { emit_ir(IR_MOVSD_RR, d, s); }
    __device__ __forceinline__ void movss_rr(uint8_t d, uint8_t s) { emit_ir(IR_MOVSS_RR, d, s); }
    __device__ __forceinline__ void movsd_xm(uint8_t d, uint8_t b, int32_t disp) { emit_ir(IR_MOVSD_XM, d, b, (uint64_t)(int64_t)disp); }
    __device__ __forceinline__ void movsd_mx(uint8_t b, int32_t disp, uint8_t s) { emit_ir(IR_MOVSD_MX, b, s, (uint64_t)(int64_t)disp); }
    __device__ __forceinline__ void movss_xm(uint8_t d, uint8_t b, int32_t disp) { emit_ir(IR_MOVSS_XM, d, b, (uint64_t)(int64_t)disp); }
    __device__ __forceinline__ void movss_mx(uint8_t b, int32_t disp, uint8_t s) { emit_ir(IR_MOVSS_MX, b, s, (uint64_t)(int64_t)disp); }
    __device__ __forceinline__ void movups_xm(uint8_t d, uint8_t b, int32_t disp) { emit_ir(IR_MOVUPS_XM, d, b, (uint64_t)(int64_t)disp); }
    __device__ __forceinline__ void movups_mx(uint8_t b, int32_t disp, uint8_t s) { emit_ir(IR_MOVUPS_MX, b, s, (uint64_t)(int64_t)disp); }
    __device__ __forceinline__ void movq_xr(uint8_t d, uint8_t s) { emit_ir(IR_MOVQ_XR, d, s); }
    __device__ __forceinline__ void movq_rx(uint8_t d, uint8_t s) { emit_ir(IR_MOVQ_RX, d, s); }
    __device__ __forceinline__ void movd_xr(uint8_t d, uint8_t s) { emit_ir(IR_MOVD_XR, d, s); }
    __device__ __forceinline__ void movd_rx(uint8_t d, uint8_t s) { emit_ir(IR_MOVD_RX, d, s); }
    __device__ __forceinline__ void addsd(uint8_t d, uint8_t s) { emit_ir(IR_ADDSD, d, s); }
    __device__ __forceinline__ void subsd(uint8_t d, uint8_t s) { emit_ir(IR_SUBSD, d, s); }
    __device__ __forceinline__ void mulsd(uint8_t d, uint8_t s) { emit_ir(IR_MULSD, d, s); }
    __device__ __forceinline__ void divsd(uint8_t d, uint8_t s) { emit_ir(IR_DIVSD, d, s); }
    __device__ __forceinline__ void addss(uint8_t d, uint8_t s) { emit_ir(IR_ADDSS, d, s); }
    __device__ __forceinline__ void subss(uint8_t d, uint8_t s) { emit_ir(IR_SUBSS, d, s); }
    __device__ __forceinline__ void mulss(uint8_t d, uint8_t s) { emit_ir(IR_MULSS, d, s); }
    __device__ __forceinline__ void divss(uint8_t d, uint8_t s) { emit_ir(IR_DIVSS, d, s); }
    __device__ __forceinline__ void ucomisd(uint8_t d, uint8_t s) { emit_ir(IR_UCOMISD, d, s); }
    __device__ __forceinline__ void ucomiss(uint8_t d, uint8_t s) { emit_ir(IR_UCOMISS, d, s); }
    __device__ __forceinline__ void pxor_xx(uint8_t d, uint8_t s) { emit_ir(IR_PXOR_XX, d, s); }
    __device__ __forceinline__ void cvtss2sd(uint8_t d, uint8_t s) { emit_ir(IR_CVTSS2SD, d, s); }
    __device__ __forceinline__ void cvtsd2ss(uint8_t d, uint8_t s) { emit_ir(IR_CVTSD2SS, d, s); }
    __device__ __forceinline__ void cvtsi2sd64(uint8_t d, uint8_t s) { emit_ir(IR_CVTSI2SD64, d, s); }
    __device__ __forceinline__ void cvtsi2ss64(uint8_t d, uint8_t s) { emit_ir(IR_CVTSI2SS64, d, s); }
    __device__ __forceinline__ void cvttsd2si64(uint8_t d, uint8_t s) { emit_ir(IR_CVTTSD2SI64, d, s); }
    __device__ __forceinline__ void cvttss2si64(uint8_t d, uint8_t s) { emit_ir(IR_CVTTSS2SI64, d, s); }
    __device__ __forceinline__ void raw_bytes(const uint8_t* b, uint8_t n) {
        uint8_t p = 0;
        while (p < n) {
            uint8_t chunk = (n - p > 8) ? 8 : (n - p);
            uint64_t v = 0;
            for (uint8_t k = 0; k < chunk; k++) v |= ((uint64_t)b[p + k]) << (k * 8);
            emit_ir(IR_RAW_BYTES, chunk, 0, v);
            p += chunk;
        }
    }
};

// ============================================================
// Kernel D2: GPU Peephole Optimizer + Compare-Branch Fusion + Hot-Local Register Allocation!
// ============================================================
struct IrFuncMeta {
    uint32_t ir_off;
    uint32_t ir_len;
    uint8_t  used_callee_mask; // bit r = CALLEE_GPR[r]
    uint8_t  used_xmm;         // number of saved XMM registers, from XMM6
    int32_t  callee_save_base; // negative rbp offset where callee-saved regs are stored
};

// Operations with a memory operand, which may have an index register in aux
__host__ __device__ __forceinline__ constexpr bool ir_has_address(uint8_t op) {
    return (op >= IR_MOV_RM64 && op <= IR_MOV_MR8) || op == IR_LEA || (op >= IR_MOVSD_XM && op <= IR_MOVUPS_MX);
}

// Marks memory accesses that may be volatile as if they had a segment: no step of the optimizer touches those. The
// function's own variables never get the mark; a function where they may be volatile has FJ_VOLATILE.
constexpr uint8_t SEG_VOLATILE = 3u;
__device__ __noinline__ inline uint8_t X64IrRec::volatile_flag(uint8_t op, uint8_t r1, uint8_t r2) const {
    if (!ir_has_address(op) || op == IR_LEA) return 0;
    const bool store = (op >= IR_MOV_MR64 && op <= IR_MOV_MR8) || op == IR_MOVSD_MX || op == IR_MOVSS_MX || op == IR_MOVUPS_MX;
    const uint8_t base = store ? r1 : r2;
    if (base == RBP || base == RSP || *word >= (*words)->total_tokens) return 0;
    return ((*words)->d_flags[*word] & TF_VOLATILE) ? SEG_VOLATILE << 4 : 0;
}

// Operations whose machine code holds the distance to another operation
__host__ __device__ __forceinline__ constexpr bool ir_has_target(uint8_t op) {
    return op == IR_JMP || op == IR_JCC || op == IR_TABLE_ENTRY;
}
// Fills in that distance. `at` is where the operation's code starts, `target` where it leads.
__host__ __device__ inline void patch_target(const IrOp& o, X64Asm& a, uint32_t at, uint32_t target) {
    if (o.op == IR_TABLE_ENTRY) a.patch32(at, target - (at - 4u * o.aux)); // counted from the start of the table
    else a.patch_branch(at + (o.op == IR_JMP ? 1u : 2u), target);
}

// Variables of different blocks get their own places in the stack frame up to this size, so that each of them can
// move to a register. Above it, blocks share the space.
constexpr int32_t ROOMY_FRAME = 3072;

constexpr int NUM_CALLEE_GPR = 7, MAX_CALLEE_XMM = 10; // XMM6-XMM15
__host__ __device__ __forceinline__ constexpr uint8_t callee_gpr(int r) {
    return r == 0 ? RBX : r <= 4 ? (uint8_t)(R12 + r - 1) : r == 5 ? RSI : RDI;
}

// ============================================================
// Kernel D3: 32-Lane Warp-Cooperative x86-64 Machine Code Lowering!
// ============================================================
// Saves the registers that hold local variables, or restores them.
__host__ __device__ inline void emit_saved_registers(const IrFuncMeta& fm, X64Asm& a, bool save) {
    int32_t at = fm.callee_save_base;
    for (int r = 0; r < NUM_CALLEE_GPR; r++) {
        if (!(fm.used_callee_mask & (1u << r))) continue;
        if (save) a.mov_mr64(RBP, at, callee_gpr(r)); else a.mov_rm64(callee_gpr(r), RBP, at);
        at -= 8;
    }
    for (int x = 0; x < fm.used_xmm; x++) {
        if (save) a.movups_mx(RBP, at - 8, (uint8_t)(XMM6 + x)); else a.movups_xm((uint8_t)(XMM6 + x), RBP, at - 8);
        at -= 16;
    }
}

// Divides RAX by the constant d = aux & DIV_MAX without a division. Quotient in RAX, or remainder in RDX (r2 & 128).
// The other one of these, and r1, are changed too. r2 & 63 is a shift. imm is the factor, 0 for powers of two.
constexpr uint32_t DIV_WIDE = 1u << 31, DIV_SIGNED = 1u << 30, DIV_MAX = DIV_SIGNED - 1u;
__host__ __device__ inline void emit_div_const(const IrOp& o, X64Asm& a) {
    const bool wide = (o.aux & DIV_WIDE) != 0, is_signed = (o.aux & DIV_SIGNED) != 0, rest = (o.r2 & 128u) != 0;
    const uint8_t t = o.r1, k = o.r2 & 63u;
    const int32_t d = (int32_t)(o.aux & DIV_MAX);
    if (o.imm == 0) {
        if (!is_signed) {
            if (rest) { a.and_ri32(RAX, d - 1); a.mov_rr32(RDX, RAX); }
            else if (wide) a.shr_i64(RAX, k); else a.shr_i32(RAX, k);
            return;
        }
        // Rounding is towards zero: negative numbers first get d - 1 added.
        if (wide) {
            a.mov_rr64(t, RAX); a.sar_i64(t, 63); a.shr_i64(t, (uint8_t)(64 - k)); a.add_rr64(RAX, t);
            if (rest) { a.and_ri64(RAX, d - 1); a.sub_rr64(RAX, t); a.mov_rr64(RDX, RAX); } else a.sar_i64(RAX, k);
        } else {
            a.mov_rr32(t, RAX); a.sar_i32(t, 31); a.shr_i32(t, (uint8_t)(32 - k)); a.add_rr32(RAX, t);
            if (rest) { a.and_ri32(RAX, d - 1); a.sub_rr32(RAX, t); a.mov_rr32(RDX, RAX); } else a.sar_i32(RAX, k);
        }
        return;
    }
    if (wide) {
        a.mov_rr64(t, RAX);
        a.mov_ri64(RDX, o.imm);
        a.rex(true, 0, 0, RDX); a.emit8(0xF7); a.modrm(3, is_signed ? 5 : 4, RDX); // RDX:RAX = RAX * RDX
        if (is_signed) { // the factor is imm - 2^64 for imul
            a.add_rr64(RDX, t);
            if (k) a.sar_i64(RDX, k);
            a.mov_rr64(RAX, t); a.shr_i64(RAX, 63); a.add_rr64(RAX, RDX);
        } else {         // the factor is imm + 2^64
            a.mov_rr64(RAX, t); a.sub_rr64(RAX, RDX); a.shr_i64(RAX, 1); a.add_rr64(RAX, RDX);
            if (k) a.shr_i64(RAX, k);
        }
    } else if (is_signed) {
        a.movsxd_rr(t, RAX);
        a.mov_ri64(RAX, o.imm); a.imul_rr64(RAX, t); a.sar_i64(RAX, k);
        a.mov_rr64(RDX, t); a.shr_i64(RDX, 63); a.add_rr32(RAX, RDX);
    } else {
        a.mov_rr32(t, RAX);
        a.mov_ri64(RAX, o.imm);
        a.rex(true, 0, 0, t); a.emit8(0xF7); a.modrm(3, 4, t); // RDX:RAX = RAX * t
        a.mov_rr32(RAX, RDX);
    }
    if (rest) {
        a.imul_rri64(RAX, RAX, d);
        if (wide) { a.sub_rr64(t, RAX); a.mov_rr64(RDX, t); } else { a.sub_rr32(t, RAX); a.mov_rr32(RDX, t); }
    }
}

__host__ __device__ __forceinline__ void emit_one_ir_op(const IrOp& o, const IrFuncMeta& fm, X64Asm& a) {
    switch (o.op) {
            case IR_NOP:
            case IR_ASM_BARRIER:
            case IR_INLINE_ASM:
            case IR_CLABEL: break;
            case IR_RAW_BYTES:
                for (uint8_t k = 0; k < o.r1; k++) a.emit8((uint8_t)(o.imm >> (k * 8)));
                break;
            case IR_UD2: a.ud2(); break;
            case IR_RET: a.ret(); break;
            case IR_LEAVE:
                emit_saved_registers(fm, a, false);
                a.leave();
                break;
            case IR_PROLOGUE_SUB_RSP:
                if (WIN64_ABI && o.imm >= 4096) {
                    // Windows grows the stack one guard page at a time, so touch every page in order.
                    static const uint8_t LOOP[19] = {
                        0x48, 0x81, 0xEC, 0x00, 0x10, 0x00, 0x00, // L: sub rsp, 4096
                        0x48, 0x85, 0x24, 0x24,                   //    test [rsp], rsp
                        0x4C, 0x39, 0xDC,                         //    cmp rsp, r11
                        0x77, 0xF0,                               //    ja L
                        0x4C, 0x89, 0xDC};                        //    mov rsp, r11
                    a.emit8(0x4C); a.emit8(0x8D); a.emit8(0x9C); a.emit8(0x24); // lea r11, [rsp - frame]
                    a.emit32((uint32_t)(-(int32_t)o.imm));
                    a.raw_bytes(LOOP, 19);
                } else if (o.imm != 0) {
                    a.rex(true, 0, 0, RSP); a.emit8(0x81); a.modrm(3, 5, RSP); a.emit32((uint32_t)o.imm);
                }
                emit_saved_registers(fm, a, true);
                break;
            case IR_PUSH: a.push(o.r1); break;
            case IR_POP:  a.pop(o.r1); break;
            case IR_MOV_RR64: a.mov_rr64(o.r1, o.r2); break;
            case IR_MOV_RR32: a.mov_rr32(o.r1, o.r2); break;
            case IR_MOV_RI64: a.mov_ri64(o.r1, o.imm); break;
            case IR_MOV_RI32: a.mov_ri32(o.r1, (uint32_t)o.imm); break;
            case IR_MOV_RM64:   { uint8_t sg = (o.flags >> 4) & 3u; if (sg) a.set_next_seg(sg); a.mov_rm64(o.r1, o.r2, (int32_t)(int64_t)o.imm, o.aux); break; }
            case IR_MOV_RM32:   { uint8_t sg = (o.flags >> 4) & 3u; if (sg) a.set_next_seg(sg); a.mov_rm32(o.r1, o.r2, (int32_t)(int64_t)o.imm, o.aux); break; }
            case IR_MOVSXD_RM:  { uint8_t sg = (o.flags >> 4) & 3u; if (sg) a.set_next_seg(sg); a.movsxd_rm(o.r1, o.r2, (int32_t)(int64_t)o.imm, o.aux); break; }
            case IR_MOVSX_RM8:  { uint8_t sg = (o.flags >> 4) & 3u; if (sg) a.set_next_seg(sg); a.movsx_rm8(o.r1, o.r2, (int32_t)(int64_t)o.imm, o.aux); break; }
            case IR_MOVZX_RM8:  { uint8_t sg = (o.flags >> 4) & 3u; if (sg) a.set_next_seg(sg); a.movzx_rm8(o.r1, o.r2, (int32_t)(int64_t)o.imm, o.aux); break; }
            case IR_MOVSX_RM16: { uint8_t sg = (o.flags >> 4) & 3u; if (sg) a.set_next_seg(sg); a.movsx_rm16(o.r1, o.r2, (int32_t)(int64_t)o.imm, o.aux); break; }
            case IR_MOVZX_RM16: { uint8_t sg = (o.flags >> 4) & 3u; if (sg) a.set_next_seg(sg); a.movzx_rm16(o.r1, o.r2, (int32_t)(int64_t)o.imm, o.aux); break; }
            case IR_MOV_MR64:   { uint8_t sg = (o.flags >> 4) & 3u; if (sg) a.set_next_seg(sg); a.mov_mr64(o.r1, (int32_t)(int64_t)o.imm, o.r2, o.aux); break; }
            case IR_MOV_MR32:   { uint8_t sg = (o.flags >> 4) & 3u; if (sg) a.set_next_seg(sg); a.mov_mr32(o.r1, (int32_t)(int64_t)o.imm, o.r2, o.aux); break; }
            case IR_MOV_MR16:   { uint8_t sg = (o.flags >> 4) & 3u; if (sg) a.set_next_seg(sg); a.mov_mr16(o.r1, (int32_t)(int64_t)o.imm, o.r2, o.aux); break; }
            case IR_MOV_MR8:    { uint8_t sg = (o.flags >> 4) & 3u; if (sg) a.set_next_seg(sg); a.mov_mr8(o.r1,  (int32_t)(int64_t)o.imm, o.r2, o.aux); break; }
            case IR_MOVSX_RR8:  a.movsx_rr8(o.r1, o.r2); break;
            case IR_MOVZX_RR8:  a.movzx_rr8(o.r1, o.r2); break;
            case IR_MOVSX_RR16: a.movsx_rr16(o.r1, o.r2); break;
            case IR_MOVZX_RR16: a.movzx_rr16(o.r1, o.r2); break;
            case IR_MOVSXD_RR:  a.movsxd_rr(o.r1, o.r2); break;
            case IR_LEA:        a.lea(o.r1, o.r2, (int32_t)(int64_t)o.imm, o.aux); break;
            case IR_LEA_RIP_RELOC: a.lea_rip_reloc(o.r1, (uint32_t)o.imm, (int32_t)o.aux, o.r2); break;
            case IR_MOV_RIP_GOT:   a.mov_rip_got(o.r1, (uint32_t)o.imm); break;
            case IR_MOV_SYM_32S:   a.mov_sym_32s(o.r1, (uint32_t)o.imm); break;
            case IR_ADD_RR64: a.add_rr64(o.r1, o.r2); break;
            case IR_SUB_RR64: a.sub_rr64(o.r1, o.r2); break;
            case IR_AND_RR64: a.and_rr64(o.r1, o.r2); break;
            case IR_OR_RR64:  a.or_rr64(o.r1, o.r2); break;
            case IR_XOR_RR64: a.xor_rr64(o.r1, o.r2); break;
            case IR_CMP_RR64: a.cmp_rr64(o.r1, o.r2); break;
            case IR_TEST_RR64: a.test_rr64(o.r1, o.r2); break;
            case IR_ADD_RR32: a.add_rr32(o.r1, o.r2); break;
            case IR_SUB_RR32: a.sub_rr32(o.r1, o.r2); break;
            case IR_AND_RR32: a.and_rr32(o.r1, o.r2); break;
            case IR_OR_RR32:  a.or_rr32(o.r1, o.r2); break;
            case IR_XOR_RR32: a.xor_rr32(o.r1, o.r2); break;
            case IR_CMP_RR32: a.cmp_rr32(o.r1, o.r2); break;
            case IR_TEST_RR32: a.test_rr32(o.r1, o.r2); break;
            case IR_ADD_RI64: a.add_ri64(o.r1, (int32_t)(int64_t)o.imm); break;
            case IR_OR_RI64:  a.or_ri64(o.r1,  (int32_t)(int64_t)o.imm); break;
            case IR_AND_RI64: a.and_ri64(o.r1, (int32_t)(int64_t)o.imm); break;
            case IR_SUB_RI64: a.sub_ri64(o.r1, (int32_t)(int64_t)o.imm); break;
            case IR_XOR_RI64: a.xor_ri64(o.r1, (int32_t)(int64_t)o.imm); break;
            case IR_CMP_RI64: a.cmp_ri64(o.r1, (int32_t)(int64_t)o.imm); break;
            case IR_ADD_RI32: a.add_ri32(o.r1, (int32_t)(int64_t)o.imm); break;
            case IR_OR_RI32:  a.or_ri32(o.r1,  (int32_t)(int64_t)o.imm); break;
            case IR_AND_RI32: a.and_ri32(o.r1, (int32_t)(int64_t)o.imm); break;
            case IR_SUB_RI32: a.sub_ri32(o.r1, (int32_t)(int64_t)o.imm); break;
            case IR_XOR_RI32: a.xor_ri32(o.r1, (int32_t)(int64_t)o.imm); break;
            case IR_CMP_RI32: a.cmp_ri32(o.r1, (int32_t)(int64_t)o.imm); break;
            case IR_IMUL_RR64: a.imul_rr64(o.r1, o.r2); break;
            case IR_IMUL_RR32: a.imul_rr32(o.r1, o.r2); break;
            case IR_IMUL_RRI64: a.imul_rri64(o.r1, o.r2, (int32_t)(int64_t)o.imm); break;
            case IR_CQO: a.cqo(); break;
            case IR_CDQ: a.cdq(); break;
            case IR_IDIV64: a.idiv64(o.r1); break;
            case IR_DIV64:  a.div64(o.r1); break;
            case IR_MUL64:  a.mul64(o.r1); break;
            case IR_IDIV32: a.idiv32(o.r1); break;
            case IR_DIV32:  a.div32(o.r1); break;
            case IR_DIV_CONST: emit_div_const(o, a); break;
            case IR_NEG64:  a.neg64(o.r1); break;
            case IR_NOT64:  a.not64(o.r1); break;
            case IR_NEG32:  a.neg32(o.r1); break;
            case IR_NOT32:  a.not32(o.r1); break;
            case IR_SHL_CL64: a.shl_cl64(o.r1); break;
            case IR_SHR_CL64: a.shr_cl64(o.r1); break;
            case IR_SAR_CL64: a.sar_cl64(o.r1); break;
            case IR_SHL_CL32: a.shl_cl32(o.r1); break;
            case IR_SHR_CL32: a.shr_cl32(o.r1); break;
            case IR_SAR_CL32: a.sar_cl32(o.r1); break;
            case IR_SHL_I64:  a.shl_i64(o.r1, o.r2); break;
            case IR_SHR_I64:  a.shr_i64(o.r1, o.r2); break;
            case IR_SAR_I64:  a.sar_i64(o.r1, o.r2); break;
            case IR_SHL_I32:  a.shl_i32(o.r1, o.r2); break;
            case IR_SHR_I32:  a.shr_i32(o.r1, o.r2); break;
            case IR_SAR_I32:  a.sar_i32(o.r1, o.r2); break;
            case IR_ROR_I32:  a.shift_i32(1, o.r1, o.r2); break;
            case IR_ROR_I64:  a.shift_i64(1, o.r1, o.r2); break;
            case IR_SETCC:    a.setcc(o.r1, o.r2); break;
            case IR_JMP:      a.jmp_rel32(0); break;
            case IR_JCC:      a.jcc_rel32(o.r1, 0); break;
            case IR_JMP_TABLE: a.jmp_table(o.r1, o.r2); break;
            case IR_TABLE_ENTRY: a.emit32(0); break;
            case IR_CALL_SYM: a.call_sym((uint32_t)o.imm); break;
            case IR_CALL_R64: a.call_r64(o.r1); break;
            case IR_REP_MOVSB: a.rep_movsb(); break;
            case IR_REP_STOSB: a.rep_stosb(); break;
            case IR_BSWAP32:  a.bswap32(o.r1); break;
            case IR_BSWAP64:  a.bswap64(o.r1); break;
            case IR_BSR32:    a.bsr32(o.r1, o.r2); break;
            case IR_BSR64:    a.bsr64(o.r1, o.r2); break;
            case IR_BSF32:    a.bsf32(o.r1, o.r2); break;
            case IR_BSF64:    a.bsf64(o.r1, o.r2); break;
            case IR_POPCNT32: a.popcnt32(o.r1, o.r2); break;
            case IR_POPCNT64: a.popcnt64(o.r1, o.r2); break;
            case IR_MOVSD_RR: a.movsd_rr(o.r1, o.r2); break;
            case IR_MOVSS_RR: a.movss_rr(o.r1, o.r2); break;
            case IR_MOVSD_XM: a.movsd_xm(o.r1, o.r2, (int32_t)(int64_t)o.imm, o.aux); break;
            case IR_MOVSD_MX: a.movsd_mx(o.r1, (int32_t)(int64_t)o.imm, o.r2, o.aux); break;
            case IR_MOVSS_XM: a.movss_xm(o.r1, o.r2, (int32_t)(int64_t)o.imm, o.aux); break;
            case IR_MOVSS_MX: a.movss_mx(o.r1, (int32_t)(int64_t)o.imm, o.r2, o.aux); break;
            case IR_MOVUPS_XM: a.movups_xm(o.r1, o.r2, (int32_t)(int64_t)o.imm, o.aux); break;
            case IR_MOVUPS_MX: a.movups_mx(o.r1, (int32_t)(int64_t)o.imm, o.r2, o.aux); break;
            case IR_MOVQ_XR:  a.movq_xr(o.r1, o.r2); break;
            case IR_MOVQ_RX:  a.movq_rx(o.r1, o.r2); break;
            case IR_MOVD_XR:  a.movd_xr(o.r1, o.r2); break;
            case IR_MOVD_RX:  a.movd_rx(o.r1, o.r2); break;
            case IR_ADDSD:    a.addsd(o.r1, o.r2); break;
            case IR_SUBSD:    a.subsd(o.r1, o.r2); break;
            case IR_MULSD:    a.mulsd(o.r1, o.r2); break;
            case IR_DIVSD:    a.divsd(o.r1, o.r2); break;
            case IR_ADDSS:    a.addss(o.r1, o.r2); break;
            case IR_SUBSS:    a.subss(o.r1, o.r2); break;
            case IR_MULSS:    a.mulss(o.r1, o.r2); break;
            case IR_DIVSS:    a.divss(o.r1, o.r2); break;
            case IR_UCOMISD:  a.ucomisd(o.r1, o.r2); break;
            case IR_UCOMISS:  a.ucomiss(o.r1, o.r2); break;
            case IR_PXOR_XX:  a.pxor_xx(o.r1, o.r2); break;
            case IR_CVTSS2SD: a.cvtss2sd(o.r1, o.r2); break;
            case IR_CVTSD2SS: a.cvtsd2ss(o.r1, o.r2); break;
            case IR_CVTSI2SD64: a.pxor_xx(o.r1, o.r1); a.cvtsi2sd64(o.r1, o.r2); break;
            case IR_CVTSI2SS64: a.pxor_xx(o.r1, o.r1); a.cvtsi2ss64(o.r1, o.r2); break;
            case IR_CVTTSD2SI64: a.cvttsd2si64(o.r1, o.r2); break;
            case IR_CVTTSS2SI64: a.cvttss2si64(o.r1, o.r2); break;
    }
}
