// Optimizer and machine code generation for the intermediate code (IrOp).
//
// The parser writes simple code: every value goes through RAX, and the stack holds what is needed later.
// This file turns that into better code, in place:
//
//   0. make_tables         a switch jumps through a table
//   1. stack_to_registers  push/pop pairs and call arguments use free registers
//   2. forward             copies, constants and addresses move to where they are used
//   3. coalesce            a value is computed in the register where it ends up
//   4. remove_dead         operations whose results nobody reads disappear
//   5. promote_locals      the most used local variables live in registers
//   6. simplify_calls      calls no longer align the stack one by one
//
// 2-4 run several times, before and after 5; compact() closes the gaps in between. One warp of 32 lanes handles one function; lanes take
// consecutive pieces of long functions. Registers are only tracked within a piece without jump targets,
// except for liveness, which is exact for the whole function.
#include "compiler_api.hpp"
#include "optimize.hpp"

namespace {

// ---- What each operation reads and writes ----

enum : uint32_t {
    D_R1G = 1u << 0,  D_R1X = 1u << 1,   // r1 is a general / XMM register
    D_R1R = 1u << 2,  D_R1W = 1u << 3,   // r1 is read / written
    D_R2G = 1u << 4,  D_R2X = 1u << 5,   // r2 is a general / XMM register, and read
    D_R2W = 1u << 6,                     // r2 is written instead
    D_MEM = 1u << 7,                     // memory operand: base r2 (r1 with D_STORE), index in aux
    D_STORE = 1u << 8,
    D_HI1 = 1u << 9,  D_HI1D = 1u << 10, // the upper 32 bits of r1 matter: always / if those of the result do
    D_HI2 = 1u << 11, D_HI2D = 1u << 12,
    D_FR = 1u << 13,  D_FW = 1u << 14,   // flags are read / written
    D_KEEP = 1u << 15,                   // never remove
    D_SPECIAL = 1u << 16,                // also uses fixed registers, see op_rw()
};

struct OpTable {
    uint32_t d[256];
    constexpr OpTable() : d{} {
        constexpr uint32_t LOAD = D_R1G | D_R1W | D_R2G | D_HI2 | D_MEM;
        constexpr uint32_t STORE = D_R1G | D_R1R | D_HI1 | D_R2G | D_MEM | D_STORE | D_KEEP;
        constexpr uint32_t LOADX = D_R1X | D_R1W | D_R2G | D_HI2 | D_MEM;
        constexpr uint32_t STOREX = D_R1G | D_R1R | D_HI1 | D_R2X | D_MEM | D_STORE | D_KEEP;
        constexpr uint32_t CONV = D_R1G | D_R1W | D_R2G;
        constexpr uint32_t ALU32 = D_R1G | D_R1R | D_R1W | D_R2G | D_FW, ALU64 = ALU32 | D_HI1D | D_HI2D;
        constexpr uint32_t ONE32 = D_R1G | D_R1R | D_R1W | D_FW, ONE64 = ONE32 | D_HI1D;
        constexpr uint32_t CMP32 = D_R1G | D_R1R | D_R2G | D_FW, CMP64 = CMP32 | D_HI1 | D_HI2;
        constexpr uint32_t FP = D_R1X | D_R1R | D_R1W | D_R2X;
        constexpr uint32_t KS = D_KEEP | D_SPECIAL;
        d[IR_UD2] = D_KEEP; d[IR_RET] = KS; d[IR_LEAVE] = KS; d[IR_PROLOGUE_SUB_RSP] = KS;
        d[IR_ASM_BARRIER] = d[IR_INLINE_ASM] = d[IR_CLABEL] = d[IR_RAW_BYTES] = D_KEEP;
        d[IR_PUSH] = KS | D_R1G | D_R1R | D_HI1; d[IR_POP] = KS | D_R1G | D_R1W;
        d[IR_MOV_RR64] = CONV | D_HI2D; d[IR_MOV_RR32] = CONV;
        d[IR_MOV_RI64] = d[IR_MOV_RI32] = D_R1G | D_R1W;
        d[IR_MOV_RM64] = d[IR_MOV_RM32] = d[IR_MOVSXD_RM] = d[IR_MOVSX_RM8] = d[IR_MOVZX_RM8] =
            d[IR_MOVSX_RM16] = d[IR_MOVZX_RM16] = LOAD;
        d[IR_MOV_MR64] = STORE | D_HI2; d[IR_MOV_MR32] = d[IR_MOV_MR16] = d[IR_MOV_MR8] = STORE;
        d[IR_MOVSX_RR8] = d[IR_MOVZX_RR8] = d[IR_MOVSX_RR16] = d[IR_MOVZX_RR16] = d[IR_MOVSXD_RR] = CONV;
        d[IR_LEA] = D_R1G | D_R1W | D_R2G | D_HI2D | D_MEM;
        d[IR_LEA_RIP_RELOC] = d[IR_MOV_RIP_GOT] = d[IR_MOV_SYM_32S] = D_R1G | D_R1W;
        d[IR_ADD_RR64] = d[IR_SUB_RR64] = d[IR_AND_RR64] = d[IR_OR_RR64] = d[IR_XOR_RR64] = d[IR_IMUL_RR64] = ALU64;
        d[IR_ADD_RR32] = d[IR_SUB_RR32] = d[IR_AND_RR32] = d[IR_OR_RR32] = d[IR_XOR_RR32] = d[IR_IMUL_RR32] = ALU32;
        d[IR_CMP_RR64] = d[IR_TEST_RR64] = CMP64; d[IR_CMP_RR32] = d[IR_TEST_RR32] = CMP32;
        d[IR_ADD_RI64] = d[IR_SUB_RI64] = d[IR_AND_RI64] = d[IR_OR_RI64] = d[IR_XOR_RI64] = d[IR_NEG64] = d[IR_SHL_I64] = ONE64;
        d[IR_ADD_RI32] = d[IR_SUB_RI32] = d[IR_AND_RI32] = d[IR_OR_RI32] = d[IR_XOR_RI32] = d[IR_NEG32] =
            d[IR_SHL_I32] = d[IR_SHR_I32] = d[IR_SAR_I32] = ONE32;
        d[IR_ROR_I32] = ONE32; d[IR_ROR_I64] = ONE64 | D_HI1;
        d[IR_NOT64] = ONE64 & ~D_FW; d[IR_NOT32] = ONE32 & ~D_FW;
        d[IR_SHR_I64] = d[IR_SAR_I64] = ONE32 | D_HI1;
        d[IR_CMP_RI64] = D_R1G | D_R1R | D_HI1 | D_FW; d[IR_CMP_RI32] = D_R1G | D_R1R | D_FW;
        d[IR_IMUL_RRI64] = CONV | D_HI2D | D_FW;
        d[IR_CQO] = d[IR_CDQ] = D_SPECIAL;
        d[IR_IDIV64] = d[IR_DIV64] = d[IR_MUL64] = D_R1G | D_R1R | D_HI1 | D_FW | D_SPECIAL;
        d[IR_IDIV32] = d[IR_DIV32] = D_R1G | D_R1R | D_FW | D_SPECIAL;
        d[IR_DIV_CONST] = D_R1G | D_R1W | D_FW | D_SPECIAL;
        d[IR_SHL_CL64] = ONE64 | D_SPECIAL; d[IR_SHR_CL64] = d[IR_SAR_CL64] = ONE32 | D_HI1 | D_SPECIAL;
        d[IR_SHL_CL32] = d[IR_SHR_CL32] = d[IR_SAR_CL32] = ONE32 | D_SPECIAL;
        d[IR_SETCC] = D_R2G | D_R2W | D_FR;
        d[IR_JMP_TABLE] = D_KEEP | D_R1G | D_R1R | D_R1W | D_HI1 | D_R2G | D_R2W | D_FW; d[IR_TABLE_ENTRY] = D_KEEP;
        d[IR_JMP] = D_KEEP; d[IR_JCC] = D_KEEP | D_FR;
        d[IR_CALL_SYM] = KS | D_FW; d[IR_CALL_R64] = KS | D_FW | D_R1G | D_R1R | D_HI1;
        d[IR_REP_MOVSB] = d[IR_REP_STOSB] = KS;
        d[IR_BSWAP32] = ONE32 & ~D_FW; d[IR_BSWAP64] = (ONE32 | D_HI1) & ~D_FW;
        d[IR_BSR32] = d[IR_BSF32] = ALU32 | D_HI1D; d[IR_BSR64] = d[IR_BSF64] = ALU32 | D_HI1D | D_HI2;
        d[IR_POPCNT32] = CONV | D_FW; d[IR_POPCNT64] = CONV | D_FW | D_HI2;
        d[IR_MOVSD_RR] = d[IR_MOVSS_RR] = d[IR_CVTSS2SD] = d[IR_CVTSD2SS] = D_R1X | D_R1W | D_R2X;
        d[IR_MOVSD_XM] = d[IR_MOVSS_XM] = d[IR_MOVUPS_XM] = LOADX;
        d[IR_MOVSD_MX] = d[IR_MOVSS_MX] = d[IR_MOVUPS_MX] = STOREX;
        d[IR_MOVQ_XR] = d[IR_CVTSI2SD64] = d[IR_CVTSI2SS64] = D_R1X | D_R1W | D_R2G | D_HI2;
        d[IR_MOVD_XR] = D_R1X | D_R1W | D_R2G;
        d[IR_MOVQ_RX] = d[IR_MOVD_RX] = d[IR_CVTTSD2SI64] = d[IR_CVTTSS2SI64] = D_R1G | D_R1W | D_R2X;
        d[IR_ADDSD] = d[IR_SUBSD] = d[IR_MULSD] = d[IR_DIVSD] = d[IR_ADDSS] = d[IR_SUBSS] = d[IR_MULSS] =
            d[IR_DIVSS] = d[IR_PXOR_XX] = FP;
        d[IR_UCOMISD] = d[IR_UCOMISS] = (FP & ~D_R1W) | D_FW;
    }
};
__constant__ constexpr OpTable OPS;

// Register sets: bits 0-15 are the general registers, 16-31 the XMM registers.
__host__ __device__ __forceinline__ constexpr uint32_t bit(uint32_t r) { return 1u << r; }
constexpr uint32_t VOLATILE = bit(RAX) | bit(RCX) | bit(RDX) | bit(R8) | bit(R9) | bit(R10) | bit(R11) | (0x3Fu << 16);

enum : uint8_t { RET_UNKNOWN, RET_VOID, RET_INT, RET_FP }; // kind of result, in IrOp::r1 of IR_RET

struct RegUse {
    uint32_t rd, wr;   // registers read and written
    uint32_t hi, hid;  // read registers whose upper 32 bits matter: always / if those of the result do
    bool fr, fw;       // flags
};

__device__ __forceinline__ RegUse op_rw(const IrOp& o) {
    const uint32_t d = OPS.d[o.op];
    RegUse u{0, 0, 0, 0, (d & D_FR) != 0, (d & D_FW) != 0};
    const bool symbol = (d & D_MEM) && (o.aux & MEM_SYMBOL); // no base register
    if ((d & (D_R1G | D_R1X)) && !(symbol && (d & D_STORE))) {
        const uint32_t m = bit((o.r1 & 15u) + ((d & D_R1X) ? 16u : 0u));
        if (d & D_R1R) u.rd |= m;
        if (d & D_R1W) u.wr |= m;
        if (d & D_HI1) u.hi |= m;
        if (d & D_HI1D) u.hid |= m;
    }
    if ((d & (D_R2G | D_R2X)) && !(symbol && !(d & D_STORE))) {
        const uint32_t m = bit((o.r2 & 15u) + ((d & D_R2X) ? 16u : 0u));
        if (d & D_R2W) u.wr |= m;
        else {
            u.rd |= m;
            if (d & D_HI2) u.hi |= m;
            if (d & D_HI2D) u.hid |= m;
        }
    }
    if ((d & D_MEM) && (o.aux & MEM_INDEX)) {
        const uint32_t m = bit(index_reg(o.aux));
        u.rd |= m;
        if (o.op == IR_LEA) u.hid |= m; else u.hi |= m;
    }
    if (d & D_SPECIAL) {
        const uint32_t AX = bit(RAX), CX = bit(RCX), DX = bit(RDX), SP = bit(RSP), SI = bit(RSI), DI = bit(RDI);
        switch (o.op) {
            case IR_SHL_CL64: case IR_SHR_CL64: case IR_SAR_CL64:
            case IR_SHL_CL32: case IR_SHR_CL32: case IR_SAR_CL32: u.rd |= CX; break;
            case IR_CQO: u.rd |= AX; u.hi |= AX; u.wr |= DX; break;
            case IR_CDQ: u.rd |= AX; u.wr |= DX; break;
            case IR_IDIV64: case IR_DIV64: u.rd |= AX | DX; u.hi |= AX | DX; u.wr |= AX | DX; break;
            case IR_IDIV32: case IR_DIV32: u.rd |= AX | DX; u.wr |= AX | DX; break;
            case IR_DIV_CONST: u.rd |= AX; if (o.aux & DIV_WIDE) u.hi |= AX; u.wr |= AX | DX; break;
            case IR_MUL64: u.rd |= AX; u.hi |= AX; u.wr |= AX | DX; break;
            case IR_PUSH: case IR_POP: u.rd |= SP; u.wr |= SP; break;
            case IR_CALL_SYM: case IR_CALL_R64: {
                uint32_t args = CX | DX | bit(R8) | bit(R9) | (15u << 16);
                if (o.aux & CALL_ARGS)
                    args = ((o.aux & 1u) ? CX : 0u) | ((o.aux & 2u) ? DX : 0u) | ((o.aux & 4u) ? bit(R8) : 0u) |
                           ((o.aux & 8u) ? bit(R9) : 0u) | (((o.aux >> 4) & 15u) << 16);
                u.rd |= args | SP; u.hi |= args; u.wr |= VOLATILE;
                break;
            }
            case IR_REP_MOVSB: u.rd |= SI | DI | CX; u.hi |= SI | DI | CX; u.wr |= SI | DI | CX; break;
            case IR_REP_STOSB: u.rd |= AX | DI | CX; u.hi |= DI | CX; u.wr |= DI | CX; break;
            case IR_RET: // r1: RET_*
                if (o.r1 != RET_VOID && o.r1 != RET_FP) { u.rd |= AX; u.hi |= AX; }
                if (o.r1 != RET_VOID && o.r1 != RET_INT) u.rd |= 1u << 16;
                break;
            case IR_LEAVE: u.rd |= bit(RBP); u.wr |= SP | bit(RBP); break;
            case IR_PROLOGUE_SUB_RSP: u.rd |= SP; u.wr |= SP | bit(R11); u.fw = true; break;
        }
    }
    if ((o.op == IR_XOR_RR64 || o.op == IR_XOR_RR32 || o.op == IR_PXOR_XX) && o.r1 == o.r2) u.rd = u.hi = u.hid = 0;
    if ((o.op == IR_MOV_RI64 && o.imm == 0) || (o.op == IR_MOV_RI32 && (uint32_t)o.imm == 0)) u.fw = true; // xor
    return u;
}

// ---- Liveness: which values are still needed. One word per operation, for the moment after it. ----
// Bits 0-11: RAX-R11, 12: flags, 13-18: XMM0-5, 20-31: upper 32 bits of RAX-R11.
// The registers that a function must preserve always count as needed.

constexpr uint32_t TRACKED = 0x0F07u, FLAGS = 1u << 12, ALL_LIVE = 0xFFFFFFFFu;
__device__ __forceinline__ uint32_t live_lo(uint32_t m) { return (m & TRACKED) | (((m >> 16) & 0x3Fu) << 13); }
__device__ __forceinline__ uint32_t live_hi(uint32_t m) { return (m & TRACKED) << 20; }
__device__ __forceinline__ bool is_tracked(uint32_t r) { return (TRACKED >> r) & 1u; }
__device__ __forceinline__ bool upper_live(uint32_t out, uint32_t r) { return !is_tracked(r) || (out & live_hi(bit(r))); }

__device__ __forceinline__ uint32_t live_before(const IrOp& o, uint32_t out) {
    if (o.op == IR_NOP) return out;
    const RegUse u = op_rw(o);
    uint32_t in = out & ~(live_lo(u.wr) | live_hi(u.wr));
    if (u.fw) in &= ~FLAGS;
    in |= live_lo(u.rd) | live_hi(u.hi);
    const uint32_t gw = u.wr & 0xFFFFu;
    if (u.hid && ((gw & ~TRACKED) || (out & live_hi(gw)))) in |= live_hi(u.hid);
    if (u.fr) in |= FLAGS;
    return in;
}

// ---- Shared tables of one warp ----

constexpr uint32_t HT_CAP = 512u, HT_MAX = 440u;
constexpr uint8_t PRIVATE = 252;

// The registers that a call destroys, as 13 bits: RAX, RCX, RDX, R8-R11, XMM0-5
__device__ __forceinline__ uint32_t occupied(uint32_t live) { return (live & 7u) | ((live >> 5) & 0x78u) | ((live >> 6) & 0x1F80u); }
__device__ __forceinline__ uint8_t free_gpr(uint32_t k) { return (uint8_t)(k < 3u ? k : k + 5u); } // bit number -> register

// One per warp, in normal graphics memory: in the small shared memory, tables would leave room for only a few
// functions at a time.
struct SlotTable {
    int32_t  disp[HT_CAP];   // stack slots by rbp offset (0 = free)
    uint32_t use[HT_CAP];    // how often, weighted by loop depth
    int32_t  span[HT_CAP];   // bytes reachable through an address taken here
    uint16_t acc[HT_CAP];    // kinds of access (A_*)
    uint16_t list[HT_CAP];
    uint32_t lo[HT_CAP], hi[HT_CAP]; // where the value is needed: from operation lo up to, but not including, hi
    uint16_t place[HT_CAP];  // number in the list
    uint16_t busy[HT_CAP];   // registers that other code uses in between (occupied())
    uint8_t  reg[HT_CAP];    // chosen register: 0 none, 1-16 general, 17-32 XMM, 255 never read,
                             // PRIVATE: stays in memory, but nothing else can reach it
};

template <uint32_t W>
struct OptShared {
    uint32_t piece[W + 1u]; // set_pieces()
    uint32_t warp[W / 32u]; // combine() and sum_before()
    uint32_t count, overflow, listed, bad;
    uint8_t  fixed_ext[16];  // extension of the registers holding local variables, except within a statement
    uint32_t gpr_mask, num_xmm, promoted, max_area;
};

// Kinds of access to a stack slot
enum : uint32_t {
    A_L64 = 1u, A_LS32 = 2u, A_LZ32 = 4u, A_LS8 = 8u, A_LZ8 = 16u, A_LS16 = 32u, A_LZ16 = 64u,
    A_LF64 = 128u, A_LF32 = 256u, A_S64 = 512u, A_S32 = 1024u, A_S16 = 2048u, A_S8 = 4096u,
    A_SF64 = 8192u, A_SF32 = 16384u, A_OTHER = 32768u,
};
constexpr uint32_t A_GPR_LOADS = 127u, A_LOADS = 511u, A_FP64 = A_LF64 | A_SF64, A_FP32 = A_LF32 | A_SF32;

__device__ __forceinline__ uint32_t access_kind(uint8_t op) {
    switch (op) {
        case IR_MOV_RM64: return A_L64;    case IR_MOVSXD_RM: return A_LS32;  case IR_MOV_RM32: return A_LZ32;
        case IR_MOVSX_RM8: return A_LS8;   case IR_MOVZX_RM8: return A_LZ8;
        case IR_MOVSX_RM16: return A_LS16; case IR_MOVZX_RM16: return A_LZ16;
        case IR_MOVSD_XM: return A_LF64;   case IR_MOVSS_XM: return A_LF32;
        case IR_MOV_MR64: return A_S64;    case IR_MOV_MR32: return A_S32;
        case IR_MOV_MR16: return A_S16;    case IR_MOV_MR8: return A_S8;
        case IR_MOVSD_MX: return A_SF64;   case IR_MOVSS_MX: return A_SF32;
        default: return A_OTHER;           // 16 bytes
    }
}
__device__ __forceinline__ int32_t access_size(uint32_t k) {
    if (k & A_OTHER) return 16;
    if (k & (A_L64 | A_S64 | A_FP64)) return 8;
    if (k & (A_LS32 | A_LZ32 | A_S32 | A_FP32)) return 4;
    return (k & (A_LS16 | A_LZ16 | A_S16)) ? 2 : 1;
}

// Known facts about the upper bits of a register
enum : uint8_t { X_S32 = 1, X_Z32 = 2, X_S16 = 4, X_Z16 = 8, X_S8 = 16, X_Z8 = 32 };
constexpr uint8_t XF_S8 = X_S8 | X_S16 | X_S32, XF_S16 = X_S16 | X_S32;
constexpr uint8_t XF_Z8 = X_Z8 | X_Z16 | X_Z32 | X_S16 | X_S32, XF_Z16 = X_Z16 | X_Z32 | X_S32;

__device__ __forceinline__ uint8_t ext_of_const(int64_t c) {
    uint8_t e = 0;
    if (c == (int64_t)(int32_t)c) e |= X_S32;
    if (c == (int64_t)(uint32_t)c) e |= X_Z32;
    if (c == (int64_t)(int16_t)c) e |= X_S16;
    if (c == (int64_t)(uint16_t)c) e |= X_Z16;
    if (c == (int64_t)(int8_t)c) e |= X_S8;
    if (c == (int64_t)(uint8_t)c) e |= X_Z8;
    return e;
}
__device__ __forceinline__ bool fits32(int64_t v) { return v == (int64_t)(int32_t)v; }

constexpr uint8_t NONE = 255;
constexpr uint32_t SEGMENT = 0x30u; // IrOp::flags: gs: or fs: prefix, or SEG_VOLATILE
__device__ __forceinline__ bool maybe_volatile(const IrOp& o) { return (o.flags & SEGMENT) == SEG_VOLATILE << 4; }
__device__ __forceinline__ bool has_segment(const IrOp& o) { return (o.flags & SEGMENT) && !maybe_volatile(o); }

// base + index << scale + c, or just c
struct Addr {
    uint8_t  kind;  // 0 unknown, 1 constant, 2 address, 3 global variable (s: kind of target, bv and xv: number) + c
    uint8_t  b, x, s;
    uint16_t bv, xv; // versions of the registers when this was true
    int64_t  c;
};

// What one lane knows about the registers at some point in the code
struct Known {
    uint16_t ver[16], xver[16]; // changes with every write
    uint8_t  cp[16];            // the register has the same value as this one ...
    uint16_t cpv[16];
    bool     full[16];          // ... in all 64 bits
    uint8_t  ext[16];
    Addr     e[16];
    uint8_t  xcp[16];
    uint16_t xcpv[16];
    uint8_t  pend[16];          // 1: scaled by, 2: add or lea at pend_at, which nobody has read yet
    uint32_t pend_at[16];
    uint8_t  cc[16];            // 128 + condition from which setcc made this value
    uint16_t ccv[16];
    uint16_t fver;
    struct { int32_t at; uint16_t ver; uint8_t reg, size; } slot[8]; // stack slots whose value is also in a register (16+: XMM)
    uint8_t  next_slot;
};

// A team of W lanes: one warp, or a whole block of several.
template <uint32_t W>
struct Optimizer {
    IrOp*      ops;
    uint32_t*  live;
    uint4*     blocks;   // room for 2 * (n + 1) blocks: first operation, block jumped to, needed before and after it
    uint32_t   n, lane;
    uint32_t   room, passes; // there is space for `room` operations
    uint32_t   cs, ce;   // this lane's operations
    bool       late;     // local variables have their registers
    bool       sorted;   // the table of stack slots is valid
    uint32_t   block_first, block_last; // this lane's blocks, after find_live
    OptShared<W>& ws;
    SlotTable& tab;

