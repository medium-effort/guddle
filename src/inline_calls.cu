// Replaces calls of small functions by the operations of the function itself.
//
// This runs on the parser's simple code, before the optimizer. That code always has the same form:
//
//   function:  push rbp; mov rbp, rsp; sub rsp, frame; ...; leave; ret
//   call:      mov r11, rsp; sub rsp, 16; and rsp, -16; mov [rsp], r11; sub rsp, area;
//              load the argument registers; call; add rsp, area; mov rsp, [rsp]
//
// The function's operations take the place of the call, without its first three and last two, and its variables
// get their own part of the caller's stack frame. The operations around the call disappear. Arguments and result
// stay in their registers: the optimizer cleans that up. A caller is copied to a new place, so every function
// that is still being read stays as it was.
#include "compiler_api.hpp"
#include "optimize.hpp"

namespace te = drv::tool_env;

namespace {

struct Candidate { uint32_t off, len, frame; }; // len 0: cannot be placed in other functions
struct InlineLimits { uint32_t leaf, calling, growth; };
constexpr uint32_t MAX_SITES = 256u, MAX_FRAME = 512u, MAX_ADDED_FRAME = 4096u, NOTHING = UINT32_MAX;
constexpr uint32_t HEAD = 3u, TAIL = 2u; // operations at the start and end of a function that a copy does not need

struct Site { uint32_t pos, func, shift, frame; }; // the call, its function, operations added before it, end of its frame
struct InlineShared { Site site[MAX_SITES]; uint32_t count, added, new_off; };

__host__ __device__ constexpr uint64_t name_hash(const char* s) {
    uint64_t h = 14695981039346656037ULL;
    for (; *s; s++) { h ^= (uint8_t)(*s); h *= 1099511628211ULL; }
    return h;
}
__device__ bool is_setjmp(const TuEnv& env, uint32_t sym) {
    constexpr uint64_t A = name_hash("setjmp"), B = name_hash("_setjmp"), C = name_hash("__sigsetjmp"), D = name_hash("_setjmpex"),
                       E = name_hash("__intrinsic_setjmp"), F = name_hash("__intrinsic_setjmpex");
    if (sym >= env.num_syms) return false;
    const uint64_t h = env.syms[sym].name_hash;
    return h == A || h == B || h == C || h == D || h == E || h == F;
}
__device__ __forceinline__ bool is_assembly(uint8_t op) { return op == IR_INLINE_ASM || op == IR_ASM_BARRIER || op == IR_RAW_BYTES; }
__device__ __forceinline__ bool is_store(uint8_t op) {
    return op == IR_MOV_MR64 || op == IR_MOV_MR32 || op == IR_MOV_MR16 || op == IR_MOV_MR8 || op == IR_MOVSD_MX || op == IR_MOVSS_MX ||
           op == IR_MOVUPS_MX;
}
__device__ __forceinline__ uint8_t base_of(const IrOp& o) { return is_store(o.op) ? o.r1 : o.r2; }

// Would this operation still mean the same in another function's stack frame?
__device__ bool movable(const IrOp& o) {
    if (ir_has_address(o.op)) {
        const uint8_t b = base_of(o);
        if (b == RBP && !(o.flags & 0x30u)) return (int64_t)o.imm < 0 && !(o.aux & MEM_INDEX); // above it: arguments, return address
        if (b == RSP && o.op == IR_LEA) return false;
        return o.r1 != RSP || is_store(o.op) || (o.op != IR_LEA && b == RSP && o.imm == 0); // XMM4 has the same number: fine to refuse
    }
    switch (o.op) {
        case IR_LEAVE: case IR_RET: case IR_PROLOGUE_SUB_RSP: case IR_JMP_TABLE: case IR_TABLE_ENTRY: return false;
        case IR_ADD_RI64: case IR_SUB_RI64: case IR_AND_RI64: return o.r1 != RBP;
        case IR_MOV_RR64: return o.r1 != RSP && o.r1 != RBP && o.r2 != RBP && (o.r2 != RSP || o.r1 == R11); // R11: around a call
        case IR_PUSH: case IR_POP: return o.r1 != RSP && o.r1 != RBP;
        case IR_ADD_RR64: case IR_SUB_RR64: case IR_AND_RR64: case IR_OR_RR64: case IR_XOR_RR64: case IR_CMP_RR64: case IR_TEST_RR64:
        case IR_ADD_RR32: case IR_SUB_RR32: case IR_AND_RR32: case IR_OR_RR32: case IR_XOR_RR32: case IR_CMP_RR32: case IR_TEST_RR32:
        case IR_MOV_RR32: case IR_MOVSXD_RR: case IR_IMUL_RR64: case IR_IMUL_RR32:
            return o.r1 != RSP && o.r1 != RBP && o.r2 != RSP && o.r2 != RBP;
        case IR_OR_RI64: case IR_XOR_RI64: case IR_CMP_RI64: case IR_NEG64: case IR_NOT64: return o.r1 != RSP && o.r1 != RBP;
        default: return !is_assembly(o.op);
    }
}

__device__ __forceinline__ uint64_t key_of(uint32_t tu, uint32_t sym) { return (((uint64_t)tu + 1u) << 32) | sym; }
__device__ __forceinline__ uint32_t place_of(uint64_t key, uint32_t cap) { return (uint32_t)((key * 0x9E3779B97F4A7C15ull) >> 40) & (cap - 1u); }

// Which functions can be placed in others? One warp per function.
__global__ void k_find_small(const FuncJob* __restrict__ jobs, const TuEnv* __restrict__ envs, uint32_t num_funcs,
                             const IrOp* __restrict__ ir, const IrFuncMeta* __restrict__ meta, Candidate* __restrict__ found,
                             uint64_t* __restrict__ keys, uint32_t* __restrict__ values, uint32_t cap, InlineLimits limit) {
    const uint32_t warp = (blockIdx.x * blockDim.x + threadIdx.x) >> 5, warps = (gridDim.x * blockDim.x) >> 5, lane = threadIdx.x & 31u;
    for (uint32_t j = warp; j < num_funcs; j += warps) {
        const FuncJob fj = jobs[j];
        const IrFuncMeta fm = meta[j];
        const uint32_t n = fm.ir_len;
        if (lane == 0u) found[j] = Candidate{0u, 0u, 0u};
        if ((fj.func_flags & 512u) || fj.error_code != 0 || n < HEAD + TAIL + 1u || n > limit.leaf + HEAD + TAIL) continue;
        const TuEnv& env = envs[fj.tu_id];
        if (fj.sym_id >= env.num_syms || (env.syms[fj.sym_id].is_weak & (1u | 4u)) || env.syms[fj.sym_id].is_alias) continue;
        const IrOp* ops = ir + fm.ir_off;
        if (ops[0].op != IR_PUSH || ops[0].r1 != RBP || ops[1].op != IR_MOV_RR64 || ops[1].r1 != RBP || ops[1].r2 != RSP ||
            ops[2].op != IR_PROLOGUE_SUB_RSP || ops[2].imm > MAX_FRAME || ops[n - 2u].op != IR_LEAVE || ops[n - 1u].op != IR_RET) continue;
        uint32_t bad = 0u, calls = 0u;
        for (uint32_t i = HEAD + lane; i < n - TAIL; i += 32u) {
            const IrOp o = ops[i];
            if (!movable(o)) bad = 1u;
            if (ir_has_target(o.op) && ((uint32_t)o.imm < HEAD || (uint32_t)o.imm > n - TAIL)) bad = 1u;
            if (o.op == IR_CALL_SYM || o.op == IR_CALL_R64) {
                calls = 1u;
                if (o.op == IR_CALL_SYM && ((uint32_t)o.imm == fj.sym_id || is_setjmp(env, (uint32_t)o.imm))) bad = 1u;
            }
        }
        if (__any_sync(0xFFFFFFFFu, bad != 0u)) continue;
        if (__any_sync(0xFFFFFFFFu, calls != 0u) && n > limit.calling + HEAD + TAIL) continue;
        if (lane != 0u) continue;
        found[j] = Candidate{fm.ir_off, n, ((uint32_t)ops[2].imm + 15u) & ~15u};
        const uint64_t key = key_of(fj.tu_id, fj.sym_id);
        for (uint32_t h = place_of(key, cap);; h = (h + 1u) & (cap - 1u)) {
            const uint64_t old = atomicCAS((unsigned long long*)&keys[h], 0ull, (unsigned long long)key);
            if (old == 0u) { values[h] = j; break; }
            if (old == key) break;
        }
    }
}

// Is operation i the call in the usual form? Returns the first operation of that form.
__device__ uint32_t call_start(const IrOp* ops, uint32_t n, uint32_t i) {
    if (i < 5u || i + 2u >= n) return NOTHING;
    uint32_t j = i;
    for (uint32_t steps = 0;; steps++) {
        if (steps > 12u || j < 5u) return NOTHING;
        const IrOp o = ops[--j];
        if (o.op == IR_SUB_RI64 && o.r1 == RSP) break;
        const bool loads = (o.op == IR_MOV_RM64 || o.op == IR_LEA || o.op == IR_MOVSD_XM || o.op == IR_MOVSS_XM) && o.r2 == RBP &&
                           !(o.op == IR_MOV_RM64 && o.r1 == RSP);
        if (!loads && o.op != IR_MOVQ_RX && o.op != IR_NOP) return NOTHING; // for example arguments on the stack
    }
    const IrOp area = ops[j], back = ops[i + 1u], old = ops[i + 2u];
    if (back.op != IR_ADD_RI64 || back.r1 != RSP || back.imm != area.imm || old.op != IR_MOV_RM64 || old.r1 != RSP || old.r2 != RSP || old.imm != 0)
        return NOTHING;
    const IrOp a = ops[j - 4u], b = ops[j - 3u], c = ops[j - 2u], d = ops[j - 1u];
    if (a.op != IR_MOV_RR64 || a.r1 != R11 || a.r2 != RSP || b.op != IR_SUB_RI64 || b.r1 != RSP || b.imm != 16 || c.op != IR_AND_RI64 ||
        c.r1 != RSP || d.op != IR_MOV_MR64 || d.r1 != RSP || d.r2 != R11 || d.imm != 0) return NOTHING;
    return j - 4u;
}

__global__ void k_place_small(FuncJob* __restrict__ jobs, const TuEnv* __restrict__ envs, uint32_t num_funcs,
                              const uint8_t* __restrict__ shared_code, IrOp* __restrict__ ir, uint32_t* __restrict__ ir_used, uint32_t ir_cap,
                              IrFuncMeta* __restrict__ meta, const Candidate* __restrict__ found, const uint64_t* __restrict__ keys,
                              const uint32_t* __restrict__ values, uint32_t cap, InlineLimits limit, uint32_t* __restrict__ placed) {
    __shared__ InlineShared shared[2];
    InlineShared& ws = shared[threadIdx.x >> 5];
    const uint32_t warp = (blockIdx.x * blockDim.x + threadIdx.x) >> 5, warps = (gridDim.x * blockDim.x) >> 5, lane = threadIdx.x & 31u;
    for (uint32_t j = warp; j < num_funcs; j += warps) {
        const FuncJob fj = jobs[j];
        const IrFuncMeta fm = meta[j];
        const uint32_t n = fm.ir_len;
        // Code that other files share is compared by the names it uses, so it must not depend on other functions.
        if ((fj.func_flags & 512u) || fj.error_code != 0 || (shared_code && shared_code[j]) || n < 12u || n >= (1u << 22)) continue;
        const TuEnv& env = envs[fj.tu_id];
        const IrOp* ops = ir + fm.ir_off;
        if (ops[2].op != IR_PROLOGUE_SUB_RSP) continue;

        const uint32_t size = (n + 31u) / 32u, a = lane * size < n ? lane * size : n, b = a + size < n ? a + size : n;
        auto target = [&](uint32_t i) -> uint32_t { // number of the function that is called at i, if it can be placed there
            const uint64_t key = key_of(fj.tu_id, (uint32_t)ops[i].imm);
            for (uint32_t h = place_of(key, cap);; h = (h + 1u) & (cap - 1u)) {
                if (keys[h] == 0u) return NOTHING;
                if (keys[h] != key) continue;
                const uint32_t f = values[h];
                return f != j && call_start(ops, n, i) != NOTHING ? f : NOTHING;
            }
        };
        uint32_t bad = 0u, mine = 0u;
        for (uint32_t i = a; i < b; i++) {
            const uint8_t op = ops[i].op;
            if (is_assembly(op)) bad = 1u;
            if (op != IR_CALL_SYM) continue;
            if (is_setjmp(env, (uint32_t)ops[i].imm)) bad = 1u;
            else if (target(i) != NOTHING) mine++;
        }
        if (__any_sync(0xFFFFFFFFu, bad != 0u) || !__any_sync(0xFFFFFFFFu, mine != 0u)) continue;
        uint32_t end = mine;
        for (int off = 1; off < 32; off <<= 1) { const uint32_t v = __shfl_up_sync(0xFFFFFFFFu, end, off); if (lane >= (uint32_t)off) end += v; }
        const uint32_t total = __shfl_sync(0xFFFFFFFFu, end, 31);
        uint32_t at = end - mine;
        for (uint32_t i = a; i < b && mine; i++) {
            if (ops[i].op != IR_CALL_SYM) continue;
            const uint32_t f = target(i);
            if (f == NOTHING) continue;
            if (at < MAX_SITES) ws.site[at] = Site{i, f, 0u, 0u};
            at++;
        }
        __syncwarp();
        if (lane == 0u) { // as many as fit
            const uint32_t seen = total < MAX_SITES ? total : MAX_SITES, base = ((uint32_t)ops[2].imm + 15u) & ~15u;
            uint32_t count = 0u, added = 0u, frame = 0u;
            for (uint32_t s = 0; s < seen; s++) {
                const Site t = ws.site[s];
                const Candidate c = found[t.func];
                const uint32_t more = c.len - HEAD - TAIL - 1u;
                if (added + more > limit.growth + n || frame + c.frame > MAX_ADDED_FRAME) continue;
                ws.site[count++] = Site{t.pos, t.func, added, base + frame};
                added += more; frame += c.frame;
            }
            ws.count = count; ws.added = added; ws.new_off = NOTHING;
            if (count) {
                const uint32_t need = n + added;
                uint32_t old = *(volatile uint32_t*)ir_used;
                while (old <= ir_cap && need <= ir_cap - old) {
                    const uint32_t was = atomicCAS(ir_used, old, old + need);
                    if (was == old) { ws.new_off = old; break; }
                    old = was;
                }
            }
        }
        __syncwarp();
        if (ws.new_off == NOTHING) continue;
        IrOp* out = ir + ws.new_off;
        const uint32_t count = ws.count;
        auto moved = [&](uint32_t i) -> uint32_t { // new place of operation i
            uint32_t lo = 0u, hi = count; // calls before i
            while (lo < hi) { const uint32_t m = (lo + hi) / 2u; if (ws.site[m].pos < i) lo = m + 1u; else hi = m; }
            return i + (lo == 0u ? 0u : lo < count ? ws.site[lo].shift : ws.added);
        };
        for (uint32_t i = lane; i < n; i += 32u) {
            IrOp o = ops[i];
            if (ir_has_target(o.op) && (uint32_t)o.imm < n) o.imm = moved((uint32_t)o.imm);
            out[moved(i)] = o;
        }
        __syncwarp();
        for (uint32_t s = 0; s < count; s++) {
            const Site t = ws.site[s];
            const Candidate c = found[t.func];
            const IrOp* from = ir + c.off;
            const uint32_t to = t.pos + t.shift;
            if (lane == 0u && (jobs[t.func].func_flags & FJ_VOLATILE)) atomicOr(&jobs[j].func_flags, FJ_VOLATILE);
            for (uint32_t k = HEAD + lane; k < c.len - TAIL; k += 32u) {
                IrOp o = from[k];
                if (ir_has_target(o.op)) o.imm = to + (uint32_t)o.imm - HEAD;
                else if (o.op == IR_CLABEL) o = IrOp{IR_NOP, 0, 0, 0, 0, 0};
                else if (ir_has_address(o.op) && base_of(o) == RBP && !(o.flags & 0x30u)) o.imm -= (uint64_t)t.frame;
                out[to + k - HEAD] = o;
            }
            if (lane == s % 32u) {
                const uint32_t first = call_start(ops, n, t.pos);
                for (uint32_t k = 0; k < 5u; k++) out[moved(first + k)].op = IR_NOP;
                out[moved(t.pos + 1u)].op = IR_NOP;
                out[moved(t.pos + 2u)].op = IR_NOP;
            }
        }
        __syncwarp();
        if (lane == 0u) {
            const Site t = ws.site[count - 1u];
            out[2].imm = t.frame + found[t.func].frame;
            meta[j].ir_off = ws.new_off;
            meta[j].ir_len = n + ws.added;
            atomicAdd(&placed[0], count);
            atomicAdd(&placed[1], ws.added);
        }
        __syncwarp();
    }
}

} // namespace

