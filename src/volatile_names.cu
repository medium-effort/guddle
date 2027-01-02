// Finds the functions that may use volatile memory.
//
// `_Atomic` counts as volatile here. The parser does not keep `volatile` in its types. The optimizer has to know about it, because it may only reuse a
// value from memory if nothing else can change that memory. So this goes by names: every name that a declaration
// with `volatile` introduces is remembered, and so is every name declared with a typedef of that kind. A function
// that uses the word itself or such a typedef gets FJ_VOLATILE. If it only uses other names of that kind, the
// statements around them are marked, and the parser marks the memory accesses in them. Parameters and names from
// inside a function only count for that function. All this can mark too much, but should never miss anything.
#include "compiler_api.hpp"
#include "optimize.hpp"

namespace {

__device__ __forceinline__ bool is_volatile_word(uint8_t k) { return k == TK_VOLATILE || k == TK_ATOMIC; }

constexpr uint32_t NAME_BITS = 1u << 18, NAME_WORDS = NAME_BITS / 32u, FAR = 4096u;

struct Names {
    uint32_t all[NAME_WORDS];   // everything declared with volatile
    uint32_t types[NAME_WORDS]; // only typedefs
    uint32_t changed, give_up;  // give_up: a declaration was too long to follow
};

__device__ __forceinline__ uint32_t place(uint64_t h) { return (uint32_t)((h ^ (h >> 23) ^ (h >> 41)) & (NAME_BITS - 1u)); }
__device__ __forceinline__ bool has(const uint32_t* set, uint64_t h) { const uint32_t p = place(h); return (set[p >> 5] >> (p & 31u)) & 1u; }
__device__ __forceinline__ bool add(uint32_t* set, uint64_t h) {
    const uint32_t p = place(h), m = 1u << (p & 31u);
    return !(atomicOr(&set[p >> 5], m) & m);
}

// Follows the declaration around token t, which is `volatile` or a typedef with it. Returns false if it cannot.
__device__ bool follow(const TokenStreamSoA& ts, uint32_t t, Names& names) {
    const uint8_t* kind = ts.d_kind;
    const uint32_t n = ts.total_tokens;
    bool parameter = false, type = false;
    uint32_t steps = 0u, inside = 0u; // inside: closed brackets around q. Only braces have an entry in d_match.
    for (uint32_t q = t; q-- > 0u;) {
        if (++steps > FAR) return false;
        const uint8_t k = kind[q];
        if (k == TK_SEMI || k == TK_LBRACE || k == TK_EOF) break;
        if (k == TK_LPAREN && inside == 0u) {
            // A parameter only matters in its own function, whose head is searched too. `(*volatile name)` is none.
            const uint8_t before = q ? kind[q - 1u] : (uint8_t)TK_EOF, a = kind[q + 1u], b = kind[q + 2u < n ? q + 2u : q + 1u];
            if ((before == TK_IDENT || before == TK_RPAREN) && a != TK_STAR && b != TK_STAR && a != TK_LPAREN) return true;
            parameter = true;
            break;
        }
        if (k == TK_TYPEDEF) { type = true; break; }
        if (k == TK_RPAREN || k == TK_RBRACK) inside++;
        if ((k == TK_LPAREN || k == TK_LBRACK) && inside) inside--;
        if (k == TK_RBRACE) {
            const uint32_t m = ts.d_match[q];
            if (m >= q) return false;
            if (m == 0u || kind[m - 1u] == TK_RPAREN) break; // the end of a function
            q = m;
        }
    }
    int depth = 0;
    steps = inside = 0u; // inside: brackets whose contents do not matter
    for (uint32_t q = t + 1u; q < n; q++) {
        if (++steps > FAR) return false;
        const uint8_t k = kind[q], before = kind[q - 1u];
        if (k == TK_SEMI || k == TK_EOF || k == TK_RBRACE) break;
        if (inside) {
            if (k == TK_LPAREN || k == TK_LBRACK) inside++;
            if (k == TK_RPAREN || k == TK_RBRACK) inside--;
            continue;
        }
        if (k == TK_RPAREN) { if (depth == 0) break; depth--; continue; }
        if (k == TK_COMMA && parameter && depth == 0) break;
        if (k == TK_LBRACE && before == TK_RPAREN && depth == 0) break; // the body of a function
        if (k == TK_LBRACK || (k == TK_LPAREN && (before == TK_IDENT || before == TK_RPAREN))) { inside = 1u; continue; } // a size, parameters
        if (k == TK_LBRACE) {
            const uint32_t m = ts.d_match[q]; // initial values or the members of a struct
            if (m <= q || m >= n) return false;
            q = m;
            continue;
        }
        if (k == TK_LPAREN) { depth++; continue; }
        if (k != TK_IDENT) continue;
        const uint8_t next = q + 1u < n ? kind[q + 1u] : (uint8_t)TK_EOF;
        if (next == TK_IDENT || next == TK_STAR || next == TK_CONST || is_volatile_word(next) || next == TK_RESTRICT) continue; // a type
        const uint64_t h = ts.d_val[q];
        add(names.all, h);
        if (type && add(names.types, h)) names.changed = 1u;
    }
    return true;
}

// Marks the words inside functions: what is declared there is not known anywhere else.
__global__ void k_function_words(const FuncJob* __restrict__ jobs, uint32_t num_funcs, uint8_t* __restrict__ local, uint32_t words,
                                 uint8_t* __restrict__ pch_local, uint32_t pch_words) {
    const uint32_t warp = (blockIdx.x * blockDim.x + threadIdx.x) >> 5, warps = (gridDim.x * blockDim.x) >> 5, lane = threadIdx.x & 31u;
    for (uint32_t j = warp; j < num_funcs; j += warps) {
        const FuncJob& fj = jobs[j];
        const bool pch = (fj.func_flags & 256u) && pch_words;
        uint8_t* to = pch ? pch_local : local;
        const uint32_t end = pch ? pch_words : words;
        for (uint32_t t = fj.body_start + lane; t <= fj.body_end && t < end; t += 32u) to[t] = 1u;
    }
}

__global__ void k_volatile_names(const TokenStreamSoA ts, const uint8_t* __restrict__ local, Names* __restrict__ names, bool typedefs) {
    for (uint32_t t = blockIdx.x * blockDim.x + threadIdx.x; t < ts.total_tokens; t += gridDim.x * blockDim.x) {
        const uint8_t k = ts.d_kind[t];
        if (local[t]) continue;
        if (typedefs ? !(k == TK_IDENT && has(names->types, ts.d_val[t])) : !is_volatile_word(k)) continue;
        if ((t > 0u && ts.d_kind[t - 1u] == TK_ASM) || (t > 1u && ts.d_kind[t - 2u] == TK_ASM)) continue;
        if (!follow(ts, t, *names)) names->give_up = 1u;
    }
}

// Marks the functions, and in functions with FJ_VOLATILE_PARTS the words of the statements.
__global__ void k_volatile_functions(const TokenStreamSoA ts, const TokenStreamSoA pch_ts, FuncJob* __restrict__ jobs, uint32_t num_funcs,
                                     const Names* __restrict__ names, uint32_t* __restrict__ count) {
    const uint32_t warp = (blockIdx.x * blockDim.x + threadIdx.x) >> 5, warps = (gridDim.x * blockDim.x) >> 5, lane = threadIdx.x & 31u;
    for (uint32_t j = warp; j < num_funcs; j += warps) {
        FuncJob& fj = jobs[j];
        const TokenStreamSoA& s = ((fj.func_flags & 256u) && pch_ts.d_kind) ? pch_ts : ts;
        const uint8_t* kind = s.d_kind;
        const uint32_t first = fj.body_start, end = fj.body_end < s.total_tokens ? fj.body_end + 1u : s.total_tokens;
        bool all = names->give_up != 0u, some = false, copies_type = false;
        if (lane == 0u && !all) { // the head: its result and parameters
            uint32_t inside = 0u, steps = 0u;
            for (uint32_t q = first < end ? first : 0u; q-- > 0u && !all;) {
                const uint8_t k = kind[q];
                if (k == TK_EOF || (inside == 0u && (k == TK_SEMI || k == TK_RBRACE || k == TK_LBRACE))) break;
                if (k == TK_RPAREN) inside++;
                if (k == TK_LPAREN && inside) inside--;
                all = is_volatile_word(k) || (k == TK_IDENT && has(names->types, s.d_val[q])) || ++steps > FAR;
            }
        }
        for (uint32_t q = first + lane; q < end && !all; q += 32u) {
            const uint8_t k = kind[q];
            if (s.d_flags[q] & TF_VOLATILE) s.d_flags[q] &= (uint16_t)~TF_VOLATILE; // from the previous files
            if (is_volatile_word(k)) all = kind[q - 1u] != TK_ASM;
            if (k == TK_TYPEOF || k == TK_AUTO_TYPE) copies_type = true;
            if (k != TK_IDENT || !has(names->all, s.d_val[q])) continue;
            some = true;
            if (has(names->types, s.d_val[q])) all = true;
            // a.b.name and (&a)->name can be a variable of this function; p->b.name cannot
            uint32_t p = q;
            while (p > first + 2u && kind[p - 1u] == TK_DOT && kind[p - 2u] == TK_IDENT) p -= 2u;
            if (kind[p - 1u] == TK_DOT || (p != q && kind[p - 1u] != TK_ARROW)) all = true;
            if (kind[p - 1u] == TK_ARROW && kind[p - 2u] == TK_RPAREN) {
                uint32_t b = p - 2u, inside = 1u;
                while (b > first && inside) { b--; if (kind[b] == TK_RPAREN) inside++; if (kind[b] == TK_LPAREN) inside--; }
                while (b < p && kind[b] == TK_LPAREN) b++;
                if (kind[b] == TK_AMP) all = true;
            }
        }
        some = __any_sync(0xFFFFFFFFu, some);
        all = __any_sync(0xFFFFFFFFu, all) || (some && __any_sync(0xFFFFFFFFu, copies_type));
        if (some && !all) {
            for (uint32_t q = first + lane; q < end; q += 32u) {
                if (kind[q] != TK_IDENT || !has(names->all, s.d_val[q])) continue;
                auto ends = [&](uint32_t p) { return kind[p] == TK_SEMI || kind[p] == TK_LBRACE || kind[p] == TK_RBRACE; };
                for (uint32_t p = q; p > first && !ends(p); p--) s.d_flags[p] = s.d_flags[p] | TF_VOLATILE;
                uint32_t p = q;
                for (; p < end && !ends(p); p++) s.d_flags[p] = s.d_flags[p] | TF_VOLATILE;
                for (uint32_t k = 0; k < 4u && p + k < end; k++) s.d_flags[p + k] = s.d_flags[p + k] | TF_VOLATILE; // the parser may be past the end
            }
        }
        __syncwarp();
        if (lane == 0u && (all || some)) {
            fj.func_flags |= all ? FJ_VOLATILE : FJ_VOLATILE_PARTS;
            atomicAdd(&count[all ? 0 : 1], 1u);
        }
    }
}

} // namespace