    __device__ __forceinline__ void put(uint32_t i, const IrOp& o) {
        const uint64_t lo = (uint64_t)o.op | ((uint64_t)o.r1 << 8) | ((uint64_t)o.r2 << 16) | ((uint64_t)o.flags << 24) |
                            ((uint64_t)o.aux << 32);
        reinterpret_cast<ulonglong2*>(ops)[i] = make_ulonglong2(lo, o.imm);
    }
    __device__ __forceinline__ void erase(uint32_t i) { ops[i].op = IR_NOP; }
    __device__ __forceinline__ bool is_target(uint32_t i) const { return (ops[i].flags & 1u) != 0; }
    __device__ __forceinline__ static bool is_jump(uint8_t op) { return ir_has_target(op); }

    __device__ __forceinline__ uint32_t live_at(uint32_t i) const { // before operation i
        return i < n ? live_before(ops[i], live[i]) : ALL_LIVE;
    }

    __device__ __forceinline__ static bool goes_on(uint8_t op) { return op != IR_JMP && op != IR_RET && op != IR_UD2; }

    // ---- Working together ----

    // For tests: with -DGPU2EXE_JITTER=<ns>, lanes wait for a random time where their order could matter. Code that
    // depends on that order then differs between runs much more often.
    __device__ __forceinline__ static void jitter() {
#ifdef GPU2EXE_JITTER
        uint32_t r = ((uint32_t)clock64() ^ (threadIdx.x * 0x9E3779B9u)) * 2654435761u;
        r ^= r >> 15;
        if (r & 1u) __nanosleep((r >> 1) % (uint32_t)(GPU2EXE_JITTER));
#endif
    }
    __device__ __forceinline__ static void sync() {
        if constexpr (W == 32u) __syncwarp(); else __syncthreads();
        jitter();
    }
    __device__ __forceinline__ static bool any(bool mine) {
        if constexpr (W == 32u) return __any_sync(0xFFFFFFFFu, mine); else return __syncthreads_or(mine) != 0;
    }
    template <typename F>
    __device__ __forceinline__ uint32_t combine(uint32_t v, F f) const { // f(all values), for every lane
        for (int off = 16; off; off >>= 1) v = f(v, __shfl_xor_sync(0xFFFFFFFFu, v, off));
        if constexpr (W > 32u) {
            if ((lane & 31u) == 0u) ws.warp[lane / 32u] = v;
            sync();
            v = ws.warp[0];
            for (uint32_t k = 1; k < W / 32u; k++) v = f(v, ws.warp[k]);
            sync();
        }
        return v;
    }
    // Sum of the values of all lanes before this one; `total` is the sum of all.
    __device__ __forceinline__ uint32_t sum_before(uint32_t mine, uint32_t& total) const {
        uint32_t sum = mine;
        const uint32_t l = lane & 31u;
        for (int off = 1; off < 32; off <<= 1) {
            const uint32_t v = __shfl_up_sync(0xFFFFFFFFu, sum, off);
            if (l >= (uint32_t)off) sum += v;
        }
        total = __shfl_sync(0xFFFFFFFFu, sum, 31);
        sum -= mine;
        if constexpr (W > 32u) {
            if (l == 0u) ws.warp[lane / 32u] = total;
            sync();
            total = 0u;
            for (uint32_t k = 0; k < W / 32u; k++) {
                if (k == lane / 32u) sum += total;
                total += ws.warp[k];
            }
            sync();
        }
        return sum;
    }
    // Every lane found a start for its piece, or n: then it gets no piece. A piece ends where the next one starts.
    __device__ void set_pieces(uint32_t start) {
        ws.piece[lane] = start;
        if (lane == 0u) ws.piece[W] = n;
        sync();
        uint32_t k = lane;
        while (k < W && ws.piece[k] >= n) k++;
        cs = ws.piece[k];
        k = lane + 1u;
        while (k < W && ws.piece[k] >= n) k++;
        ce = ws.piece[k];
        sync();
    }

    // Works backwards through blocks of code without jumps in between. A block is only looked at again when
    // something that follows it has changed.
    __device__ __noinline__ bool find_live() {
        auto starts = [&](uint32_t i) { return i == cs || is_target(i) || is_jump(ops[i - 1].op) || !goes_on(ops[i - 1].op); };
        uint32_t mine = 0u, total;
        for (uint32_t i = cs; i < ce; i++) mine += starts(i) ? 1u : 0u;
        const uint32_t first = sum_before(mine, total), last = first + mine;
        for (uint32_t i = cs, b = first; i < ce; i++) {
            if (!starts(i)) continue;
            blocks[b].x = i;
            live[i] = b++; // for the jumps to it
        }
        if (lane == 0u) blocks[total] = make_uint4(n, 0u, ALL_LIVE, 0u);
        sync();
        constexpr uint32_t GOES_ON = 1u << 31, NO_JUMP = UINT32_MAX, NEW = 1u << 19; // bit 19 has no other use
        for (uint32_t b = first; b < last; b++) {
            const IrOp o = ops[(b + 1u < last ? blocks[b + 1u].x : ce) - 1u];
            blocks[b].y = !is_jump(o.op) ? NO_JUMP : (uint32_t)o.imm < n ? live[(uint32_t)o.imm] : total;
            blocks[b].z = 0u;
            blocks[b].w = NEW;
        }
        sync();
        block_first = first; block_last = last;
        volatile uint4* const shared = blocks;
        bool done = false;
        for (int round = 0; round < 250 + 4 * (int)W && !done; round++) {
            uint32_t changed = 0u, end = ce;
            for (uint32_t b = last; b-- > first;) {
                const uint32_t start = blocks[b].x, target = blocks[b].y, in = blocks[b].z;
                uint32_t cur = goes_on(ops[end - 1u].op) ? shared[b + 1u].z : 0u;
                if (target != NO_JUMP) cur |= shared[target].z;
                if (cur != blocks[b].w) {
                    blocks[b].w = cur;
                    for (uint32_t i = end; i-- > start;) {
                        live[i] = cur;
                        cur = live_before(ops[i], cur);
                    }
                    if (cur != in) { shared[b].z = cur; changed = 1u; }
                }
                end = start;
            }
            done = !any(changed != 0u);
        }
        if (!done) {
            for (uint32_t i = lane; i < n; i += W) live[i] = ALL_LIVE;
            for (uint32_t b = first; b < last; b++) blocks[b].z = ALL_LIVE;
        }
        sync();
        return done;
    }

    __device__ static bool holds_cc(uint8_t cc, uint64_t a, uint64_t b, bool wide) { // cmp a, b
        if (!wide) { a = (uint64_t)(int64_t)(int32_t)a; b = (uint64_t)(int64_t)(int32_t)b; }
        const uint64_t ua = wide ? a : (uint32_t)a, ub = wide ? b : (uint32_t)b;
        bool r;
        switch (cc & 14u) {
            case CC_B: r = ua < ub; break;
            case CC_E: r = a == b; break;
            case CC_BE: r = ua <= ub; break;
            case CC_L: r = (int64_t)a < (int64_t)b; break;
            default: r = (int64_t)a <= (int64_t)b; break; // CC_LE
        }
        return r != ((cc & 1u) != 0u);
    }
    __device__ __forceinline__ static bool known_cc(uint8_t cc) { return cc >= CC_B && (cc <= CC_A || cc >= CC_L); }
    __device__ __forceinline__ static bool is_set(const IrOp& o) { return o.op == IR_MOV_RI64 || o.op == IR_MOV_RI32; }

    // If operation t compares register r, which is c, for a conditional jump: where does it go?
    __device__ bool decided(uint32_t t, uint8_t r, int64_t c, uint32_t& to) const {
        const IrOp q = ops[t];
        const bool test = (q.op == IR_TEST_RR64 || q.op == IR_TEST_RR32) && q.r1 == r && q.r2 == r;
        if (!test && !((q.op == IR_CMP_RI64 || q.op == IR_CMP_RI32) && q.r1 == r)) return false;
        uint32_t j = t + 1u;
        while (j < n && ops[j].op == IR_NOP) j++;
        if (j >= n || ops[j].op != IR_JCC || !known_cc(ops[j].r1) || (live[j] & FLAGS)) return false;
        const bool wide = q.op == IR_TEST_RR64 || q.op == IR_CMP_RI64;
        to = holds_cc(ops[j].r1, (uint64_t)c, test ? 0u : q.imm, wide) ? (uint32_t)ops[j].imm : j + 1u;
        return true;
    }

    // A jump to a test whose outcome is known on this path goes straight to where the test leads.
    __device__ __noinline__ void thread_jumps() {
        for (uint32_t i = lane; i < n; i += W) {
            const IrOp o = ops[i];
            if (o.op != IR_JMP && o.op != IR_JCC) continue;
            blocks[i].x = (uint32_t)o.imm; // free here; the others still read ops
            uint8_t r = NONE;
            int64_t c = 0;
            if (o.op == IR_JMP) { // what was set just before the jump
                uint32_t k = i;
                while (k > 0u && !is_target(k) && ops[k - 1u].op == IR_NOP) k--;
                if (k > 0u && !is_target(k) && is_set(ops[k - 1u])) {
                    const IrOp q = ops[k - 1u];
                    r = q.r1; c = q.op == IR_MOV_RI32 ? (int64_t)(uint32_t)q.imm : (int64_t)q.imm;
                }
            }
            uint32_t t = (uint32_t)o.imm;
            for (int hop = 0; hop < 6 && t < n; hop++) {
                uint32_t k = t;
                uint8_t set = NONE;
                int64_t value = 0;
                while (k < n && ops[k].op == IR_NOP) k++;
                if (k >= n) break;
                if (ops[k].op == IR_JMP) {
                    if ((uint32_t)ops[k].imm == t || k == i) break;
                    t = (uint32_t)ops[k].imm;
                    continue;
                }
                if (is_set(ops[k]) && is_tracked(ops[k].r1)) {
                    set = ops[k].r1; value = ops[k].op == IR_MOV_RI32 ? (int64_t)(uint32_t)ops[k].imm : (int64_t)ops[k].imm;
                    do k++; while (k < n && ops[k].op == IR_NOP);
                    if (k < n && ops[k].op == IR_JMP) { k = (uint32_t)ops[k].imm; while (k < n && ops[k].op == IR_NOP) k++; }
                    if (k >= n) break;
                }
                uint32_t to;
                if (!(set != NONE ? decided(k, set, value, to) : r != NONE && decided(k, r, c, to))) break;
                if (to >= n) break;
                const uint32_t need = live_at(to);
                if (need & FLAGS) break;
                if (set != NONE) {
                    if (need & (live_lo(bit(set)) | live_hi(bit(set)))) break;
                    if (set == r) r = NONE; // not set on the new path
                }
                t = to;
            }
            if (t < n) blocks[i].x = t;
        }
        sync();
        for (uint32_t i = lane; i < n; i += W)
            if ((ops[i].op == IR_JMP || ops[i].op == IR_JCC) && blocks[i].x != (uint32_t)ops[i].imm) ops[i].imm = blocks[i].x;
        sync();
    }

    // Marks jump targets again and removes code that nothing leads to.
    __device__ __noinline__ void drop_unreachable() {
        for (uint32_t i = lane; i < n; i += W) ops[i].flags &= SEGMENT;
        sync();
        mark_targets();
        bool reached = true;
        for (uint32_t i = cs; i < ce; i++) {
            const uint8_t op = ops[i].op;
            if (is_target(i)) reached = true;
            if (!reached) { erase(i); continue; }
            if (op != IR_NOP && !goes_on(op)) reached = false;
        }
        sync();
    }

    __device__ void tidy(IrFuncMeta& fm) {
        thread_jumps();
        drop_unreachable();
        compact(fm);
    }

    // Closes the gaps that removed operations left behind.
    __device__ __noinline__ void compact(IrFuncMeta& fm) {
        static_assert(sizeof(IrOp) == sizeof(uint4));
        uint32_t mine = 0u, total;
        for (uint32_t i = cs; i < ce; i++) mine += ops[i].op != IR_NOP ? 1u : 0u;
        const uint32_t first = sum_before(mine, total);
        if (total + 1u >= n) return;
        for (uint32_t i = cs, k = first; i < ce; i++) {
            live[i] = k; // new place
            if (ops[i].op != IR_NOP) k++;
        }
        sync();
        IrOp* const to = reinterpret_cast<IrOp*>(blocks);
        for (uint32_t i = cs, k = first; i < ce; i++) {
            IrOp o = ops[i];
            if (o.op == IR_NOP) continue;
            o.flags &= SEGMENT;
            if (is_jump(o.op)) o.imm = (uint32_t)o.imm < n ? live[(uint32_t)o.imm] : total;
            to[k++] = o;
        }
        sync();
        for (uint32_t i = lane; i < total; i += W) put(i, to[i]);
        sync();
        if (lane == 0u) fm.ir_len = total;
        n = total;
        mark_targets();
        split_at_targets();
    }
    __device__ void mark_targets() {
        for (uint32_t i = lane; i < n; i += W) {
            if (is_jump(ops[i].op) && (uint32_t)ops[i].imm < n) ops[(uint32_t)ops[i].imm].flags |= 1u;
        }
        sync();
    }

    // Directly after find_live(). What the code of other lanes needs comes from its blocks: those lanes are changing
    // ops and live at the same time.
    __device__ __noinline__ void remove_dead() {
        if (cs < ce) {
            uint32_t b = block_last, cur = blocks[b].z;
            for (uint32_t i = ce; i-- > cs;) {
                if (i < blocks[b].x) b--; // the block of operation i; only its last operation can be a jump
                const IrOp o = ops[i];
                if (o.op == IR_NOP) { live[i] = cur; continue; }
                uint32_t out = cur;
                if (o.op == IR_JMP) out = blocks[blocks[b].y].z;
                else if (is_jump(o.op)) out |= blocks[blocks[b].y].z;
                else if (o.op == IR_RET || o.op == IR_UD2) out = 0u;
                out &= live[i];
                live[i] = out;
                const uint32_t d = OPS.d[o.op];
                if (!(d & D_KEEP)) {
                    const RegUse u = op_rw(o);
                    // Reading memory may be the purpose (volatile), unless it is this function's own stack.
                    const bool own = !(d & D_MEM) || o.op == IR_LEA || (o.r2 == RBP && !(o.aux & MEM_INDEX) && !has_segment(o));
                    const uint32_t preserved = u.wr & ~VOLATILE;
                    if (own && !preserved && !(out & (live_lo(u.wr) | live_hi(u.wr))) && !(u.fw && (out & FLAGS))) {
                        erase(i);
                        cur = out;
                        continue;
                    }
                }
                cur = live_before(o, out);
            }
        }
        sync();
    }