void inline_calls(FuncJob* jobs, const TuEnv* envs, uint32_t num_funcs, const uint8_t* shared_code, IrOp* ir,
                  uint32_t* ir_used, uint32_t ir_cap, IrFuncMeta* meta, uint32_t blocks) {
    static uint32_t* placed = nullptr;
    static uint8_t* memory = nullptr;
    static size_t size = 0;
    uint32_t cap = 1024u;
    while (cap < num_funcs * 2u) cap *= 2u;
    const size_t need = (size_t)cap * (sizeof(uint64_t) + sizeof(uint32_t)) + (size_t)num_funcs * sizeof(Candidate);
    if (!placed) CUDA_CHECK(cudaMalloc(&placed, 2 * sizeof(uint32_t)));
    if (need > size) {
        if (memory) CUDA_CHECK(cudaFree(memory));
        size = need + need / 4;
        CUDA_CHECK(cudaMalloc(&memory, size));
    }
    uint64_t* keys = reinterpret_cast<uint64_t*>(memory);
    uint32_t* values = reinterpret_cast<uint32_t*>(keys + cap);
    Candidate* found = reinterpret_cast<Candidate*>(values + cap);

    // Measured with Lua, mbedTLS and SQLite. A second round, which also reaches the calls inside functions that were
    // placed, gave little for the time and the size it cost.
    InlineLimits limit{200u, 40u, 3000u};
    uint32_t rounds = 1u;
    if (auto s = te::get_env(te::EnvVar::INLINE)) sscanf(s->c_str(), "%u,%u,%u,%u", &rounds, &limit.leaf, &limit.calling, &limit.growth); // for tests
    const bool trace = te::get_bool(te::EnvVar::TRACE);
    CUDA_CHECK(cudaMemsetAsync(placed, 0, 2 * sizeof(uint32_t)));
    for (uint32_t r = 0; r < rounds; r++) {
        CUDA_CHECK(cudaMemsetAsync(keys, 0, (size_t)cap * sizeof(uint64_t)));
        k_find_small<<<blocks, 128>>>(jobs, envs, num_funcs, ir, meta, found, keys, values, cap, limit);
        k_place_small<<<blocks * 2, 64>>>(jobs, envs, num_funcs, shared_code, ir, ir_used, ir_cap, meta, found, keys, values, cap, limit, placed);
    }
    if (trace) {
        uint32_t h[2] = {0, 0};
        CUDA_CHECK(cudaMemcpy(h, placed, sizeof(h), cudaMemcpyDeviceToHost));
        fprintf(stderr, "[TRACE] Inlined %u calls, %u operations added\n", h[0], h[1]);
    }
}