void find_volatile(const TokenStreamSoA& ts, const TokenStreamSoA& pch_ts, FuncJob* jobs, uint32_t num_funcs, uint32_t blocks) {
    static Names* names = nullptr;
    static uint32_t* count = nullptr;
    static uint8_t* local = nullptr;
    static uint32_t local_cap = 0u;
    const uint32_t words = ts.total_tokens, pch_words = pch_ts.d_kind ? pch_ts.total_tokens : 0u;
    if (!names) { CUDA_CHECK(cudaMalloc(&names, sizeof(Names))); CUDA_CHECK(cudaMalloc(&count, 2 * sizeof(uint32_t))); }
    if (words + pch_words > local_cap) {
        if (local) CUDA_CHECK(cudaFree(local));
        local_cap = words + pch_words + (words + pch_words) / 4u;
        CUDA_CHECK(cudaMalloc(&local, local_cap));
    }
    CUDA_CHECK(cudaMemsetAsync(local, 0, words + pch_words));
    k_function_words<<<blocks, 128>>>(jobs, num_funcs, local, words, local + words, pch_words);
    CUDA_CHECK(cudaMemsetAsync(names, 0, sizeof(Names)));
    CUDA_CHECK(cudaMemsetAsync(count, 0, 2 * sizeof(uint32_t)));
    // First the word itself, then as often as there are typedefs of typedefs
    for (uint32_t round = 0; ; round++) {
        k_volatile_names<<<blocks, 256>>>(ts, local, names, round != 0u);
        if (pch_words) k_volatile_names<<<blocks, 256>>>(pch_ts, local + words, names, round != 0u);
        uint32_t state[2];
        CUDA_CHECK(cudaMemcpy(state, &names->changed, sizeof(state), cudaMemcpyDeviceToHost));
        if (state[1] || !state[0]) break;
        state[0] = 0u; state[1] = round > 30u;
        CUDA_CHECK(cudaMemcpy(&names->changed, state, sizeof(state), cudaMemcpyHostToDevice));
        if (state[1]) break;
    }
    k_volatile_functions<<<blocks, 128>>>(ts, pch_ts, jobs, num_funcs, names, count);
    if (drv::tool_env::get_bool(drv::tool_env::EnvVar::TRACE)) {
        uint32_t n[2];
        CUDA_CHECK(cudaMemcpy(n, count, sizeof(n), cudaMemcpyDeviceToHost));
        fprintf(stderr, "[TRACE] Of %u functions, %u may use volatile memory everywhere and %u in some statements\n", num_funcs, n[0], n[1]);
    }
}