    // The value that a register has at `i` is now needed until then. It was written in the same piece of code.
    __device__ __noinline__ void extend(uint32_t regs, bool upper, uint32_t i) {
        const uint32_t m = live_lo(regs) | (upper ? live_hi(regs) : 0u);
        if (!m) return;
        for (uint32_t k = i; k-- > cs;) {
            if ((live[k] & m) == m) return;
            live[k] |= m;
            if (ops[k].op != IR_NOP && (op_rw(ops[k]).wr & regs)) return;
            if (is_target(k)) return;
        }
    }

    // ---- 0. switch ----

    // The parser compares the value (in RAX) with every case in turn. If most numbers between the lowest and
    // the highest case exist, a table takes less room than that.
    __device__ __noinline__ void make_tables() {
        auto is_case = [&](uint32_t i) {
            return i + 1u < n && ops[i].op == IR_CMP_RI64 && ops[i].r1 == RAX && ops[i + 1].op == IR_JCC && ops[i + 1].r1 == CC_E &&
                   !is_target(i + 1);
        };
        for (uint32_t i = lane; i < n; i += W) live[i] = is_case(i) && !(i >= 2u && !is_target(i) && is_case(i - 2u)); // first of a series
        sync();
        for (uint32_t i = lane; i < n; i += W) {
            if (live[i] != 1u || !is_case(i)) continue;
            uint32_t num = 0u;
            int64_t lo = 0, hi = 0;
            for (uint32_t k = i; is_case(k) && (k == i || !is_target(k)); k += 2u, num++) {
                const int64_t v = (int64_t)ops[k].imm;
                if (num == 0u || v < lo) lo = v;
                if (num == 0u || v > hi) hi = v;
            }
            const int64_t size = hi - lo + 1;
            const uint32_t other = i + 2u * num; // continues here if no case fits
            if (num < 5u || size + 4 > (int64_t)(2u * num) || other >= n || !fits32(-lo)) continue;

            // The table takes the place of the comparisons, so their targets first move to `live`.
            // The first word keeps marking the start of the series for the other lanes.
            constexpr uint32_t MARK = 0x80000000u;
            for (uint32_t k = 0; k < (uint32_t)size; k++) live[i + k] = MARK | other;
            for (uint32_t c = num; c-- > 0u;) live[i + (uint32_t)((int64_t)ops[i + 2u * c].imm - lo)] = MARK | (uint32_t)ops[i + 2u * c + 1u].imm;
            put(i, {IR_LEA, RCX, RAX, ops[i].flags, 0, (uint64_t)-lo});
            put(i + 1u, {IR_CMP_RI64, RCX, 0, 0, 0, (uint64_t)(size - 1)});
            put(i + 2u, {IR_JCC, CC_A, 0, 0, 0, other});
            put(i + 3u, {IR_JMP_TABLE, RCX, RDX, 0, 0, 0});
            for (uint32_t k = 0; k < (uint32_t)size; k++) put(i + 4u + k, {IR_TABLE_ENTRY, 0, 0, 0, k, live[i + k] & ~MARK});
            for (uint32_t k = i + 4u + (uint32_t)size; k < other; k++) put(k, {IR_NOP, 0, 0, 0, 0, 0});
            atomicOr((uint32_t*)&ops[other], 1u << 24); // flags: now a jump target
        }
        sync();
    }

    // ---- 1. push/pop and call arguments ----

    // Bytes that an operation adds to the stack
    __device__ __forceinline__ static int32_t stack_change(const IrOp& o) {
        if (o.op == IR_PUSH) return 8;
        if (o.op == IR_POP) return -8;
        if (o.r1 == RSP) {
            if (o.op == IR_SUB_RI64) return (int32_t)o.imm;
            if (o.op == IR_ADD_RI64) return -(int32_t)o.imm;
            if (o.op == IR_MOV_RM64 && o.r2 == RSP) return -16; // end of a call
        }
        return 0;
    }

    // Gives every lane a piece of code. A pushed value can only move to a register if its pop is in the same
    // piece, so pieces start where the least is on the stack.
    __device__ void split_work() {
        constexpr uint32_t WINDOW = 64u;
        const uint32_t size = (n + W - 1u) / W > 2u * WINDOW ? (n + W - 1u) / W : 2u * WINDOW;
        const uint32_t a = lane * size < n ? lane * size : n;
        uint32_t best = a;
        if (lane != 0u) {
            int32_t depth = 0, lowest = 0;
            for (uint32_t i = a; i < n && i < a + WINDOW; i++) {
                if (depth < lowest) { lowest = depth; best = i; }
                depth += stack_change(ops[i]);
            }
        }
        set_pieces(best);
    }

    // Smaller pieces for the steps that start again at every jump target anyway: most functions are so short that
    // only a few lanes would have work otherwise. Long code without targets is divided as in split_work().
    __device__ void split_at_targets() {
        constexpr uint32_t LONG = 128u;
        const uint32_t size = (n + W - 1u) / W > 8u ? (n + W - 1u) / W : 8u;
        const uint32_t a = lane * size, b = a + size < n ? a + size : n;
        uint32_t best = lane == 0u ? 0u : n;
        for (uint32_t i = a; i < b && best == n; i++) if (is_target(i)) best = i;
        if (best == n && a < n && lane % ((LONG + size - 1u) / size) == 0u) {
            bool any = false;
            for (uint32_t i = a > LONG ? a - LONG : 0u; i < a && !any; i++) any = is_target(i);
            if (!any) {
                int32_t depth = 0, lowest = 0;
                best = a;
                for (uint32_t i = a; i < b && i < a + 64u; i++) {
                    if (depth < lowest) { lowest = depth; best = i; }
                    depth += stack_change(ops[i]);
                }
            }
        }
        set_pieces(best);
    }

    // Finds a register for a value stored at `from` and read at `to`; `dst` gets it in the end.
    __device__ uint8_t free_register(uint32_t from, uint32_t to, uint32_t used, uint8_t dst, bool xmm) {
        static const uint8_t GP[6] = {R8, R9, R10, R11, RDX, RCX};
        const uint32_t out = live[to];
        for (int c = -1; c < 6; c++) {
            const uint8_t r = c < 0 ? dst : xmm ? (uint8_t)(5 - c) : GP[c];
            const uint32_t m = xmm ? bit(r + 16u) : bit(r);
            if ((used & m) || !(m & VOLATILE)) continue;
            if (r != dst && (out & (live_lo(m) | live_hi(m)))) continue;
            const uint32_t l = live_lo(m) | live_hi(m);
            for (uint32_t k = from; k < to; k++) live[k] |= l;
            return r;
        }
        return NONE;
    }

    __device__ __noinline__ void stack_to_registers() {
        constexpr uint32_t FAR = 600u;
        for (uint32_t i = cs; i < ce; i++) {
            const IrOp o = ops[i];
            const bool pop = o.op == IR_POP;
            const bool popx = (o.op == IR_MOVSD_XM && o.r2 == RSP && o.imm == 0 && !(o.aux & MEM_INDEX) && i + 1 < ce &&
                               ops[i + 1].op == IR_ADD_RI64 && ops[i + 1].r1 == RSP && ops[i + 1].imm == 8);
            const bool arg = (OPS.d[o.op] & D_MEM) && !(OPS.d[o.op] & D_STORE) && o.r2 == RBP && o.aux == ARG_TEMP;
            if (!pop && !popx && !arg) continue;
            if (is_target(i) || (popx && is_target(i + 1))) continue;
            const bool xmm = (OPS.d[o.op] & D_R1X) != 0;

            uint32_t used = 0u, peek[4], npeek = 0u, k = i;
            int32_t need = 8; // bytes on the stack above and including the value
            bool ok = true, found = false;
            uint32_t lowest = i;  // jumps must stay inside [k, i]
            while (ok && k > cs && i - k < FAR) {
                k--;
                const IrOp p = ops[k];
                if (p.op == IR_NOP) continue;
                if (arg) {
                    if ((OPS.d[p.op] & D_STORE) && p.r1 == RBP && p.imm == o.imm) {
                        const uint8_t want = o.op == IR_MOV_RM64 ? IR_MOV_MR64 : o.op == IR_MOVSD_XM ? IR_MOVSD_MX : IR_MOVSS_MX;
                        found = ok = p.aux == ARG_TEMP && p.op == want && !has_segment(p);
                        break;
                    }
                    if (p.op == IR_CALL_SYM || p.op == IR_CALL_R64) { ok = false; break; }
                } else {
                    if (p.op == IR_PUSH) {
                        need -= 8;
                        if (need == 0) { found = pop; ok = found; break; }
                    } else if (p.op == IR_POP) need += 8;
                    else if (p.r1 == RSP && p.op == IR_SUB_RI64) {
                        need -= (int32_t)p.imm;
                        if (need <= 0) { ok = false; break; }
                    } else if (p.r1 == RSP && p.op == IR_ADD_RI64) need += (int32_t)p.imm;
                    else if (popx && need == 8 && p.op == IR_MOVSD_MX && p.r1 == RSP && p.imm == 0 && k > cs &&
                             ops[k - 1].op == IR_SUB_RI64 && ops[k - 1].r1 == RSP && ops[k - 1].imm == 8) {
                        k--;
                        found = true;
                        break;
                    } else if ((OPS.d[p.op] & D_MEM) && ((OPS.d[p.op] & D_STORE) ? p.r1 : p.r2) == RSP) {
                        const int32_t at = (int32_t)p.imm;
                        if (at >= need - 8) {
                            if (pop && p.op == IR_MOV_RM64 && at == need - 8 && npeek < 4u) peek[npeek++] = k;
                            else { ok = false; break; }
                        }
                    } else if (op_rw(p).wr & bit(RSP)) { ok = false; break; }
                }
                if (is_jump(p.op)) {
                    if ((uint32_t)p.imm > i) { ok = false; break; }
                    if ((uint32_t)p.imm < lowest) lowest = (uint32_t)p.imm;
                }
                const RegUse u = op_rw(p);
                used |= (u.rd | u.wr) & ~bit(RSP);
            }
            if (!ok || !found || lowest < k) continue;
            if (pop) { // the address of a local variable or a constant: make it again where it is needed
                uint32_t q = k;
                while (q > cs && !is_target(q) && ops[q - 1u].op == IR_NOP) q--;
                const IrOp v = (q > cs && !is_target(q)) ? ops[q - 1u] : IrOp{IR_NOP, 0, 0, 0, 0, 0};
                const bool local = v.op == IR_LEA && v.r2 == RBP && !(v.aux & MEM_INDEX) && !has_segment(v);
                const bool number = v.op == IR_MOV_RI64 && v.imm != 0;
                if ((local || number) && v.r1 == ops[k].r1) {
                    auto again = [&](uint32_t at, uint8_t r) { put(at, {v.op, r, v.r2, ops[at].flags, v.aux, v.imm}); };
                    erase(k);
                    again(i, o.r1);
                    for (uint32_t e = 0; e < npeek; e++) again(peek[e], ops[peek[e]].r1);
                    continue;
                }
            }
            const uint32_t from = popx ? k + 1u : k;
            if (arg && xmm != ((OPS.d[ops[k].op] & D_R2X) != 0)) continue;
            const uint8_t r = free_register(from, i, used, o.r1, xmm);
            if (r == NONE) continue;
            const uint8_t mv = !xmm ? IR_MOV_RR64 : (o.op == IR_MOVSS_XM) ? IR_MOVSS_RR : IR_MOVSD_RR;
            const IrOp w = ops[from];
            const uint8_t src = (w.op == IR_PUSH) ? w.r1 : w.r2;
            put(from, {mv, r, src, w.flags, 0, 0});
            put(i, {mv, o.r1, r, o.flags, 0, 0});
            if (popx) { erase(k); erase(i + 1); }
            for (uint32_t q = 0; q < npeek; q++) {
                const IrOp p = ops[peek[q]];
                put(peek[q], {IR_MOV_RR64, p.r1, r, p.flags, 0, 0});
            }
        }
        sync();
    }

    // ---- 2. Copies, constants and addresses ----

    __device__ void forget(Known& w) {
        for (auto& e : w.slot) e.size = 0;
        w.next_slot = 0;
        for (int r = 0; r < 16; r++) {
            w.cp[r] = NONE; w.xcp[r] = NONE; w.e[r].kind = 0; w.pend[r] = 0; w.cc[r] = 0;
            w.ext[r] = late ? ws.fixed_ext[r] : 0;
        }
    }
    __device__ __forceinline__ static bool holds(const Known& w, const Addr& e) {
        return e.kind == 1 || e.kind == 3 || (e.kind == 2 && (e.b == NONE || w.ver[e.b] == e.bv) && (e.x == NONE || w.ver[e.x] == e.xv));
    }
    // An older register with the same value
    __device__ __forceinline__ static uint8_t same(const Known& w, uint8_t r, bool upper) {
        const uint8_t c = w.cp[r];
        return (c != NONE && w.ver[c] == w.cpv[r] && (w.full[r] || !upper)) ? c : r;
    }
    __device__ __forceinline__ bool replace(Known& w, uint8_t& r, bool upper, uint32_t i) {
        const uint8_t c = same(w, r, upper);
        if (c == r) return false;
        extend(bit(c), upper, i);
        r = c;
        return true;
    }
    __device__ __forceinline__ bool replacex(Known& w, uint8_t& r, uint32_t i) {
        const uint8_t c = w.xcp[r];
        if (c == NONE || w.xver[c] != w.xcpv[r]) return false;
        extend(bit(c + 16u), false, i);
        r = c;
        return true;
    }
    // Before the local variables get registers, only plain [rbp + c] is allowed: it must stay visible which
    // variable is used.
    __device__ __forceinline__ bool allowed(uint8_t b, uint8_t x) const { return late || b != RBP || x == NONE; }

    // Simplifies the address of a memory operand.
    __device__ __noinline__ bool fold_address(Known& w, IrOp& o, uint32_t i, uint32_t out) {
        const uint32_t d = OPS.d[o.op];
        const bool lea = o.op == IR_LEA, store = (d & D_STORE) != 0;
        uint8_t b = store ? o.r1 : o.r2;
        uint8_t x = (o.aux & MEM_INDEX) ? index_reg(o.aux) : NONE, s = (uint8_t)((o.aux >> 4) & 3u);
        if (x == NONE) s = 0;
        if ((o.aux & MEM_SYMBOL) || b == RSP || (b == RBP && (x == NONE || !late))) return false;
        int64_t c = (int64_t)o.imm;
        bool any = false;
        for (int round = 0; round < 6; round++) {
            const Addr& eb = w.e[b];
            if (eb.kind == 3 && b != RBP && x == NONE && !lea && fits32(c + eb.c) && (passes & 256u)) {
                if (store) o.r1 = 0; else o.r2 = 0;
                o.imm = (uint64_t)(c + eb.c);
                o.aux = mem_symbol(eb.bv | ((uint32_t)eb.xv << 16), eb.s);
                return true;
            }
            if (b != RBP && eb.kind == 2 && holds(w, eb) && fits32(c + eb.c)) {
                uint8_t nb = eb.b, nx = eb.x, ns = eb.s;
                bool good = true;
                if (nx != NONE && x != NONE) {
                    if (nb == NONE && s == 0) { nb = x; }                                  // x + (y << s)
                    else good = false;
                } else if (nx == NONE) { nx = x; ns = s; }
                if (nb == NONE) {
                    if (ns == 0) { nb = nx; nx = NONE; }
                    else if (ns == 1) { nb = nx; ns = 0; }
                    else good = false;
                }
                if (good && allowed(nb, nx) && !(lea && !late && nb == RBP)) {
                    b = nb; x = nx; s = nx == NONE ? 0 : ns; c += eb.c; any = true;
                    continue;
                }
            }
            if (b != RBP) {
                const uint8_t cb = same(w, b, true);
                if (cb != b) { b = cb; any = true; continue; }
            }
            if (x != NONE) {
                const Addr& ex = w.e[x];
                if (ex.kind == 2 && holds(w, ex)) {
                    if (ex.b == NONE && ex.x != NONE && s + ex.s <= 3 && fits32(c + (ex.c << s))) {
                        c += ex.c << s; s = (uint8_t)(s + ex.s); x = ex.x; any = true;
                        continue;
                    }
                    if (ex.b != NONE && ex.b != RBP && ex.x == NONE && fits32(c + (ex.c << s))) {
                        c += ex.c << s; x = ex.b; any = true;
                        continue;
                    }
                }
                if (ex.kind == 1 && fits32(c + (ex.c << s)) && fits32(ex.c)) { c += ex.c << s; x = NONE; s = 0; any = true; continue; }
                const uint8_t cx = same(w, x, true);
                if (cx != x) { x = cx; any = true; continue; }
            }
            // The base was just computed by an add or lea that destroyed its own operand, and is not needed later.
            const bool gone = is_tracked(b) && ((!store && !(d & D_R1X) && o.r1 == b) || !(out & (live_lo(bit(b)) | live_hi(bit(b)))));
            if (w.pend[b] == 2 && gone && x != b && !(store && !(d & D_R2X) && o.r2 == b)) {
                const uint32_t at = w.pend_at[b];
                const IrOp p = ops[at];
                if (!(live[at] & FLAGS)) {
                    uint8_t nb = b, nx = x, ns = s;
                    int64_t nc = c;
                    bool good = true;
                    if (p.op == IR_ADD_RI64) nc += (int64_t)p.imm;
                    else if (p.op == IR_SUB_RI64) nc -= (int64_t)p.imm;
                    else { // lea
                        nb = p.r2; nc += (int64_t)p.imm;
                        if (p.aux & MEM_INDEX) {
                            if (x != NONE) good = false;
                            nx = index_reg(p.aux); ns = (uint8_t)((p.aux >> 4) & 3u);
                            if (nx != b && w.ver[nx] != w.e[b].xv) good = false;
                        }
                        if (nb != b && w.ver[nb] != w.e[b].bv) good = false;
                    }
                    if (good && fits32(nc) && allowed(nb, nx) && !(lea && !late && nb == RBP)) {
                        erase(at);
                        w.pend[b] = 0;
                        b = nb; x = nx; s = nx == NONE ? 0 : ns; c = nc; any = true;
                        // Its operands must now survive until here; the old value of b is one of them.
                        extend_over(bit(b) | (x != NONE ? bit(x) : 0u), at, i);
                        continue;
                    }
                }
            }
            break;
        }
        if (!any) return false;
        if (store) o.r1 = b; else o.r2 = b;
        o.imm = (uint64_t)c;
        o.aux = x == NONE ? 0u : mem_index(x, s);
        extend(bit(b), true, i);
        if (x != NONE) extend(bit(x), true, i);
        return true;
    }
    __device__ __noinline__ void extend_over(uint32_t regs, uint32_t from, uint32_t to) {
        const uint32_t m = live_lo(regs) | live_hi(regs);
        for (uint32_t k = from; k < to; k++) live[k] |= m;
        extend(regs, true, from);
    }

    // Writes r1 = address as a lea, if x86 can express it.
    __device__ __noinline__ bool make_lea(IrOp& o, uint8_t b, uint8_t x, uint8_t s, int64_t c) {
        if (b == NONE) {
            if (x == NONE) return false;
            if (s == 0) { b = x; x = NONE; } else if (s == 1) { b = x; s = 0; } else return false;
        }
        if (!fits32(c) || b == RSP || (!late && (b == RBP || x == RBP))) return false;
        if (x == RBP) { if (s) return false; x = b; b = RBP; }
        o.op = IR_LEA; o.r2 = b; o.imm = (uint64_t)c; o.aux = x == NONE ? 0u : mem_index(x, s);
        return true;
    }

    // Turns a load from a stack slot into a copy of the register that still has the value.
    __device__ __noinline__ bool load_known(Known& w, IrOp& o, int32_t at, uint32_t i) {
        const uint32_t kind = access_kind(o.op);
        const bool x = (kind & (A_LF64 | A_LF32)) != 0;
        const int32_t size = access_size(kind);
        if (kind == A_OTHER) return false;
        for (const auto& e : w.slot) {
            if (e.at != at || (e.reg >= 16u) != x || (x ? e.size != size : e.size < size)) continue;
            const uint8_t r = e.reg & 15u;
            if ((x ? w.xver[r] : w.ver[r]) != e.ver) continue;
            extend(bit(e.reg), size == 8, i);
            o.op = kind == A_L64 ? IR_MOV_RR64 : kind == A_LS32 ? IR_MOVSXD_RR : kind == A_LZ32 ? IR_MOV_RR32 :
                   kind == A_LS8 ? IR_MOVSX_RR8 : kind == A_LZ8 ? IR_MOVZX_RR8 : kind == A_LS16 ? IR_MOVSX_RR16 :
                   kind == A_LZ16 ? IR_MOVZX_RR16 : kind == A_LF64 ? IR_MOVSD_RR : IR_MOVSS_RR;
            o.r2 = r; o.imm = 0; o.aux = 0;
            return true;
        }
        return false;
    }

    // The result of an operation that changes r1, if r1 is the constant a
    __device__ static bool compute(const IrOp& o, int64_t a, int64_t& v) {
        const uint64_t u = (uint64_t)a;
        const uint32_t l = (uint32_t)a, c = o.r2;
        switch (o.op) {
            case IR_NOT64: v = ~a; return true;
            case IR_NEG64: v = (int64_t)(0u - u); return true;
            case IR_NOT32: v = (int64_t)(uint32_t)~l; return true;
            case IR_NEG32: v = (int64_t)(uint32_t)(0u - l); return true;
            case IR_SHL_I64: v = (int64_t)(u << (c & 63u)); return true;
            case IR_SHR_I64: v = (int64_t)(u >> (c & 63u)); return true;
            case IR_SAR_I64: v = a >> (c & 63u); return true;
            case IR_SHL_I32: v = (int64_t)(uint32_t)(l << (c & 31u)); return true;
            case IR_SHR_I32: v = (int64_t)(l >> (c & 31u)); return true;
            case IR_SAR_I32: v = (int64_t)(uint32_t)((int32_t)l >> (c & 31u)); return true;
            case IR_OR_RI64: v = a | (int64_t)o.imm; return true;
            case IR_XOR_RI64: v = a ^ (int64_t)o.imm; return true;
            case IR_OR_RI32: v = (int64_t)(l | (uint32_t)o.imm); return true;
            case IR_XOR_RI32: v = (int64_t)(l ^ (uint32_t)o.imm); return true;
            default: return false;
        }
    }

    __device__ __noinline__ void forward() {
        if (cs < ce) {
            Known w;
            for (int r = 0; r < 16; r++) w.ver[r] = w.xver[r] = 0;
            w.fver = 0;
            forget(w);
            // This piece may start in the middle of a statement, where fixed_ext does not hold yet.
            for (int r = 0; r < 16; r++) w.ext[r] = 0;
            for (uint32_t i = cs; i < ce; i++) forward_op(w, i);
        }
        sync();
    }

    // (x >> r) | (x << (bits - r)), computed in o.r1 and o.r2 just before operation i: one rotation instead
    __device__ __noinline__ bool rotation(Known& w, uint32_t i, IrOp& o) {
        const uint8_t a = o.r1, b = o.r2;
        const bool wide = o.op == IR_OR_RR64;
        if (a == b || a == RSP || a == RBP || !is_tracked(b) || (live[i] & (FLAGS | live_lo(bit(b)) | live_hi(bit(b))))) return false;
        constexpr uint32_t NOT_YET = UINT32_MAX;
        uint32_t shift[2] = {NOT_YET, NOT_YET}, move[2] = {NOT_YET, NOT_YET}, first = NOT_YET;
        bool in_place = false;
        for (uint32_t k = i; k > cs && !is_target(k);) {
            const IrOp q = ops[--k];
            if (q.op == IR_NOP) continue;
            if (q.r1 != a && q.r1 != b) return false;
            const int t = q.r1 == b;
            if (move[t] != NOT_YET) return false;
            if (shift[t] == NOT_YET) {
                const bool right = q.op == (wide ? IR_SHR_I64 : IR_SHR_I32), left = q.op == IR_SHL_I64 || (!wide && q.op == IR_SHL_I32);
                if (!right && !left) return false;
                shift[t] = k;
                continue;
            }
            const bool copy = q.op == IR_MOV_RR64 || (!wide && q.op == IR_MOV_RR32);
            const bool load = q.op == (wide ? IR_MOV_RM64 : IR_MOV_RM32) && q.r2 == RBP && !(q.aux & MEM_INDEX) && !has_segment(q);
            if (!copy && !load) return false;
            move[t] = k;
            if (copy && q.r2 == (t ? a : b)) { // the other one is the value itself
                if (shift[!t] == NOT_YET || move[!t] != NOT_YET) return false;
                in_place = true; first = k;
                break;
            }
            if (move[!t] == NOT_YET) continue;
            const IrOp p = ops[move[!t]];
            if (load ? (p.op != q.op || p.r2 != q.r2 || p.imm != q.imm || p.aux != q.aux || has_segment(p))
                     : ((OPS.d[p.op] & D_MEM) || p.r2 != q.r2)) return false;
            first = k;
            break;
        }
        if (first == NOT_YET) return false;
        const IrOp x = ops[shift[0]], y = ops[shift[1]];
        const bool xr = x.op == IR_SHR_I64 || x.op == IR_SHR_I32, yr = y.op == IR_SHR_I64 || y.op == IR_SHR_I32;
        if (xr == yr || (uint32_t)x.r2 + y.r2 != (wide ? 64u : 32u) || x.r2 == 0 || y.r2 == 0) return false;
        erase(shift[0]); erase(shift[1]);
        if (in_place && move[1] != NOT_YET) erase(first); // mov b, a
        else {
            const uint32_t other = move[0] == first ? move[1] : move[0];
            if (other != NOT_YET) erase(other);
            ops[first].r1 = a;
        }
        for (uint32_t k = first; k < i; k++) live[k] |= live_lo(bit(a)) | live_hi(bit(a));
        o = IrOp{wide ? IR_ROR_I64 : IR_ROR_I32, a, xr ? x.r2 : y.r2, o.flags, 0, 0};
        w.ver[b]++; w.cp[b] = NONE; w.e[b].kind = 0; w.ext[b] = 0; w.pend[b] = 0; w.cc[b] = 0;
        w.pend[a] = 0;
        return true;
    }

    // Division by a constant: multiply by 2^p / d and shift instead.
    __device__ __noinline__ bool divide(Known& w, IrOp& o, uint32_t i, uint32_t out) {
        const bool wide = o.op == IR_IDIV64 || o.op == IR_DIV64, is_signed = o.op == IR_IDIV64 || o.op == IR_IDIV32;
        const uint8_t r = o.r1;
        const int64_t c = wide ? w.e[r].c : is_signed ? (int64_t)(int32_t)w.e[r].c : (int64_t)(uint32_t)w.e[r].c;
        if (c < 2 || c > (int64_t)DIV_MAX || !is_tracked(r) || r == RAX || r == RDX || (out & (live_lo(bit(r)) | live_hi(bit(r))))) return false;
        const bool quotient = (out & (live_lo(bit(RAX)) | live_hi(bit(RAX)))) != 0, rest = (out & (live_lo(bit(RDX)) | live_hi(bit(RDX)))) != 0;
        if (quotient == rest) return false;
        if (!is_signed) { if (w.e[RDX].kind != 1 || w.e[RDX].c != 0) return false; }
        else { // RDX must be the sign of RAX
            uint32_t k = i;
            for (;;) {
                if (k == cs || is_target(k)) return false;
                const IrOp q = ops[--k];
                if (q.op == (wide ? IR_CQO : IR_CDQ)) break;
                if (q.op != IR_NOP && (op_rw(q).wr & (bit(RAX) | bit(RDX)))) return false;
            }
        }
        const uint32_t d = (uint32_t)c, up = 32u - (uint32_t)__clz(d - 1u); // 2^(up-1) < d <= 2^up
        uint32_t shift = up;
        uint64_t factor = 0;
        if (d & (d - 1u)) {
            const uint32_t p = wide ? (is_signed ? 63u : 64u) + up : is_signed ? 31u + up : 64u;
            uint64_t rem = 0; // 2^p / d, 32 bits at a time; the part above 2^64 is not needed
            for (int part = 2; part >= 0; part--) {
                const uint64_t v = (rem << 32) | (p / 32u == (uint32_t)part ? 1u << (p & 31u) : 0u);
                factor = (factor << 32) | (uint32_t)(v / d);
                rem = v % d;
            }
            factor++;
            shift = wide ? (is_signed ? p - 64u : up - 1u) : is_signed ? p : 0u;
        }
        o = IrOp{IR_DIV_CONST, r, (uint8_t)(shift | (rest ? 128u : 0u)), o.flags, d | (wide ? DIV_WIDE : 0u) | (is_signed ? DIV_SIGNED : 0u), factor};
        return true;
    }

    struct Result { // what is known about the result of an operation
        uint8_t ncp = NONE, next = 0, npend = 0;
        bool    nfull = false;
        Addr    ne{0, NONE, NONE, 0, 0, 0, 0};
    };

    // forward() is split into several functions on purpose. In one piece, ptxas (CUDA 12.8) runs out of registers for
    // the threads that wait for each other (B0-B15) and borrows one that other threads of the warp are using. Then
    // threads can pass a barrier without the rest of their warp, and the kernel hangs. tests/win64/check_kernels.py
    // looks for this in the finished program.

    // Replaces o by something simpler. False: nothing is left of it.
    __device__ __noinline__ bool simplify_op(Known& w, uint32_t i, IrOp& o, const uint32_t d, const uint32_t out, Result& f, bool& changed) {
        const bool flags_free = !(out & FLAGS);
        uint8_t &ncp = f.ncp, &next = f.next, &npend = f.npend;
        bool& nfull = f.nfull;
        Addr& ne = f.ne;
        auto set_const = [&](uint8_t r, int64_t c) -> bool {
            if (c == 0 && !flags_free) return false;
            o.op = IR_MOV_RI64; o.r1 = r; o.r2 = 0; o.aux = 0; o.imm = (uint64_t)c;
            changed = true;
            ne.kind = 1; ne.c = c; next = ext_of_const(c);
            return true;
        };
        auto copy_facts = [&](uint8_t s) {
            ncp = s; nfull = true; next = w.ext[s];
            if (holds(w, w.e[s]) && w.e[s].b != o.r1 && w.e[s].x != o.r1) ne = w.e[s];
        };
        auto address_facts = [&](uint8_t b, uint8_t x, uint8_t s, int64_t c) {
            if (b == o.r1 || x == o.r1) return;
            if (!allowed(b, x)) return;
            ne = Addr{2, b, x, s, b == NONE ? (uint16_t)0 : w.ver[b], x == NONE ? (uint16_t)0 : w.ver[x], c};
        };
        // The value of r as an address, at least "r itself"
        auto as_address = [&](uint8_t r) -> Addr {
            const Addr& e = w.e[r];
            if (e.kind == 2 && holds(w, e)) return e;
            const uint8_t c = same(w, r, true);
            return Addr{2, c, NONE, 0, w.ver[c], 0, 0};
        };
        const auto is_const = [&](uint8_t r) { return w.e[r].kind == 1; };
        // r1 = the global variable that r holds the address of, plus c
        auto set_symbol = [&](uint8_t r, int64_t c) -> bool {
            const Addr e = w.e[r];
            if (e.kind != 3 || !fits32(e.c + c)) return false;
            o.op = IR_LEA_RIP_RELOC; o.r2 = e.s; o.imm = e.bv | ((uint32_t)e.xv << 16); o.aux = (uint32_t)(int32_t)(e.c + c);
            changed = true;
            return true;
        };

        for (int again = 0; again < 3; again++) {
            const uint8_t op = o.op;
            bool repeat = false;
            int64_t value;
            if (flags_free && (d & D_R1G) && is_const(o.r1) && compute(o, w.e[o.r1].c, value) && set_const(o.r1, value)) break;
            switch (op) {
                case IR_MOV_RI64: ne.kind = 1; ne.c = (int64_t)o.imm; next = ext_of_const(ne.c); break;
                case IR_MOV_RI32: ne.kind = 1; ne.c = (int64_t)(uint32_t)o.imm; next = ext_of_const(ne.c); break;
                case IR_MOV_RR64:
                    if (o.r2 == RSP || o.r2 == RBP || o.r1 == RSP || o.r1 == RBP) break;
                    if (o.r1 == o.r2 || (same(w, o.r1, true) == o.r2)) { erase(i); return false; }
                    if (is_const(o.r2) && set_const(o.r1, w.e[o.r2].c)) break;
                    copy_facts(o.r2);
                    break;
                case IR_MOV_RR32: case IR_MOVSXD_RR: case IR_MOVSX_RR8: case IR_MOVZX_RR8: case IR_MOVSX_RR16: case IR_MOVZX_RR16: {
                    const uint8_t has = op == IR_MOV_RR32 ? X_Z32 : op == IR_MOVSXD_RR ? X_S32 : op == IR_MOVSX_RR8 ? X_S8 :
                                        op == IR_MOVZX_RR8 ? X_Z8 : op == IR_MOVSX_RR16 ? X_S16 : X_Z16;
                    if (is_const(o.r2)) {
                        const int64_t c = w.e[o.r2].c;
                        const int64_t v = op == IR_MOV_RR32 ? (int64_t)(uint32_t)c : op == IR_MOVSXD_RR ? (int64_t)(int32_t)c :
                                          op == IR_MOVSX_RR8 ? (int64_t)(int8_t)c : op == IR_MOVZX_RR8 ? (int64_t)(uint8_t)c :
                                          op == IR_MOVSX_RR16 ? (int64_t)(int16_t)c : (int64_t)(uint16_t)c;
                        if (set_const(o.r1, v)) break;
                    }
                    const bool wide = op == IR_MOV_RR32 || op == IR_MOVSXD_RR;
                    if ((w.ext[o.r2] & has) && o.r1 != RSP) { o.op = IR_MOV_RR64; changed = repeat = true; break; }
                    if (op == IR_MOV_RR32 && o.r1 == o.r2 && flags_free && !(o.flags & 1u)) {
                        uint32_t k = i;
                        while (k > cs && !is_target(k) && ops[k - 1u].op == IR_NOP) k--;
                        if (k > cs && !is_target(k) && upper_live(out, o.r1)) {
                            const IrOp q = ops[k - 1u];
                            if (q.op == IR_LEA && q.r1 == o.r1 && q.r2 == o.r1 && !(q.aux & MEM_INDEX)) {
                                erase(k - 1u);
                                w.pend[o.r1] = 0; w.e[o.r1].kind = 0;
                                o.op = IR_ADD_RI32; o.r2 = 0; o.imm = q.imm; o.aux = 0; changed = true; next = X_Z32;
                                break;
                            }
                        }
                    }
                    if (wide && !upper_live(out, o.r1)) {
                        if (o.r1 == o.r2 || same(w, o.r1, false) == o.r2) { erase(i); return false; }
                        if (op == IR_MOVSXD_RR) { o.op = IR_MOV_RR32; changed = true; }
                    }
                    next = o.op == IR_MOV_RR32 ? X_Z32 : op == IR_MOVSXD_RR ? X_S32 : op == IR_MOVSX_RR8 ? XF_S8 :
                           op == IR_MOVZX_RR8 ? XF_Z8 : op == IR_MOVSX_RR16 ? XF_S16 : XF_Z16;
                    if (wide) {
                        if (o.r1 != o.r2) ncp = o.r2;
                        else { const uint8_t c = same(w, o.r1, false); if (c != o.r1) ncp = c; }
                        nfull = false;
                    }
                    break;
                }
                case IR_MOVSXD_RM: next = X_S32; break;
                case IR_MOV_RM32: case IR_MOVD_RX: next = X_Z32; break;
                case IR_MOVSX_RM8: next = XF_S8; break;
                case IR_MOVZX_RM8: next = XF_Z8; break;
                case IR_MOVSX_RM16: next = XF_S16; break;
                case IR_MOVZX_RM16: next = XF_Z16; break;
                case IR_MOV_RIP_GOT: // on Windows also just the address, see host_coff.cpp
                    if (WIN64_ABI && o.imm < MAX_SYMBOL) ne = Addr{3, NONE, NONE, REL_SYM, (uint16_t)o.imm, (uint16_t)(o.imm >> 16), 0};
                    break;
                case IR_LEA_RIP_RELOC:
                    if (o.imm < MAX_SYMBOL) ne = Addr{3, NONE, NONE, o.r2, (uint16_t)o.imm, (uint16_t)(o.imm >> 16), (int32_t)o.aux};
                    break;
                case IR_LEA: {
                    const uint8_t x = (o.aux & MEM_INDEX) ? index_reg(o.aux) : NONE;
                    if (x == NONE && o.imm == 0 && o.r2 != RBP) { o.op = IR_MOV_RR64; o.aux = 0; changed = repeat = true; break; }
                    if (x == NONE && set_symbol(o.r2, (int64_t)o.imm)) { repeat = true; break; }
                    if (o.r1 == o.r2 || o.r1 == x) npend = 2;
                    address_facts(o.r2, x, x == NONE ? 0 : (uint8_t)((o.aux >> 4) & 3u), (int64_t)o.imm);
                    break;
                }
                case IR_ADD_RI64: case IR_SUB_RI64: {
                    if (o.r1 == RSP) break;
                    const int64_t c = op == IR_ADD_RI64 ? (int64_t)o.imm : -(int64_t)o.imm;
                    if (is_const(o.r1) && flags_free && set_const(o.r1, (int64_t)((uint64_t)w.e[o.r1].c + (uint64_t)c))) break;
                    if (!flags_free) break;
                    if (c == 0) { erase(i); return false; }
                    if (set_symbol(o.r1, c)) { repeat = true; break; }
                    const Addr e = as_address(o.r1);
                    if (e.b != o.r1 && e.x != o.r1 && fits32(e.c + c)) {
                        IrOp l = o;
                        if (make_lea(l, e.b, e.x, e.s, e.c + c)) {
                            o = l; changed = repeat = true;
                            if (e.b != NONE) extend(bit(e.b), true, i);
                            if (e.x != NONE) extend(bit(e.x), true, i);
                        } else address_facts(e.b, e.x, e.s, e.c + c);
                    } else npend = 2;
                    break;
                }
                case IR_ADD_RI32: case IR_SUB_RI32: {
                    const int64_t c = op == IR_ADD_RI32 ? (int64_t)o.imm : -(int64_t)o.imm;
                    next = X_Z32;
                    if (is_const(o.r1) && flags_free && set_const(o.r1, (int64_t)(uint32_t)(w.e[o.r1].c + c))) break;
                    if (c == 0 && flags_free) { o.op = IR_MOV_RR32; o.r2 = o.r1; o.imm = 0; changed = repeat = true; break; }
                    if (!flags_free || upper_live(out, o.r1)) break;
                    const uint8_t s = same(w, o.r1, false);
                    if (s == o.r1 || s == RBP || s == RSP) break;
                    o.op = IR_LEA; o.r2 = s; o.imm = (uint64_t)c; o.aux = 0; changed = true; next = 0;
                    extend(bit(s), false, i);
                    break;
                }
                case IR_ADD_RR64: {
                    if (o.r1 == RSP || o.r2 == RSP || o.r2 == RBP) break;
                    if (is_const(o.r2) && fits32(w.e[o.r2].c)) {
                        o.op = IR_ADD_RI64; o.imm = (uint64_t)w.e[o.r2].c; o.r2 = 0; changed = repeat = true;
                        break;
                    }
                    if (!flags_free || o.r1 == o.r2) break;
                    const uint8_t a = o.r1, b = o.r2;
                    Addr l = as_address(a), r = as_address(b);
                    if (is_const(a) && fits32(w.e[a].c)) l = Addr{2, NONE, NONE, 0, 0, 0, w.e[a].c};
                    uint32_t drop = UINT32_MAX;
                    if (w.pend[a] == 1 && r.b != a && r.x != a) {
                        const uint8_t s = scale_of(ops[w.pend_at[a]]);
                        l = Addr{2, NONE, a, s, 0, w.ver[a], 0};
                        drop = w.pend_at[a];
                    } else if (w.pend[b] == 1 && is_tracked(b) && !(out & (live_lo(bit(b)) | live_hi(bit(b))))) {
                        const uint8_t s = scale_of(ops[w.pend_at[b]]);
                        r = Addr{2, NONE, b, s, 0, w.ver[b], 0};
                        drop = w.pend_at[b];
                    }
                    // Too many registers: use one side as it is.
                    auto regs = [](const Addr& e) { return (e.b != NONE) + (e.x != NONE); };
                    if (regs(l) + regs(r) > 2) {
                        if (regs(r) == 2) r = Addr{2, b, NONE, 0, 0, 0, 0};
                        if (regs(l) + regs(r) > 2) l = Addr{2, a, NONE, 0, 0, 0, 0};
                    }
                    uint8_t nb = l.b, nx = l.x, ns = l.s;
                    bool good = true;
                    auto add = [&](uint8_t reg, uint8_t s) {
                        if (reg == NONE) return;
                        if (s == 0 && nb == NONE) nb = reg;
                        else if (nx == NONE) { nx = reg; ns = s; }
                        else if (nb == NONE && ns == 0) { nb = nx; nx = reg; ns = s; }
                        else good = false;
                    };
                    add(r.b, 0); add(r.x, r.s);
                    const int64_t c = l.c + r.c;
                    if (drop == UINT32_MAX && c == 0 && ((nb == a && nx == b) || (nb == b && nx == a)) && ns == 0) break;
                    IrOp q = o;
                    if (good && make_lea(q, nb, nx, nx == NONE ? 0 : ns, c)) {
                        if (drop != UINT32_MAX) {
                            if (live[drop] & FLAGS) break;
                            const uint8_t self = ops[drop].r1;
                            erase(drop);
                            extend_over(bit(self), drop, i);
                        }
                        o = q; changed = repeat = true;
                        extend(bit(o.r2), true, i);
                        if (o.aux & MEM_INDEX) extend(bit(index_reg(o.aux)), true, i);
                    }
                    break;
                }
                case IR_ADD_RR32: {
                    next = X_Z32;
                    if (is_const(o.r2)) {
                        o.op = IR_ADD_RI32; o.imm = (uint64_t)(int64_t)(int32_t)w.e[o.r2].c; o.r2 = 0; changed = repeat = true;
                        break;
                    }
                    if (!flags_free || upper_live(out, o.r1) || o.r1 == o.r2) break;
                    const uint8_t s = same(w, o.r1, false);
                    if (s == o.r1 || s == RBP || s == RSP || o.r2 == RSP || o.r2 == RBP) break;
                    o.op = IR_LEA; o.aux = mem_index(o.r2, 0); o.r2 = s; o.imm = 0; changed = true; next = 0;
                    extend(bit(s), false, i);
                    break;
                }
                case IR_SUB_RR64: case IR_AND_RR64: case IR_OR_RR64: case IR_XOR_RR64: case IR_CMP_RR64:
                    if (o.r1 == o.r2 && op == IR_XOR_RR64) { ne.kind = 1; ne.c = 0; next = ext_of_const(0); break; }
                    if (is_const(o.r2) && fits32(w.e[o.r2].c) && o.r1 != RSP) {
                        o.op = op == IR_SUB_RR64 ? IR_SUB_RI64 : op == IR_AND_RR64 ? IR_AND_RI64 : op == IR_OR_RR64 ? IR_OR_RI64 :
                               op == IR_XOR_RR64 ? IR_XOR_RI64 : IR_CMP_RI64;
                        o.imm = (uint64_t)w.e[o.r2].c; o.r2 = 0; changed = repeat = true;
                    } else if (op == IR_OR_RR64 && rotation(w, i, o)) changed = true;
                    break;
                case IR_SUB_RR32: case IR_AND_RR32: case IR_OR_RR32: case IR_XOR_RR32: case IR_CMP_RR32:
                    next = X_Z32;
                    if (o.r1 == o.r2 && op == IR_XOR_RR32) { ne.kind = 1; ne.c = 0; next = ext_of_const(0); break; }
                    if (is_const(o.r2)) {
                        o.op = op == IR_SUB_RR32 ? IR_SUB_RI32 : op == IR_AND_RR32 ? IR_AND_RI32 : op == IR_OR_RR32 ? IR_OR_RI32 :
                               op == IR_XOR_RR32 ? IR_XOR_RI32 : IR_CMP_RI32;
                        o.imm = (uint64_t)(int64_t)(int32_t)w.e[o.r2].c; o.r2 = 0; changed = repeat = true;
                    } else if (op == IR_OR_RR32 && rotation(w, i, o)) changed = true;
                    break;
                case IR_AND_RI64: case IR_AND_RI32: {
                    const int64_t m = (int64_t)o.imm;
                    if (flags_free && (op == IR_AND_RI32 ? (uint32_t)m == ~0u : m == -1)) { // changes nothing, or clears the upper half
                        if (op == IR_AND_RI64) { erase(i); return false; }
                        o.op = IR_MOV_RR32; o.r2 = o.r1; o.imm = 0; changed = repeat = true;
                        break;
                    }
                    if (is_const(o.r1) && flags_free) {
                        const int64_t v = w.e[o.r1].c & m;
                        if (set_const(o.r1, op == IR_AND_RI32 ? (int64_t)(uint32_t)v : v)) break;
                    }
                    if (op == IR_AND_RI32) next = X_Z32;
                    if (m >= 0) next |= ext_of_const(m) & (X_Z8 | X_Z16 | X_Z32 | X_S8 | X_S16 | X_S32);
                    break;
                }
                case IR_OR_RI32: case IR_XOR_RI32: case IR_NEG32: case IR_NOT32: case IR_SHL_I32: case IR_SHR_I32:
                case IR_SAR_I32: case IR_BSWAP32: case IR_ROR_I32:
                    next = X_Z32;
                    break;
                case IR_IMUL_RR32: {
                    next = X_Z32;
                    if (!is_const(o.r2) || !flags_free) break;
                    const uint32_t c = (uint32_t)w.e[o.r2].c;
                    if (c != 0u && !(c & (c - 1u))) {
                        const uint8_t k = (uint8_t)(__ffs(c) - 1);
                        o.op = k ? IR_SHL_I32 : IR_MOV_RR32; o.r2 = k ? k : o.r1; changed = repeat = true;
                    } else if (!upper_live(out, o.r1)) {
                        o.op = IR_IMUL_RRI64; o.r2 = o.r1; o.imm = (uint64_t)(int64_t)(int32_t)c; changed = repeat = true;
                    }
                    break;
                }
                case IR_SHR_I64:
                    if ((w.ext[o.r1] & X_Z32) && o.r2 < 32 && flags_free) { o.op = IR_SHR_I32; changed = true; next = X_Z32; }
                    break;
                case IR_CMP_RI64: case IR_CMP_RI32: case IR_TEST_RR64: case IR_TEST_RR32: {
                    if (is_const(o.r1) && (op == IR_CMP_RI64 || op == IR_CMP_RI32 || o.r1 == o.r2)) {
                        uint32_t j = i + 1u;
                        while (j < ce && ops[j].op == IR_NOP && !is_target(j)) j++;
                        if (j < ce && !is_target(j) && ops[j].op == IR_JCC && known_cc(ops[j].r1) && !(live[j] & FLAGS)) {
                            const bool wide = op == IR_CMP_RI64 || op == IR_TEST_RR64, cmp = op == IR_CMP_RI64 || op == IR_CMP_RI32;
                            if (holds_cc(ops[j].r1, (uint64_t)w.e[o.r1].c, cmp ? o.imm : 0u, wide)) ops[j].op = IR_JMP;
                            else erase(j);
                            erase(i);
                            return false;
                        }
                    }
                    // setcc r; test r, r; jne  ->  jcc
                    const uint8_t r = o.r1;
                    if ((op == IR_TEST_RR64 || op == IR_TEST_RR32) ? o.r2 != r : o.imm != 0) break;
                    if (!(w.cc[r] & 128u) || w.ccv[r] != w.fver) break;
                    uint32_t j = i + 1;
                    while (j < ce && ops[j].op == IR_NOP && !is_target(j)) j++;
                    if (j >= ce || is_target(j) || (live[j] & FLAGS)) break;
                    IrOp t = ops[j];
                    if ((t.op != IR_JCC && t.op != IR_SETCC) || (t.r1 != CC_E && t.r1 != CC_NE)) break;
                    t.r1 = (uint8_t)((w.cc[r] & 15u) ^ (t.r1 == CC_E ? 1u : 0u));
                    put(j, t);
                    erase(i);
                    for (uint32_t k = j; k-- > cs;) {
                        if (ops[k].op != IR_NOP && op_rw(ops[k]).fw) { live[k] |= FLAGS; break; }
                        live[k] |= FLAGS;
                    }
                    return false;
                }
                case IR_IMUL_RR64:
                    if (is_const(o.r2) && fits32(w.e[o.r2].c)) {
                        o.op = IR_IMUL_RRI64; o.imm = (uint64_t)w.e[o.r2].c; o.r2 = o.r1; changed = repeat = true;
                    }
                    break;
                case IR_IMUL_RRI64: {
                    const int64_t c = (int64_t)o.imm;
                    if (!flags_free) break;
                    if (is_const(o.r2) && set_const(o.r1, (int64_t)((uint64_t)w.e[o.r2].c * (uint64_t)c))) break;
                    if (c == 1) { o.op = IR_MOV_RR64; o.imm = 0; changed = repeat = true; break; }
                    if (c <= 0 || (c & (c - 1))) break;
                    const uint8_t k = (uint8_t)(__ffsll(c) - 1);
                    const uint8_t s = same(w, o.r2, true);
                    if (k <= 3) address_facts(NONE, s, k, 0);
                    if (o.r1 == o.r2) { o.op = IR_SHL_I64; o.r2 = k; o.imm = 0; changed = true; if (k <= 3) npend = 1; }
                    break;
                }
                case IR_IDIV64: case IR_DIV64: case IR_IDIV32: case IR_DIV32:
                    if ((passes & 512u) && is_const(o.r1) && divide(w, o, i, out)) changed = true;
                    break;
                case IR_SHL_I64:
                    if (o.r2 >= 1 && o.r2 <= 3 && flags_free) {
                        const uint8_t s = same(w, o.r1, true);
                        address_facts(NONE, s, o.r2, 0);
                        npend = 1;
                    }
                    break;
                case IR_SHL_CL64: case IR_SHR_CL64: case IR_SAR_CL64: case IR_SHL_CL32: case IR_SHR_CL32: case IR_SAR_CL32: {
                    const bool wide = op == IR_SHL_CL64 || op == IR_SHR_CL64 || op == IR_SAR_CL64;
                    if (!wide) next = X_Z32;
                    if (!is_const(RCX) || !flags_free || o.r1 == RCX) break;
                    const uint8_t k = (uint8_t)(w.e[RCX].c & (wide ? 63 : 31));
                    if (k == 0) { if (wide) { erase(i); return false; } break; }
                    o.op = op == IR_SHL_CL64 ? IR_SHL_I64 : op == IR_SHR_CL64 ? IR_SHR_I64 : op == IR_SAR_CL64 ? IR_SAR_I64 :
                           op == IR_SHL_CL32 ? IR_SHL_I32 : op == IR_SHR_CL32 ? IR_SHR_I32 : IR_SAR_I32;
                    o.r2 = k; changed = repeat = true;
                    break;
                }
                case IR_MOVSD_RR: case IR_MOVSS_RR:
                    if (o.r1 == o.r2 || (w.xcp[o.r1] == o.r2 && w.xver[o.r2] == w.xcpv[o.r1])) { erase(i); return false; }
                    ncp = o.r2;
                    break;
            }
            if (!repeat) break;
            ncp = NONE; next = 0; npend = 0; nfull = false; ne.kind = 0;
        }
        return true;
    }

    __device__ __noinline__ void forward_op(Known& w, uint32_t i) {
        IrOp o = ops[i];
        if (o.flags & 1u) forget(w);
        if (o.op == IR_NOP) return;
        const uint32_t out = live[i];
        const bool flags_free = !(out & FLAGS);
        bool changed = false;
        uint32_t d = OPS.d[o.op];

        int32_t at = 0, span = 0;
        bool own = sorted && o.op != IR_LEA && stack_access(o, at, span) && !span;
        if (own) {
            const int s = slot_of(at, false);
            own = s >= 0 && tab.reg[s] == PRIVATE;
        }
        if (own && !(d & D_STORE) && load_known(w, o, at, i)) { changed = true; own = false; d = OPS.d[o.op]; }
        if ((d & D_MEM) && !has_segment(o)) changed |= fold_address(w, o, i, out);
        if (!(d & D_SPECIAL)) {
            const bool up = (d & D_R1W) && (d & D_R1G) && upper_live(out, o.r1);
            const bool zero_idiom = (o.op == IR_XOR_RR64 || o.op == IR_XOR_RR32 || o.op == IR_PXOR_XX) && o.r1 == o.r2;
            if ((d & D_R2G) && !(d & D_R2W) && !zero_idiom && (!(d & D_MEM) || (d & D_STORE)))
                changed |= replace(w, o.r2, (d & D_HI2) || ((d & D_HI2D) && up), i);
            if ((d & D_R1G) && (d & D_R1R) && !(d & D_R1W) && !(d & D_MEM)) changed |= replace(w, o.r1, (d & D_HI1) != 0, i);
            if ((d & D_R2X) && !zero_idiom) changed |= replacex(w, o.r2, i);
            if ((d & D_R1X) && (d & D_R1R) && !(d & D_R1W)) changed |= replacex(w, o.r1, i);
        }

        Result f;
        if (!simplify_op(w, i, o, d, out, f, changed)) return;
        const uint8_t ncp = f.ncp, next = f.next, npend = f.npend;
        const bool nfull = f.nfull;
        const Addr ne = f.ne;
        if (changed) put(i, o);

        const RegUse u = op_rw(o);
        for (uint32_t m = u.rd & 0xFFFFu; m; m &= m - 1u) w.pend[__ffs(m) - 1] = 0;
        for (uint32_t m = u.wr; m; m &= m - 1u) {
            const uint32_t r = __ffs(m) - 1;
            if (r >= 16u) { w.xver[r - 16u]++; w.xcp[r - 16u] = NONE; continue; }
            w.ver[r]++; w.cp[r] = NONE; w.e[r].kind = 0; w.pend[r] = 0; w.cc[r] = 0; w.ext[r] = 0;
        }
        if (u.fw) w.fver++;
        // An operation before a jump may not move behind it: the other side can need its result as well.
        if (is_jump(o.op) || !goes_on(o.op) || o.op == IR_JMP_TABLE) for (auto& p : w.pend) p = 0;
        d = OPS.d[o.op];
        if (own) {
            const bool store = (d & D_STORE) != 0, x = (d & (store ? D_R2X : D_R1X)) != 0;
            if (store) for (auto& e : w.slot) if (e.at == at) e.size = 0;
            const uint8_t r = store ? o.r2 : o.r1;
            auto& e = w.slot[w.next_slot++ & 7u];
            e.at = at; e.reg = (uint8_t)(r + (x ? 16 : 0)); e.ver = x ? w.xver[r] : w.ver[r];
            e.size = (uint8_t)access_size(access_kind(o.op));
        }
        if (o.op == IR_SETCC) {
            w.ext[o.r2] |= XF_Z8;
            w.cc[o.r2] = (uint8_t)(128u | o.r1); w.ccv[o.r2] = w.fver;
        } else if (o.op == IR_MOVSD_RR || o.op == IR_MOVSS_RR) {
            w.xcp[o.r1] = ncp; w.xcpv[o.r1] = w.xver[ncp];
        } else if ((d & D_R1W) && (d & D_R1G) && !(d & D_SPECIAL)) {
            const uint8_t r = o.r1;
            w.ext[r] |= next;
            if (ncp != NONE && ncp != r) { w.cp[r] = ncp; w.cpv[r] = w.ver[ncp]; w.full[r] = nfull; }
            w.e[r] = ne;
            if (npend) {
                w.pend[r] = npend; w.pend_at[r] = i;
                if (npend == 2 && o.op == IR_LEA) { // versions of its other operand
                    const uint8_t x = (o.aux & MEM_INDEX) ? index_reg(o.aux) : NONE;
                    w.e[r].kind = 0;
                    w.e[r].bv = w.ver[o.r2];
                    w.e[r].xv = x == NONE ? (uint16_t)0 : w.ver[x];
                }
            }
        }
    }
    __device__ __forceinline__ static uint8_t scale_of(const IrOp& o) { return o.r2; } // shl

    // ---- Values that were computed or read before ----

    // Every value gets a number: a hash of the operation and the numbers of its operands. Equal numbers mean equal
    // values. With 64 bits, two different ones in the same piece of code do not meet in practice.
    __device__ __forceinline__ static uint64_t mix(uint64_t a, uint64_t b) {
        // a is spread over all bits before b joins it: both are often small numbers.
        uint64_t h = (a + 1u) * 0x9E3779B97F4A7C15ULL;
        h = ((h ^ (h >> 32)) + b) * 0xFF51AFD7ED558CCDULL;
        h = (h ^ (h >> 32)) * 0xC4CEB9FE1A85EC53ULL;
        return h ^ (h >> 29);
    }
    // The value of a register after reading only a part of v
    __device__ __forceinline__ static uint64_t part_of(uint32_t kind, uint64_t v) { return kind == A_L64 ? v : mix(0x50415254u + kind, v); }
    __device__ __forceinline__ static uint32_t part_kind(uint8_t op) {
        return op == IR_MOVSXD_RR ? A_LS32 : op == IR_MOV_RR32 ? A_LZ32 : op == IR_MOVSX_RR8 ? A_LS8 : op == IR_MOVZX_RR8 ? A_LZ8 :
               op == IR_MOVSX_RR16 ? A_LS16 : op == IR_MOVZX_RR16 ? A_LZ16 : 0u;
    }
    __device__ __forceinline__ static uint8_t part_op(uint32_t kind) {
        return kind == A_L64 ? IR_MOV_RR64 : kind == A_LS32 ? IR_MOVSXD_RR : kind == A_LZ32 ? IR_MOV_RR32 : kind == A_LS8 ? IR_MOVSX_RR8 :
               kind == A_LZ8 ? IR_MOVZX_RR8 : kind == A_LS16 ? IR_MOVSX_RR16 : IR_MOVZX_RR16;
    }

    struct InMemory { uint64_t base, value; int32_t disp; uint8_t size; bool own; }; // own: only this function can reach it
    struct Made { uint64_t value; uint32_t at; };
    struct Values {
        uint64_t reg[16], next;
        InMemory mem[12];
        Made     made[12];
        uint32_t num_mem, num_made, next_mem, next_made;
    };
    static constexpr uint32_t COPY = 0x0Eu; // in IrOp::flags: also put the value into free_gpr(number - 1)

    __device__ static uint64_t new_value(Values& w) { return mix(0x4E4557u, ++w.next); }
    __device__ static uint8_t find_value(const Values& w, uint64_t v, uint8_t first) {
        if (w.reg[first] == v) return first;
        for (uint8_t r = 0; r < 16; r++) if (r != RSP && r != RBP && w.reg[r] == v) return r;
        return NONE;
    }

    // Replaces repeated work by copies. Where the first result is overwritten in between, insert_copies() keeps it.
    __device__ __noinline__ void reuse_values() {
        Values w;
        w.next = 0;
        uint32_t copies = (room - n) / W; // new operations this lane may ask for
        auto forget_all = [&]() {
            for (auto& r : w.reg) r = new_value(w);
            w.num_mem = w.num_made = w.next_mem = w.next_made = 0u;
        };
        forget_all();
        for (uint32_t i = cs; i < ce; i++) {
            if (is_target(i)) forget_all();
            IrOp o = ops[i];
            if (o.op == IR_NOP) continue;
            const uint32_t d = OPS.d[o.op];
            const RegUse u = op_rw(o);
            const uint32_t out = live[i];
            const bool mem = (d & D_MEM) && o.op != IR_LEA, store = (d & D_STORE) != 0;
            const bool pure = (d & D_R1G) && (d & D_R1W) && !(d & (D_SPECIAL | D_KEEP | D_R2X | D_R2W | D_FR)) && o.r1 != RSP && o.r1 != RBP;
            uint64_t v = 0, whole = 0;
            uint32_t kind = 0u;
            bool known = false, number = false;
            if (mem) {
                kind = access_kind(o.op);
                InMemory now{0, 0, (int32_t)o.imm, (uint8_t)access_size(kind), false};
                const uint8_t b = store ? o.r1 : o.r2;
                now.base = (o.aux & MEM_SYMBOL) ? mix(0x53594Du, o.aux) : w.reg[b];
                if (o.aux & MEM_INDEX) now.base = mix(mix(now.base, 1u + ((o.aux >> 4) & 3u)), w.reg[index_reg(o.aux)]);
                int32_t at = 0, span = 0;
                if (sorted && stack_access(o, at, span) && !span) {
                    const int s = slot_of(at, false);
                    now.own = s >= 0 && tab.reg[s] == PRIVATE;
                }
                const bool outside = maybe_volatile(o) && !now.own, segment = has_segment(o) || outside;
                // Calls use [rsp] in a fixed pattern, see simplify_calls().
                const bool gpr = !(kind & (A_OTHER | A_FP64 | A_FP32)) && !segment && (b != RSP || (o.aux & MEM_SYMBOL)) && (store || (o.r1 != RSP && o.r1 != RBP));
                if (outside) { // may be how another thread says that its data is ready
                    for (uint32_t k = 0; k < w.num_mem; k++) if (!w.mem[k].own) w.mem[k].size = 0;
                } else if (store) {
                    for (uint32_t k = 0; k < w.num_mem; k++) {
                        InMemory& m = w.mem[k];
                        const bool apart = m.own != now.own || (!segment && m.base == now.base &&
                                           (m.disp + m.size <= now.disp || now.disp + now.size <= m.disp));
                        if (!apart) m.size = 0;
                    }
                } else if (gpr) {
                    for (uint32_t k = 0; k < w.num_mem && !known; k++) {
                        const InMemory& m = w.mem[k];
                        if (m.base == now.base && m.disp == now.disp && m.size >= now.size) { whole = m.value; known = true; }
                    }
                    if (!known) whole = new_value(w);
                    v = part_of(kind, whole);
                }
                if (gpr && !known) {
                    now.value = store ? w.reg[o.r2] : whole;
                    uint32_t k = 0;
                    while (k < w.num_mem && w.mem[k].size) k++;
                    if (k == 12u) k = w.next_mem++ % 12u; else if (k == w.num_mem) w.num_mem++;
                    w.mem[k] = now;
                }
            } else if (pure) {
                known = true;
                if (o.op == IR_MOV_RI64 || o.op == IR_MOV_RI32) { v = mix(0x434F4Eu, o.op == IR_MOV_RI32 ? (uint32_t)o.imm : o.imm); number = true; }
                else if ((o.op == IR_XOR_RR64 || o.op == IR_XOR_RR32) && o.r1 == o.r2) { v = mix(0x434F4Eu, 0u); number = true; }
                else if (o.op == IR_MOV_RR64) { v = w.reg[o.r2]; number = true; }
                else if (part_kind(o.op)) v = part_of(part_kind(o.op), w.reg[o.r2]);
                else {
                    v = mix(o.op, o.imm);
                    const uint64_t a = (d & D_R1R) ? w.reg[o.r1] : 0u, b = (d & D_R2G) ? w.reg[o.r2] : (uint64_t)o.r2;
                    const bool any_order = o.op == IR_ADD_RR64 || o.op == IR_ADD_RR32 || o.op == IR_AND_RR64 || o.op == IR_AND_RR32 ||
                                           o.op == IR_OR_RR64 || o.op == IR_OR_RR32 || o.op == IR_XOR_RR64 || o.op == IR_XOR_RR32 ||
                                           o.op == IR_IMUL_RR64 || o.op == IR_IMUL_RR32;
                    v = any_order && b < a ? mix(mix(v, b), a) : mix(mix(v, a), b);
                    if (o.op == IR_LEA && (o.aux & MEM_INDEX)) v = mix(mix(v, 1u + ((o.aux >> 4) & 3u)), w.reg[index_reg(o.aux)]);
                    else v = mix(v, o.aux);
                }
            }
            if (known && !number && !(u.fw && (out & FLAGS))) {
                uint8_t r = find_value(w, v, o.r1), op = IR_MOV_RR64;
                if (r == NONE && mem) {
                    r = find_value(w, whole, o.r1);
                    if (r != NONE) op = part_op(kind);
                }
                const bool costly = mem || o.op == IR_IMUL_RR64 || o.op == IR_IMUL_RR32 || o.op == IR_IMUL_RRI64;
                for (uint32_t k = 0; r == NONE && costly && copies && k < w.num_made; k++) {
                    const uint32_t from = w.made[k].at;
                    const bool same_part = w.made[k].value == v;
                    if ((!same_part && !(mem && w.made[k].value == whole)) || (ops[from].flags & COPY) || i - from > 200u) continue;
                    uint32_t used = 0u;
                    for (uint32_t j = from; j < i; j++) {
                        if (ops[j].op == IR_NOP) continue;
                        used |= live[j] & TRACKED;
                        if (j > from) { const RegUse x = op_rw(ops[j]); used |= x.rd | x.wr; }
                    }
                    r = free_register(from, i, used, o.r1, false);
                    if (r == NONE) break;
                    uint32_t c = 0;
                    while (free_gpr(c) != r) c++;
                    ops[from].flags |= (uint8_t)((c + 1u) << 1);
                    w.reg[r] = w.made[k].value;
                    copies--;
                    if (!same_part) op = part_op(kind);
                }
                if (r != NONE) {
                    if (r == o.r1 && op == IR_MOV_RR64) { erase(i); extend(bit(r), true, i); continue; }
                    extend(bit(r), true, i);
                    put(i, {op, o.r1, r, o.flags, 0, 0});
                }
            }
            if (o.op == IR_CALL_SYM || o.op == IR_CALL_R64) { for (uint32_t k = 0; k < w.num_mem; k++) if (!w.mem[k].own) w.mem[k].size = 0; }
            if (o.op == IR_REP_MOVSB || o.op == IR_REP_STOSB) w.num_mem = 0u;
            for (uint32_t m = u.wr & 0xFFFFu; m; m &= m - 1u) w.reg[__ffs(m) - 1] = new_value(w);
            if (v && (d & D_R1G) && (d & D_R1W) && (pure || (mem && !store))) w.reg[o.r1] = v;
            const bool stored = mem && store && (d & D_R2G) && (o.r1 != RSP || (o.aux & MEM_SYMBOL));
            if ((v && !number && (mem || o.op == IR_IMUL_RR64 || o.op == IR_IMUL_RR32 || o.op == IR_IMUL_RRI64)) || stored) {
                if (w.num_made < 12u) w.next_made = w.num_made++; else w.next_made = (w.next_made + 1u) % 12u;
                w.made[w.next_made] = Made{stored ? w.reg[o.r2] : v, i};
            }
        }
        sync();
        insert_copies();
    }

    // Makes room for the copies that reuse_values() asked for.
    __device__ __noinline__ void insert_copies() {
        uint32_t mine = 0u, total, extra = 0u;
        for (uint32_t i = cs; i < ce; i++) {
            if (ops[i].op != IR_NOP) mine++;
            if (ops[i].flags & COPY) extra++;
        }
        const uint32_t first = sum_before(mine + extra, total);
        if (!any(extra != 0u)) return;
        for (uint32_t i = cs, k = first; i < ce; i++) {
            live[i] = k;
            if (ops[i].op != IR_NOP) k++;
            if (ops[i].flags & COPY) k++;
        }
        sync();
        IrOp* const to = reinterpret_cast<IrOp*>(blocks);
        for (uint32_t i = cs, k = first; i < ce; i++) {
            IrOp o = ops[i];
            const uint32_t copy = (o.flags & COPY) >> 1;
            const uint8_t value = (OPS.d[o.op] & D_STORE) ? o.r2 : o.r1;
            o.flags &= SEGMENT;
            if (is_jump(o.op)) o.imm = (uint32_t)o.imm < n ? live[(uint32_t)o.imm] : total;
            if (o.op != IR_NOP) to[k++] = o;
            if (copy) to[k++] = IrOp{IR_MOV_RR64, free_gpr(copy - 1u), value, 0, 0, 0};
        }
        sync();
        for (uint32_t i = lane; i < total; i += W) put(i, to[i]);
        sync();
        n = total;
        mark_targets();
        split_at_targets();
    }

    // ---- 3. Compute values where they end up ----

    // mov p, a at i, and a is not needed afterwards: compute in p from the start.
    __device__ __noinline__ void coalesce() {
        for (uint32_t i = cs; i < ce; i++) {
            const IrOp o = ops[i];
            const bool x = o.op == IR_MOVSD_RR || o.op == IR_MOVSS_RR;
            if (!x && o.op != IR_MOV_RR64 && o.op != IR_MOV_RR32 && o.op != IR_MOVSXD_RR) continue;
            const uint8_t p = o.r1, a = o.r2;
            if (p == a || is_target(i)) continue;
            if (!x && (!is_tracked(a) || p == RSP || p == RBP)) continue;
            if (x && a > 5) continue;
            const uint32_t A = bit(a + (x ? 16u : 0u)), P = bit(p + (x ? 16u : 0u));
            if (live[i] & (live_lo(A) | live_hi(A))) continue;
            uint32_t start = UINT32_MAX;
            for (uint32_t k = i; k-- > cs && i - k < 200u;) {
                const IrOp q = ops[k];
                if (q.op != IR_NOP) {
                    if (is_jump(q.op)) break;
                    const RegUse u = op_rw(q);
                    const uint32_t d = OPS.d[q.op];
                    if (u.wr & A) {
                        const bool plain = !(d & D_SPECIAL) && ((d & D_R2W) ? true : !(d & D_R1R));
                        if (plain) {
                            if (u.wr & P) break;
                            start = k;
                            break;
                        }
                        // xor r, r also starts a value
                        if (!(u.rd & A) && !(d & D_SPECIAL) && q.r1 == q.r2) { start = k; break; }
                    }
                    if ((u.rd | u.wr) & P) break;
                    if (((u.rd | u.wr) & A) && (d & D_SPECIAL)) {
                        // shifts by CL are fine as long as RCX is not involved
                        const bool shift = q.op == IR_SHL_CL64 || q.op == IR_SHR_CL64 || q.op == IR_SAR_CL64 ||
                                           q.op == IR_SHL_CL32 || q.op == IR_SHR_CL32 || q.op == IR_SAR_CL32;
                        if (!shift || (!x && a == RCX)) break;
                    }
                }
                if (is_target(k)) break;
            }
            if (start == UINT32_MAX) continue;
            const uint32_t keep = ~(live_lo(A) | live_hi(A)), add = live_lo(P) | live_hi(P);
            for (uint32_t k = start; k < i; k++) {
                live[k] = (live[k] & keep) | add;
                IrOp q = ops[k];
                if (q.op == IR_NOP) continue;
                const uint32_t d = OPS.d[q.op];
                const bool r1 = (d & (x ? D_R1X : D_R1G)) != 0, r2 = (d & (x ? D_R2X : D_R2G)) != 0;
                const bool first = k == start && !((q.op == IR_XOR_RR64 || q.op == IR_XOR_RR32 || q.op == IR_PXOR_XX) && q.r1 == q.r2);
                if (first) { // only the result: it may read the old value
                    if (d & D_R2W) q.r2 = p; else q.r1 = p;
                } else {
                    if (r1 && q.r1 == a) q.r1 = p;
                    if (r2 && q.r2 == a) q.r2 = p;
                    if (!x && (d & D_MEM) && (q.aux & MEM_INDEX) && index_reg(q.aux) == a) q.aux = (q.aux & ~15u) | p;
                }
                put(k, q);
            }
            if (o.op == IR_MOV_RR64 || x) erase(i);
            else { IrOp q = o; q.r2 = p; put(i, q); }
        }
        sync();
    }

    // ---- 5. Local variables in registers ----

    __device__ int slot_of(int32_t d, bool insert) {
        uint32_t h = (((uint32_t)(-d)) * 2654435761u) >> 23;
        for (uint32_t step = 0; step < HT_CAP; step++) {
            const uint32_t p = (h + step) & (HT_CAP - 1u);
            int32_t cur = tab.disp[p];
            if (cur == d) return (int)p;
            if (cur == 0) {
                if (!insert) return -1;
                jitter();
                cur = atomicCAS(&tab.disp[p], 0, d);
                if (cur == 0) { atomicAdd(&ws.count, 1u); return (int)p; }
                if (cur == d) return (int)p;
            }
        }
        if (insert) ws.overflow = 1u;
        return -1;
    }
    // Offset and reach of a stack access; false if it is something else
    __device__ __forceinline__ bool stack_access(const IrOp& o, int32_t& at, int32_t& span) const {
        const uint32_t d = OPS.d[o.op];
        if (!(d & D_MEM) || ((d & D_STORE) ? o.r1 : o.r2) != RBP || has_segment(o)) return false;
        at = (int32_t)(int64_t)o.imm;
        span = 0;
        if (o.aux & MEM_INDEX) { span = 1 << 24; at -= 1 << 23; }
        else if (o.op == IR_LEA) span = (o.aux & ~ARG_TEMP) ? (int32_t)(o.aux & ~ARG_TEMP) : 1024;
        return at < 0;
    }

    // Finds out where the value of each stack slot is needed, 32 slots at a time, and removes stores that nobody
    // reads. code: which slot an operation uses. Fills in lo and hi.
    __device__ __noinline__ void slot_lifetimes(uint32_t* code, uint32_t* gen, uint32_t* kill, uint32_t listed) {
        constexpr uint32_t NO_JUMP = UINT32_MAX;
        volatile uint4* const shared = blocks;
        auto end_of = [&](uint32_t b) { return b + 1u < block_last ? blocks[b + 1u].x : ce; };
        for (uint32_t w = 0; w * 32u < listed; w++) {
            auto slot_bit = [&](uint32_t k) -> uint32_t {
                const uint32_t q = (k & CODE_SLOT) - 1u;
                return (k & CODE_SLOT) && (q >> 5) == w ? 1u << (q & 31u) : 0u;
            };
            for (uint32_t b = block_first; b < block_last; b++) {
                uint32_t g = 0u, s = 0u;
                for (uint32_t i = end_of(b), start = blocks[b].x; i-- > start;) {
                    const uint32_t k = code[i], m = slot_bit(k);
                    if (!m) continue;
                    if (!(k & CODE_STORE)) g |= m;
                    else if (k & CODE_WHOLE) { g &= ~m; s |= m; }
                }
                gen[b] = g; kill[b] = s;
                blocks[b].z = g; blocks[b].w = 0u;
            }
            sync();
            bool more = true;
            while (more) {
                uint32_t changed = 0u;
                for (uint32_t b = block_last; b-- > block_first;) {
                    const uint32_t target = blocks[b].y;
                    uint32_t out = goes_on(ops[end_of(b) - 1u].op) && end_of(b) < n ? shared[b + 1u].z : 0u;
                    if (target != NO_JUMP && blocks[target].x < n) out |= shared[target].z;
                    blocks[b].w = out;
                    const uint32_t in = gen[b] | (out & ~kill[b]);
                    if (in != blocks[b].z) { shared[b].z = in; changed = 1u; }
                }
                more = any(changed != 0u);
            }
            for (uint32_t b = block_first; b < block_last; b++) {
                const uint32_t start = blocks[b].x, end = end_of(b);
                uint32_t cur = blocks[b].w;
                auto range = [&](uint32_t set, uint32_t from, uint32_t to) {
                    for (; set; set &= set - 1u) {
                        const uint32_t s = tab.list[w * 32u + (uint32_t)__ffs(set) - 1u];
                        atomicMin(&tab.lo[s], from); atomicMax(&tab.hi[s], to);
                    }
                };
                range(cur, end - 1u, end);
                range(blocks[b].z, start, start);
                for (uint32_t i = end; i-- > start;) {
                    const uint32_t k = code[i], m = slot_bit(k);
                    if (!m) continue;
                    if (!(k & CODE_STORE)) { cur |= m; range(m, i, i); continue; }
                    if (!(cur & m)) { erase(i); code[i] &= ~CODE_SLOT; continue; }
                    if (k & CODE_WHOLE) cur &= ~m;
                    range(m, i, i + 1u);
                }
            }
            sync();
        }
    }
    static constexpr uint32_t CODE_SLOT = 1023u, CODE_STORE = 1u << 10, CODE_WHOLE = 1u << 11, CODE_BUSY = 12u;

    __device__ __forceinline__ uint32_t or_all(uint32_t v) const { return combine(v, [](uint32_t x, uint32_t y) { return x | y; }); }

    // Chooses registers, the most used variables first. Two variables can share one if they are never needed at
    // the same time.
    __device__ __noinline__ void assign_registers(const uint32_t* code, uint32_t listed, bool uses_strings) {
        for (uint32_t q = lane; q < listed; q += W) {
            const uint32_t s = tab.list[q];
            uint32_t busy = 0u;
            if (tab.reg[s] >= 253 && tab.reg[s] != 255)
                for (uint32_t i = tab.lo[s]; i < tab.hi[s] && busy != 0x1FFFu; i++) busy |= code[i] >> CODE_BUSY;
            tab.busy[s] = (uint16_t)busy;
        }
        sync();
        while (true) {
            uint32_t best = 0u; // use, then place in the list
            for (uint32_t q = lane; q < listed; q += W) {
                const uint32_t s = tab.list[q];
                if (tab.reg[s] != 253 && tab.reg[s] != 254) continue;
                const uint32_t use = tab.use[s] < 0x3FFFFFu ? tab.use[s] : 0x3FFFFFu, v = (use << 9) | (511u - q);
                if (v > best) best = v;
            }
            best = combine(best, [](uint32_t x, uint32_t y) { return x > y ? x : y; });
            if (!best) break;
            const uint32_t s = tab.list[511u - (best & 511u)], lo = tab.lo[s], hi = tab.hi[s], use = best >> 9;
            const bool x = tab.reg[s] == 253;
            uint32_t taken = 0u; // by variables that already have a register
            for (uint32_t q = lane; q < listed; q += W) {
                const uint32_t t = tab.list[q];
                const uint32_t g = tab.reg[t];
                if (g == 0u || g > 32u || (g > 16u) != x || tab.lo[t] >= hi || lo >= tab.hi[t]) continue;
                taken |= 1u << ((g - 1u) & 15u);
            }
            taken = or_all(taken);
            if (lane == 0u) {
                uint8_t g = NONE;
                bool fresh = false;
                const uint32_t busy = tab.busy[s];
                if (x) {
                    for (uint32_t r = 0; r < 6u && g == NONE; r++) if (!((busy >> (7u + r)) & 1u) && !((taken >> r) & 1u)) g = (uint8_t)r;
                    for (uint32_t r = 0; r < ws.num_xmm && g == NONE; r++) if (!((taken >> (XMM6 + r)) & 1u)) g = (uint8_t)(XMM6 + r);
                    if (g == NONE && use > 5u && ws.num_xmm < MAX_CALLEE_XMM) { g = (uint8_t)(XMM6 + ws.num_xmm); fresh = true; }
                } else {
                    // The register that the value comes from saves a move.
                    const IrOp first = ops[lo];
                    const uint8_t from = (OPS.d[first.op] & D_STORE) ? first.r2 : NONE;
                    static const uint8_t ORDER[7] = {3, 4, 5, 6, 2, 1, 0}; // R8, R9, R10, R11, RDX, RCX, RAX
                    for (int k = -1; k < 7 && g == NONE; k++) {
                        uint32_t r = k < 0 ? 99u : ORDER[k];
                        if (k < 0) for (uint32_t e = 1; e < 7u; e++) if (free_gpr(e) == from) r = e;
                        if (r > 6u || ((busy >> r) & 1u) || ((taken >> free_gpr(r)) & 1u)) continue;
                        g = free_gpr(r);
                    }
                    const int max = uses_strings ? NUM_CALLEE_GPR - 2 : NUM_CALLEE_GPR;
                    for (int used = 1; used >= 0 && g == NONE; used--) {
                        if (!used && use <= 2u) break;
                        for (int r = 0; r < max && g == NONE; r++) {
                            if (((ws.gpr_mask >> r) & 1u) != (uint32_t)used || ((taken >> callee_gpr(r)) & 1u)) continue;
                            g = callee_gpr(r);
                            fresh = !used;
                            ws.gpr_mask |= 1u << r;
                        }
                    }
                }
                if (g == NONE) tab.reg[s] = PRIVATE;
                else {
                    if (x) { if (fresh) ws.num_xmm++; }
                    else if (bit(g) & ~VOLATILE) {
                        const uint32_t l = tab.acc[s];
                        const uint8_t e = (l & A_LS32) ? X_S32 : (l & A_LZ32) ? X_Z32 : (l & A_LS8) ? XF_S8 : (l & A_LZ8) ? XF_Z8 :
                                          (l & A_LS16) ? XF_S16 : (l & A_LZ16) ? XF_Z16 : (uint8_t)0;
                        ws.fixed_ext[g] = fresh ? e : (uint8_t)(ws.fixed_ext[g] & e);
                    }
                    tab.reg[s] = (uint8_t)(1u + g + (x ? 16u : 0u));
                    ws.promoted++;
                }
            }
            sync();
        }
    }

    // Fills the table with the stack slots from offset `from` on, and how they are used. False: there are too many.
    // The answer may not depend on which lane comes first, so slots are only counted after all of them had their turn.
    __device__ __noinline__ bool find_slots(int32_t from, const uint32_t* depth_at) {
        for (uint32_t s = lane; s < HT_CAP; s += W) {
            tab.disp[s] = 0; tab.use[s] = 0; tab.span[s] = 0; tab.acc[s] = 0; tab.reg[s] = 0; tab.lo[s] = UINT32_MAX; tab.hi[s] = 0;
        }
        if (lane == 0) ws.count = ws.overflow = 0;
        sync();
        for (uint32_t i = lane; i < n; i += W) {
            const IrOp o = ops[i];
            int32_t at, span;
            if (o.op == IR_NOP || !stack_access(o, at, span) || at < from) continue;
            const int s = slot_of(at, true);
            if (s < 0) continue;
            if (span) { atomicMax(&tab.span[s], span); continue; }
            uint32_t* word = (uint32_t*)&tab.acc[s & ~1];
            atomicOr(word, access_kind(o.op) << ((s & 1) * 16));
            const uint32_t depth = depth_at[i] < 4u ? depth_at[i] : 4u;
            atomicAdd(&tab.use[s], 1u << (3u * depth));
        }
        sync();
        const bool good = !ws.overflow && ws.count <= HT_MAX;
        sync();
        return good;
    }

    __device__ __noinline__ void promote_locals(IrFuncMeta& fm, bool only_sort) {
        if (lane == 0) {
            ws.listed = ws.gpr_mask = ws.num_xmm = ws.promoted = 0;
            for (int r = 0; r < 16; r++) ws.fixed_ext[r] = 0;
        }
        sorted = false;
        find_live();
        uint32_t* const depth_at = reinterpret_cast<uint32_t*>(blocks + n + 1u); // four more words per operation
        uint32_t* const code = depth_at + (n + 1u);
        uint32_t* const gen = code + (n + 1u);
        uint32_t* const kill = gen + (n + 1u);

        // Loop depth: +1 at the start of a loop, -1 after its last jump back
        for (uint32_t i = lane; i < n; i += W) depth_at[i] = 0u;
        sync();
        for (uint32_t i = lane; i < n; i += W)
            if (is_jump(ops[i].op) && (uint32_t)ops[i].imm <= i) atomicMax(&depth_at[(uint32_t)ops[i].imm], i + 1u);
        sync();
        {
            const uint32_t size = (n + W - 1u) / W, a = lane * size < n ? lane * size : n, b = a + size < n ? a + size : n;
            for (uint32_t i = a; i < b; i++) { // low half: end of a loop starting here; replaced by the count below
                const uint32_t end = depth_at[i] & 0x00FFFFFFu;
                if (end) { atomicAdd(&depth_at[i], 1u << 24); if (end < n) atomicSub(&depth_at[end], 1u << 24); }
            }
            sync();
            int32_t sum = 0;
            for (uint32_t i = a; i < b; i++) sum += (int32_t)depth_at[i] >> 24;
            uint32_t all;
            int32_t depth = (int32_t)sum_before((uint32_t)sum, all);
            for (uint32_t i = a; i < b; i++) { depth += (int32_t)depth_at[i] >> 24; depth_at[i] = (uint32_t)(depth > 0 ? depth : 0); }
        }
        sync();

        uint32_t strings = 0u;
        for (uint32_t i = lane; i < n; i += W) {
            const IrOp o = ops[i];
            if (o.op == IR_NOP) continue;
            if ((op_rw(o).rd | op_rw(o).wr) & (bit(RSI) | bit(RDI))) strings = 1u;
        }
        const bool uses_strings = any(strings != 0u);
        if (!find_slots(INT32_MIN, depth_at)) { // take as many as fit, starting at the top of the stack frame
            uint32_t fits = 0u, too_far = 1u << 31;
            while (too_far - fits > 1u) {
                const uint32_t mid = fits + (too_far - fits) / 2u;
                if (find_slots(-(int32_t)mid, depth_at)) fits = mid; else too_far = mid;
            }
            find_slots(-(int32_t)fits, depth_at);
            if (lane == 0) ws.overflow = 1u;
            sync();
        }
        for (uint32_t s = lane; s < HT_CAP; s += W) if (tab.disp[s]) { jitter(); tab.list[atomicAdd(&ws.listed, 1u)] = (uint16_t)s; }
        sync();

        // Overlapping slots and slots whose address is taken stay in memory.
        const uint32_t listed = ws.listed;
        // In the order of the stack frame, so that the same program always gives the same code.
        for (uint32_t q = lane; q < listed; q += W) {
            const uint32_t s = tab.list[q];
            uint32_t before = 0u;
            for (uint32_t r = 0; r < listed; r++) before += tab.disp[tab.list[r]] < tab.disp[s] ? 1u : 0u;
            tab.place[s] = (uint16_t)before;
        }
        sync();
        for (uint32_t s = lane; s < HT_CAP; s += W) if (tab.disp[s]) tab.list[tab.place[s]] = (uint16_t)s;
        sync();
        for (uint32_t q = lane; q < listed; q += W) {
            const uint32_t s = tab.list[q];
            tab.place[s] = (uint16_t)q;
            if (!tab.acc[s]) continue;
            const int32_t a = tab.disp[s], b = a + access_size(tab.acc[s]);
            bool clash = tab.span[s] != 0;
            for (uint32_t r = 0; r < listed && !clash; r++) {
                const uint32_t t = tab.list[r];
                if (t == s) continue;
                const int32_t c = tab.disp[t];
                int32_t e = tab.span[t];
                if (tab.acc[t]) { const int32_t z = access_size(tab.acc[t]); if (z > e) e = z; }
                clash = c < b && a < c + e;
            }
            const uint32_t k = tab.acc[s], gl = k & A_GPR_LOADS;
            uint8_t reg = clash ? 0 : PRIVATE;
            if (!clash && !(k & A_OTHER)) {
                if (!(k & A_LOADS)) reg = 255;
                else if (k & (A_FP64 | A_FP32)) reg = ((k & ~A_FP64) == 0 || (k & ~A_FP32) == 0) ? 253 : PRIVATE;
                else if ((gl & (gl - 1u)) == 0u) {
                    const int32_t size = access_size(gl);
                    const bool narrow = (size > 4 && (k & (A_S32 | A_S16 | A_S8))) || (size > 2 && (k & (A_S16 | A_S8))) ||
                                        (size > 1 && (k & A_S8));
                    if (!narrow) reg = 254;
                }
            }
            tab.reg[s] = reg; // 253 / 254: may get an XMM / general register
        }
        sync();

        if (ws.overflow) { // too many slots for the table: look for overlaps in the code itself
            for (uint32_t i = lane; i < n; i += W) {
                const IrOp o = ops[i];
                int32_t at, span;
                if (o.op == IR_NOP || !stack_access(o, at, span)) continue;
                const int32_t end = at + (span ? span : access_size(access_kind(o.op)));
                for (uint32_t q = 0; q < listed; q++) {
                    const uint32_t s = tab.list[q];
                    if (!tab.reg[s] || (tab.disp[s] == at && !span)) continue;
                    if (at < tab.disp[s] + access_size(tab.acc[s]) && tab.disp[s] < end) tab.span[s] = 1;
                }
            }
            sync();
            for (uint32_t q = lane; q < listed; q += W) if (tab.span[tab.list[q]]) tab.reg[tab.list[q]] = 0;
            sync();
        }

        for (uint32_t i = lane; i < n; i += W) {
            const IrOp o = ops[i];
            uint32_t k = 0u;
            if (o.op != IR_NOP) {
                const uint32_t wr = op_rw(o).wr;
                k = occupied(live[i] | live_lo(wr & VOLATILE)) << CODE_BUSY;
                int32_t at, span;
                if (stack_access(o, at, span) && !span) {
                    const int s = slot_of(at, false);
                    if (s >= 0 && tab.reg[s]) {
                        const uint32_t kind = access_kind(o.op);
                        k |= tab.place[s] + 1u;
                        if (OPS.d[o.op] & D_STORE) k |= CODE_STORE | (access_size(kind) >= access_size(tab.acc[s]) ? CODE_WHOLE : 0u);
                    }
                }
            } else k = occupied(live[i]) << CODE_BUSY;
            code[i] = k;
        }
        sync();
        slot_lifetimes(code, gen, kill, listed);
        if (!only_sort) assign_registers(code, listed, uses_strings);
        for (uint32_t q = lane; q < listed; q += W) if (tab.reg[tab.list[q]] >= 253) tab.reg[tab.list[q]] = PRIVATE;
        sync();
        sorted = true;
        if (only_sort) return;

        uint32_t keep = 0u;
        int32_t lowest = 0;
        for (uint32_t i = lane; i < n; i += W) {
            const IrOp o = ops[i];
            if (o.op == IR_NOP) continue;
            int32_t at, span;
            if (!stack_access(o, at, span)) {
                if (((op_rw(o).rd | op_rw(o).wr) & bit(RBP)) && !(OPS.d[o.op] & D_MEM) && o.op != IR_PUSH && o.op != IR_LEAVE &&
                    !(o.op == IR_MOV_RR64 && o.r1 == RBP)) keep = 1u;
                continue;
            }
            const int s = span ? -1 : slot_of(at, false);
            if (s < 0 || !tab.reg[s] || tab.reg[s] == PRIVATE) {
                if (o.aux & MEM_INDEX) keep = 1u;
                if (at < lowest) lowest = at;
                continue;
            }
            const uint8_t code_ = tab.reg[s];
            const bool store = (OPS.d[o.op] & D_STORE) != 0;
            if (code_ >= 17) {
                const uint8_t mv = (tab.acc[s] & A_FP64) ? IR_MOVSD_RR : IR_MOVSS_RR, x = (uint8_t)(code_ - 17);
                put(i, store ? IrOp{mv, x, o.r2, o.flags, 0, 0} : IrOp{mv, o.r1, x, o.flags, 0, 0});
                continue;
            }
            const uint8_t g = (uint8_t)(code_ - 1);
            if (!store) { put(i, {IR_MOV_RR64, o.r1, g, o.flags, 0, 0}); continue; }
            const uint32_t l = tab.acc[s];
            const uint8_t mv = (l & A_LS32) ? IR_MOVSXD_RR : (l & A_LZ32) ? IR_MOV_RR32 : (l & A_LS8) ? IR_MOVSX_RR8 :
                               (l & A_LZ8) ? IR_MOVZX_RR8 : (l & A_LS16) ? IR_MOVSX_RR16 : (l & A_LZ16) ? IR_MOVZX_RR16 : IR_MOV_RR64;
            put(i, {mv, g, o.r2, o.flags, 0, 0});
        }
        const bool same_frame = any(keep != 0u);
        lowest = (int32_t)combine((uint32_t)lowest, [](uint32_t x, uint32_t y) { return (int32_t)x < (int32_t)y ? x : y; });
        if (lane == 0) {
            for (uint32_t i = 0; i < 8u && i < n; i++) {
                if (ops[i].op != IR_PROLOGUE_SUB_RSP) continue;
                uint32_t frame = (uint32_t)ops[i].imm;
                if (!same_frame && (uint32_t)-lowest < frame) frame = ((uint32_t)-lowest + 15u) & ~15u;
                fm.callee_save_base = -(int32_t)(frame + 8u);
                fm.used_callee_mask = (uint8_t)ws.gpr_mask;
                fm.used_xmm = (uint8_t)ws.num_xmm;
                ops[i].imm = frame + (((uint32_t)__popc(ws.gpr_mask) * 8u + ws.num_xmm * 16u + 15u) & ~15u);
                break;
            }
        }
        sync();
    }

    // ---- 6. Calls and jumps ----

    // The parser aligns the stack at run time for every call. Where the depth is known, a fixed area at the
    // bottom of the frame does.
    __device__ __noinline__ void simplify_calls() {
        const uint32_t size = (n + W - 1u) / W, a = lane * size < n ? lane * size : n, b = a + size < n ? a + size : n;
        int32_t sum = 0;
        uint32_t odd = 0u;
        for (uint32_t i = a; i < b; i++) {
            const IrOp o = ops[i];
            sum += stack_change(o);
            if (o.op == IR_NOP || o.op == IR_PUSH || o.op == IR_POP || o.op == IR_LEAVE || o.op == IR_PROLOGUE_SUB_RSP) continue;
            if ((op_rw(o).wr & bit(RSP)) && o.op != IR_SUB_RI64 && o.op != IR_ADD_RI64 && o.op != IR_AND_RI64 &&
                o.op != IR_MOV_RM64) odd = 1u; // alloca
        }
        uint32_t all;
        int32_t depth = (int32_t)sum_before((uint32_t)sum, all);
        for (uint32_t i = a; i < b; i++) { live[i] = (uint32_t)depth; if (depth < 0) odd = 1u; depth += stack_change(ops[i]); }
        sync();
        const int32_t base = 8; // push rbp
        for (uint32_t i = lane; i < n; i += W)
            if (is_jump(ops[i].op) && ((uint32_t)ops[i].imm >= n || live[(uint32_t)ops[i].imm] != live[i])) odd = 1u;
        if (any(odd != 0u)) return;
        if (lane == 0) ws.max_area = 0u;
        sync();
        for (uint32_t i = a; i < b; i++) {
            if (ops[i].op != IR_MOV_RR64 || ops[i].r1 != R11 || ops[i].r2 != RSP || i + 5u >= n) continue;
            if (ops[i + 1].op != IR_SUB_RI64 || ops[i + 1].r1 != RSP || ops[i + 1].imm != 16 || ops[i + 2].op != IR_AND_RI64 ||
                ops[i + 2].r1 != RSP || ops[i + 3].op != IR_MOV_MR64 || ops[i + 3].r1 != RSP || ops[i + 4].op != IR_SUB_RI64 ||
                ops[i + 4].r1 != RSP) continue;
            const uint32_t area = (uint32_t)ops[i + 4].imm;
            uint32_t e = i + 5u, add = 0u;
            for (; e < n; e++) {
                if (ops[e].op == IR_ADD_RI64 && ops[e].r1 == RSP) add = e;
                if (ops[e].op == IR_MOV_RM64 && ops[e].r1 == RSP) break;
                if (is_jump(ops[e].op) || ops[e].op == IR_LEAVE) { e = n; break; }
            }
            if (e >= n || add == 0u || (uint32_t)ops[add].imm != area) continue;
            const int32_t deep = (int32_t)live[i] - base;
            if (deep < 0) continue;
            for (uint32_t k = 0; k < 4u; k++) erase(i + k);
            erase(e);
            if (deep == 0) {
                erase(i + 4); erase(add);
                atomicMax(&ws.max_area, area);
            } else {
                const uint64_t bytes = area + ((uint32_t)deep & 8u);
                ops[i + 4].imm = bytes; ops[add].imm = bytes;
            }
        }
        sync();
        if (lane == 0 && ws.max_area) {
            for (uint32_t i = 0; i < 8u && i < n; i++)
                if (ops[i].op == IR_PROLOGUE_SUB_RSP) { ops[i].imm += ws.max_area; break; }
        }
        sync();
    }

    __device__ uint32_t skip_nops(uint32_t i) const { while (i < n && ops[i].op == IR_NOP) i++; return i; }

    // Every step first decides and then changes: the result must not depend on which lane comes first.
    __device__ __noinline__ void simplify_jumps() {
        for (uint32_t i = lane; i < n; i += W) {
            if (!is_jump(ops[i].op)) continue;
            uint32_t t = (uint32_t)ops[i].imm;
            for (int hop = 0; hop < 4 && t < n; hop++) { // a jump to a jump
                const uint32_t j = skip_nops(t);
                if (j >= n || ops[j].op != IR_JMP || j == i || (uint32_t)ops[j].imm == t) break;
                t = (uint32_t)ops[j].imm;
            }
            live[i] = t; // no longer needed for registers
        }
        sync();
        for (uint32_t i = lane; i < n; i += W) if (is_jump(ops[i].op) && live[i] < n && live[i] != (uint32_t)ops[i].imm) ops[i].imm = live[i];
        sync();
        for (int round = 0; round < 4; round++) { // without one jump, the one before it may lead to the next operation too
            uint32_t found = 0u;
            for (uint32_t i = lane; i < n; i += W) {
                const IrOp o = ops[i];
                live[i] = 0u;
                if ((o.op != IR_JMP && o.op != IR_JCC) || (uint32_t)o.imm >= n) continue;
                if (skip_nops((uint32_t)o.imm) == skip_nops(i + 1u)) live[i] = found = 1u;
            }
            if (!any(found != 0u)) break;
            for (uint32_t i = lane; i < n; i += W) if (live[i]) erase(i);
            sync();
        }
    }
};

template <uint32_t W>
__device__ __noinline__ void optimize_function(const FuncJob& fj, const TuEnv* envs, IrOp* ops, IrFuncMeta& fm,
                                               uint32_t* scratch, uint4* blocks, OptShared<W>& ws, SlotTable& tab, uint32_t lane, uint32_t passes) {
    using T = Optimizer<W>;
    const uint32_t n = fm.ir_len;
    if ((fj.func_flags & 512u) || n < 4u || n >= (1u << 23)) return; // 512: shares the code of an identical function

    auto fnv = [](const char* s) constexpr -> uint64_t {
        uint64_t h = 14695981039346656037ULL;
        for (const char* p = s; *p; p++) { h ^= (uint8_t)(*p); h *= 1099511628211ULL; }
        return h;
    };
    const uint64_t SJ1 = fnv("setjmp"), SJ2 = fnv("_setjmp"), SJ3 = fnv("__sigsetjmp"), SJ4 = fnv("_setjmpex"), SJ5 = fnv("__intrinsic_setjmp");
    const uint64_t SJ6 = fnv("__intrinsic_setjmpex");
    const TuEnv& env = envs[fj.tu_id];
    const TypeRec& result = env.types[env.types[fj.type_id].base];
    const uint8_t returns = result.kind == TY_VOID ? RET_VOID : (result.kind == TY_F32 || result.kind == TY_F64 || result.kind == TY_F80) ? RET_FP :
                            (result.kind == TY_STRUCT || result.kind == TY_UNION || result.kind == TY_I128 || result.kind == TY_U128) ? RET_UNKNOWN : RET_INT;
    uint32_t has_asm = 0u, has_setjmp = 0u;
    for (uint32_t i = lane; i < n; i += W) {
        const uint8_t op = ops[i].op;
        if (op == IR_RET) ops[i].r1 = returns;
        if (op == IR_INLINE_ASM || op == IR_ASM_BARRIER || op == IR_RAW_BYTES) has_asm = 1u;
        else if (op == IR_CALL_SYM && (uint32_t)ops[i].imm < env.num_syms) {
            const uint64_t h = env.syms[(uint32_t)ops[i].imm].name_hash;
            if (h == SJ1 || h == SJ2 || h == SJ3 || h == SJ4 || h == SJ5 || h == SJ6) has_setjmp = 1u;
        }
    }
    const bool any_asm = T::any(has_asm != 0u), any_setjmp = T::any(has_setjmp != 0u);
    T::sync();
    for (uint32_t i = lane; i < n; i += W) ops[i].flags &= SEGMENT;
    T::sync();
    if (!any_asm) {
        for (uint32_t i = lane; i < n; i += W) {
            if (ops[i].op == IR_CLABEL) ops[i].op = IR_NOP; // only inline assembly needs the names of labels
        }
        T::sync();
    }

    T z{ops, scratch, blocks, n, lane, n, passes, 0u, 0u, false, false, 0u, 0u, ws, tab};
    z.mark_targets();
    if (any_asm) return; // keep inline asm and recomputed branch-target labels
    z.split_work();
    auto round = [&]() {
        z.find_live();
        z.remove_dead();
        if (passes & 2u) z.forward();
        if (passes & 4u) z.coalesce();
    };
    if (passes & 64u) z.make_tables();
    if (passes & 1u) { z.find_live(); z.stack_to_registers(); z.split_at_targets(); }
    if (passes & 6u) { round(); z.tidy(fm); }
    if ((passes & 3u) == 3u) { // again for what is still on the stack: addresses are simpler now
        uint32_t left = 0u;
        for (uint32_t i = z.cs; i < z.ce; i++) if (ops[i].op == IR_POP && ops[i].r1 != RBP) left = 1u;
        if (T::any(left != 0u)) { z.split_work(); z.find_live(); z.stack_to_registers(); z.split_at_targets(); }
    }
    if ((passes & 2u) && !any_setjmp) z.promote_locals(fm, true);
    if (passes & 6u) { round(); z.find_live(); z.remove_dead(); z.tidy(fm); }
    if ((passes & 8u) && !any_setjmp) {
        z.promote_locals(fm, false);
        z.late = ws.promoted != 0u;
    }
    if (!z.late) {
        if (lane == 0u) for (int r = 0; r < 16; r++) ws.fixed_ext[r] = 0;
        T::sync();
        z.late = true;
    }
    if (passes & 6u) {
        round(); z.tidy(fm); round();
        if (passes & 128u) {
            z.find_live(); z.remove_dead(); z.reuse_values();
            if (lane == 0u) fm.ir_len = z.n;
            T::sync();
            round();
        }
        round();
        z.find_live(); z.remove_dead(); z.tidy(fm);
        z.find_live();
    }
    if (passes & 16u) z.simplify_calls();
    if (passes & 32u) z.simplify_jumps();
}

// Thousands of functions at the same time, one warp each. The few long ones get a team of several warps: all others
// would be ready long before them.
constexpr uint32_t LONG_FUNCTION = 1000u, BIG_TEAM = 256u;

template <uint32_t W, uint32_t TEAMS>
__global__ void k_optimize(const FuncJob* __restrict__ jobs, const uint32_t* __restrict__ order, const TuEnv* __restrict__ envs,
                           uint32_t num_funcs, uint32_t* __restrict__ next_job, IrOp* __restrict__ ir,
                           IrFuncMeta* __restrict__ meta, uint32_t* __restrict__ scratch, uint4* __restrict__ blocks,
                           uint32_t* __restrict__ blocks_used, SlotTable* __restrict__ tables, uint32_t limit, uint32_t passes) {
    __shared__ OptShared<W> shared[TEAMS];
    const uint32_t team = threadIdx.x / W, lane = threadIdx.x % W;
    OptShared<W>& ws = shared[team];
    while (true) {
        if (lane == 0u) { // piece[] is free here
            uint32_t slot;
            do slot = atomicAdd(next_job, 1u);
            while (slot < num_funcs && (meta[order ? order[slot] : slot].ir_len >= limit) != (W > 32u));
            ws.piece[0] = slot;
            if (slot < num_funcs) ws.piece[1] = atomicAdd(blocks_used, 2u * (meta[order ? order[slot] : slot].ir_len + 1u));
        }
        Optimizer<W>::sync();
        const uint32_t slot = ws.piece[0], at = ws.piece[1];
        Optimizer<W>::sync();
        if (slot >= num_funcs) break;
        const uint32_t j = order ? order[slot] : slot;
        optimize_function<W>(jobs[j], envs, ir + meta[j].ir_off, meta[j], scratch + meta[j].ir_off, blocks + at, ws,
                             tables[blockIdx.x * TEAMS + team], lane, (jobs[j].func_flags & FJ_VOLATILE) ? passes & ~128u : passes);
        Optimizer<W>::sync();
    }
}

__global__ void k_count_ops(const IrFuncMeta* __restrict__ meta, uint32_t num_funcs, uint32_t* __restrict__ total) {
    uint32_t mine = 0u;
    for (uint32_t j = blockIdx.x * blockDim.x + threadIdx.x; j < num_funcs; j += gridDim.x * blockDim.x) mine += 2u * (meta[j].ir_len + 1u);
    if (mine) atomicAdd(total, mine);
}

__device__ inline void lower_x86_warp(
    uint32_t jid,
    uint32_t lane,
    FuncJob* __restrict__ d_jobs,
    const IrOp* __restrict__ d_ir_arena,
    const IrFuncMeta* __restrict__ d_meta,
    uint32_t* __restrict__ d_ir_to_byte,
    uint8_t* __restrict__ d_code_arena,
    uint32_t* __restrict__ d_code_bump,
    uint32_t code_arena_cap,
    RelocRec* __restrict__ d_reloc_arena,
    uint32_t* __restrict__ d_reloc_bump,
    uint32_t reloc_arena_cap)
{
    FuncJob& fj = d_jobs[jid];
    if (fj.func_flags & 512u) return; // FJ_ICF_DUP: receives code/reloc from canonical in k_icf_scatter_code!
    if (((fj.func_flags & 16u) && !(fj.func_flags & 1024u)) || (fj.func_flags & 64u)) {
        if (lane == 0u) { fj.code_len = 0; fj.reloc_count = 0; }
        return;
    }
    const IrFuncMeta fm = d_meta[jid];
    uint32_t n = fm.ir_len;
    const IrOp* ops = d_ir_arena + fm.ir_off;
    uint32_t* ir_pos = d_ir_to_byte + fm.ir_off;

    // Unified 32-lane Warp-Cooperative Lowering (for n < 128 only lane 0 does work; eliminates 3rd switch copy!)
    uint32_t c_s = 0u, c_e = 0u;
    if (n < 128u) {
        if (lane == 0u) { c_s = 0u; c_e = n; }
    } else {
        uint32_t chunk = (n + 31u) >> 5;
        c_s = lane * chunk;
        c_e = (c_s + chunk < n) ? (c_s + chunk) : n;
    }

    // Pass 1A: Zero-write exact sizing per chunk
    X64Asm sizer{nullptr, 0, 0, nullptr, 0, 0, false};
    for (uint32_t i = c_s; i < c_e; i++) emit_one_ir_op(ops[i], fm, sizer);
    uint32_t my_cb = sizer.pos;
    uint32_t my_rc = sizer.num_relocs;

    // Warp prefix sum for exact per-lane byte & reloc offsets
    uint32_t inc_cb = my_cb, inc_rc = my_rc;
    for (int off = 1; off < 32; off <<= 1) {
        uint32_t ncb = __shfl_up_sync(0xFFFFFFFFu, inc_cb, off);
        uint32_t nrc = __shfl_up_sync(0xFFFFFFFFu, inc_rc, off);
        if (lane >= (uint32_t)off) { inc_cb += ncb; inc_rc += nrc; }
    }
    uint32_t my_code_off = inc_cb - my_cb;
    uint32_t my_rel_off  = inc_rc - my_rc;
    uint32_t tot_code    = __shfl_sync(0xFFFFFFFFu, inc_cb, 31);
    uint32_t tot_rel     = __shfl_sync(0xFFFFFFFFu, inc_rc, 31);

    uint32_t code_off = 0u, rel_off = 0u;
    if (lane == 0u) {
        code_off = atomicAdd(d_code_bump, (tot_code + 15u) & ~15u);
        rel_off  = atomicAdd(d_reloc_bump, tot_rel);
    }
    code_off = __shfl_sync(0xFFFFFFFFu, code_off, 0);
    rel_off  = __shfl_sync(0xFFFFFFFFu, rel_off, 0);
    if (code_off + tot_code > code_arena_cap || rel_off + tot_rel > reloc_arena_cap) {
        if (lane == 0u) fj.error_code = -99;
        return;
    }

    // Pass 1B: Parallel emit into exact disjoint slices!
    X64Asm a{d_code_arena + code_off, my_code_off, tot_code, d_reloc_arena + rel_off, my_rel_off, tot_rel, false};
    for (uint32_t i = c_s; i < c_e; i++) {
        ir_pos[i] = a.pos;
        emit_one_ir_op(ops[i], fm, a);
    }
    __syncwarp();

    // Pass 2: Parallel JMP / JCC patching!
    X64Asm pa{d_code_arena + code_off, tot_code, tot_code, nullptr, 0, 0, false};
    for (uint32_t i = lane; i < n; i += 32u) {
        if (ir_has_target(ops[i].op)) {
            uint32_t tgt_ir = (uint32_t)ops[i].imm;
            patch_target(ops[i], pa, ir_pos[i], (tgt_ir < n) ? ir_pos[tgt_ir] : tot_code);
        }
    }
    __syncwarp();

    if (lane == 0u) {
        fj.code_off    = code_off;
        fj.code_len    = tot_code;
        fj.reloc_off   = rel_off;
        fj.reloc_count = tot_rel;
        fj.error_code  = 0;
    }
}

__global__ void k_lower_x86(
    FuncJob* __restrict__ d_jobs,
    const uint32_t* __restrict__ d_sorted_job_idx,
    uint32_t num_jobs,
    uint32_t* __restrict__ d_next_job,
    const IrOp* __restrict__ d_ir_arena,
    const IrFuncMeta* __restrict__ d_meta,
    uint32_t* __restrict__ d_ir_to_byte,
    uint8_t* __restrict__ d_code_arena,
    uint32_t* __restrict__ d_code_bump,
    uint32_t code_arena_cap,
    RelocRec* __restrict__ d_reloc_arena,
    uint32_t* __restrict__ d_reloc_bump,
    uint32_t reloc_arena_cap)
{
    uint32_t lane = threadIdx.x & 31u;
    while (true) {
        uint32_t slot = 0u;
        if (lane == 0u) slot = atomicAdd(d_next_job, 1u);
        slot = __shfl_sync(0xFFFFFFFFu, slot, 0);
        if (slot >= num_jobs) break;
        uint32_t jid = d_sorted_job_idx ? d_sorted_job_idx[slot] : slot;
        lower_x86_warp(jid, lane, d_jobs, d_ir_arena, d_meta, d_ir_to_byte,
                       d_code_arena, d_code_bump, code_arena_cap,
                       d_reloc_arena, d_reloc_bump, reloc_arena_cap);
    }
}

} // namespace

void optimize_functions(const FuncJob* jobs, const uint32_t* order, const TuEnv* envs, uint32_t num_funcs,
                        uint32_t* next_job, IrOp* ir, IrFuncMeta* meta, uint32_t* scratch, uint32_t blocks) {
    const char* only = getenv("GPU2EXE_PASSES"); // for finding mistakes: a sum of the numbers in docs/development.md
    const uint32_t passes = only ? (uint32_t)atoi(only) : 1023u;
    static uint32_t* counters = nullptr; // number of operations, used blocks, next long function
    static uint4* work = nullptr;
    static uint32_t work_size = 0u;
    if (!counters) CUDA_CHECK(cudaMalloc(&counters, 3 * sizeof(uint32_t)));
    CUDA_CHECK(cudaMemset(counters, 0, 3 * sizeof(uint32_t)));
    k_count_ops<<<8, 256>>>(meta, num_funcs, counters);
    uint32_t total = 0u;
    CUDA_CHECK(cudaMemcpy(&total, counters, sizeof(uint32_t), cudaMemcpyDeviceToHost));
    if (total > work_size) {
        if (work) CUDA_CHECK(cudaFree(work));
        work_size = total + total / 4u;
        CUDA_CHECK(cudaMalloc(&work, (size_t)work_size * sizeof(uint4)));
    }
    static SlotTable* tables = nullptr;
    static uint32_t num_tables = 0u;
    if (blocks * 4u > num_tables) { // two blocks for each of `blocks`, two warps in each
        if (tables) CUDA_CHECK(cudaFree(tables));
        num_tables = blocks * 4u;
        CUDA_CHECK(cudaMalloc(&tables, (size_t)num_tables * sizeof(SlotTable)));
    }
    uint32_t limit = LONG_FUNCTION;
    if (const char* l = getenv("GPU2EXE_LONG")) limit = (uint32_t)atoi(l); // for tests
    // Short functions first: they only get shorter. A long one can end up below the limit and must not be done twice.
    k_optimize<32, 2><<<blocks * 2, 64>>>(jobs, order, envs, num_funcs, next_job, ir, meta, scratch, work, counters + 1, tables, limit, passes);
    k_optimize<BIG_TEAM, 1><<<blocks, BIG_TEAM>>>(jobs, order, envs, num_funcs, counters + 2, ir, meta, scratch, work, counters + 1, tables, limit, passes);
}

void lower_functions(FuncJob* jobs, const uint32_t* order, uint32_t num_funcs, uint32_t* next_job, const IrOp* ir,
                     const IrFuncMeta* meta, uint32_t* ir_to_byte, uint8_t* code, uint32_t* code_used, uint32_t code_cap,
                     RelocRec* relocs, uint32_t* relocs_used, uint32_t reloc_cap, uint32_t blocks) {
    static const bool once = [] { gpu_prefer_max_l1(k_lower_x86); return true; }();
    (void)once;
    k_lower_x86<<<blocks, 128>>>(jobs, order, num_funcs, next_job, ir, meta, ir_to_byte, code, code_used, code_cap,
                                 relocs, relocs_used, reloc_cap);
}
