#include "read_decls.cuh"

// Multi-Warp Giant-TU Phase 3A Parallel Read-Only Pre-Scanner (GIANT_W=8 warps per giant TU across all 82 SMs!)
__global__ __launch_bounds__(32, 10) void k_arch_d_decl_prescan_giant(
    TokenStreamSoA ts,
    const TuDesc* __restrict__ d_tus,
    const uint32_t* __restrict__ d_giant_tus,
    uint32_t n_giant,
    PreDeclItem* __restrict__ d_pre_items,
    uint32_t* __restrict__ d_pre_cnts)
{
    uint32_t g = blockIdx.x / GIANT_W;
    uint32_t w = blockIdx.x % GIANT_W;
    if (g >= n_giant) return;
    uint32_t lane = threadIdx.x;
    uint32_t tu = d_giant_tus[g];
    uint32_t t_start = d_tus[tu].tok_start;
    uint32_t t_count = d_tus[tu].tok_count;
    uint32_t t_end   = t_start + t_count;
    uint32_t step = t_count / GIANT_W;
    uint32_t cs = (w == 0u) ? t_start : find_safe_tu_cut_warp(ts, t_start + w * step, t_start, t_end, lane);
    uint32_t ce = (w + 1u == GIANT_W) ? t_end : find_safe_tu_cut_warp(ts, t_start + (w + 1u) * step, t_start, t_end, lane);
    uint32_t cnt = 0u;
    if (cs < ce) {
        PreDeclItem* my_out = d_pre_items + (size_t)(g * GIANT_W + w) * MAX_PRE_PER_CHUNK;
        run_giant_tu_prescan_warp(ts, cs, ce, my_out, MAX_PRE_PER_CHUNK, cnt, lane);
    }
    if (lane == 0) d_pre_cnts[g * GIANT_W + w] = cnt;
}

// Persistent LPT work-stealing 32-Thread Warp-Cooperative Phase 3A Decl Pass!
// Uses ~9 KB SMEM (256 sym + 128 tag + ConstEval stacks + 32-func batch) -> 7 blocks/SM at 50% carveout (64KB SMEM + 64KB L1D)!
__global__ __launch_bounds__(32, 7) void k_arch_d_decl_pass(
    TokenStreamSoA ts,
    TuDesc* __restrict__ d_tus,
    const uint32_t* __restrict__ d_tu_order,
    uint32_t num_tus,
    uint32_t* __restrict__ d_next_tu,
    TuEnv* __restrict__ d_envs,
    FuncJob* __restrict__ d_raw_jobs,
    uint32_t max_jobs_per_tu,
    uint32_t* __restrict__ d_tu_func_counts,
    DeclScratch* __restrict__ d_decl_scratches,
    DeferredFuncDecl* __restrict__ d_deferred,
    uint32_t* __restrict__ d_deferred_cnt,
    uint32_t max_deferred,
    DeferredStructDef* __restrict__ d_def_structs,
    uint32_t* __restrict__ d_def_struct_cnt,
    uint32_t max_def_structs,
    uint32_t* __restrict__ d_trace,
    DeferredGlobalInit* __restrict__ d_def_inits,
    uint32_t* __restrict__ d_def_init_cnt,
    uint32_t max_def_inits,
    const int32_t* __restrict__ d_tu_giant_idx,
    const PreDeclItem* __restrict__ d_pre_items,
    const uint32_t* __restrict__ d_pre_cnts)
{
    __shared__ DeclHotCache s_hot;
    __shared__ WarpDeclSmem s_ws;
    __shared__ uint32_t     s_slot;
    uint32_t wid  = blockIdx.x;
    uint32_t lane = threadIdx.x;
    DeclScratch* my_dscr = &d_decl_scratches[wid];
    while (true) {
        if (lane == 0) s_slot = atomicAdd(d_next_tu, 1u);
        __syncwarp();
        uint32_t slot = s_slot;
        if (slot >= num_tus) break;
        uint32_t tu = d_tu_order ? d_tu_order[slot] : slot;
        uint64_t t0 = (lane == 0 && d_trace) ? clock64() : 0ULL;
        // 32-lane parallel SMEM hot-cache clear (~12 cycles!)
        for (uint32_t i = lane; i < DHC_SYM_CAP; i += 32u) s_hot.sym_meta[i] = 0u;
        for (uint32_t i = lane; i < DHC_TAG_CAP; i += 32u) s_hot.tag_len[i]  = 0u;
        __syncwarp();
        uint32_t init_jobs = 0;
        uint32_t cnt = 0;
        if (lane == 0) {
            d_envs[tu].hot_cache = &s_hot;
            init_jobs = d_tu_func_counts[tu];
            cnt = init_jobs;
        }
        int32_t gidx = (d_tu_giant_idx && d_pre_items && d_pre_cnts) ? d_tu_giant_idx[tu] : -1;
        const PreDeclItem* my_pre = (gidx >= 0) ? (d_pre_items + (size_t)gidx * GIANT_W * MAX_PRE_PER_CHUNK) : nullptr;
        const uint32_t*    my_pc  = (gidx >= 0) ? (d_pre_cnts  + (size_t)gidx * GIANT_W) : nullptr;
        uint32_t stats3a[3] = {0u, 0u, 0u};
        run_tu_decl_pass_dev_warp(
            ts, d_tus[tu], d_envs[tu], d_raw_jobs + (size_t)tu * max_jobs_per_tu,
            max_jobs_per_tu, cnt, my_dscr, init_jobs, s_ws,
            d_deferred, d_deferred_cnt, max_deferred,
            d_def_structs, d_def_struct_cnt, max_def_structs,
            d_def_inits, d_def_init_cnt, max_def_inits,
            d_trace ? stats3a : nullptr, my_pre, my_pc);
        if (lane == 0) {
            d_envs[tu].hot_cache = nullptr;
            d_tu_func_counts[tu] = cnt;
            d_tus[tu].func_count = cnt;
            if (d_trace) {
                uint32_t kclk = (uint32_t)((clock64() - t0) >> 10);
                if (kclk > atomicMax(d_trace + 0, kclk)) {
                    d_trace[1] = tu;
                    d_trace[2] = d_tus[tu].tok_count;
                    d_trace[3] = stats3a[0];
                    d_trace[4] = stats3a[1];
                    d_trace[5] = stats3a[2];
                }
            }
        }
        __syncwarp();
    }
}

// Phase 3B-Struct Part 1A (TIER-1 FAST PATH): Ultra-Lean 32-Thread SMEM Parser (REG<=51, STACK=0, 8 blocks/SM = 256 thr/SM!)
// Captures ~78% of all structs (<=12 simple fields) in ~1.3ms/wave with ZERO warp divergence!
__global__ __launch_bounds__(32, 8) void k_arch_d_decl_deferred_structs_fast(
    TokenStreamSoA ts,
    DeferredStructDef* __restrict__ d_def_structs,
    const uint32_t* __restrict__ d_def_struct_cnt,
    uint32_t max_def_structs,
    TuEnv* __restrict__ d_envs,
    uint32_t* __restrict__ d_slow_structs,
    uint32_t* __restrict__ d_slow_cnt)
{
    __shared__ FieldRec s_fbuf[32 * 12]; // 12,288 B SMEM -> 8 blocks/SM = 98 KB SMEM (256 threads/SM, STACK=0)!
    uint32_t n = *d_def_struct_cnt;
    if (n > max_def_structs) n = max_def_structs;
    if (n == 0u) return;
    uint32_t n_chunks = (n + 31u) >> 5;
    uint32_t lane = threadIdx.x;
    FieldRec* my_fbuf = s_fbuf + lane * 12u;
    for (uint32_t c = blockIdx.x; c < n_chunks; c += gridDim.x) {
        uint32_t idx = (c << 5) + lane;
        bool need_slow = false;
        if (idx < n) {
            DeferredStructDef& def = d_def_structs[idx];
            if (!def.done && !def.parsed) {
                if (!run_deferred_struct_parse_fast_dev(ts, def, d_envs[def.tu_id], my_fbuf, 12u)) {
                    need_slow = true;
                }
            }
        }
        uint32_t smask = __ballot_sync(0xFFFFFFFFu, need_slow);
        if (smask != 0u) {
            uint32_t base = 0u;
            if (lane == 0u) base = atomicAdd(d_slow_cnt, (uint32_t)__popc(smask));
            base = __shfl_sync(0xFFFFFFFFu, base, 0);
            if (need_slow) {
                uint32_t off = (uint32_t)__popc(smask & ((1u << lane) - 1u));
                if (base + off < max_def_structs) d_slow_structs[base + off] = idx;
            }
        }
    }
}

// Phase 3B-Struct Part 1B (SLOW PATH): Zero-divergence 1-thread-per-block parser (16 blocks/SM = 1,312 workers across 82 SMs!)
__global__ void k_arch_d_decl_deferred_structs_slow(
    TokenStreamSoA ts,
    DeferredStructDef* __restrict__ d_def_structs,
    const uint32_t* __restrict__ d_slow_structs,
    uint32_t n_slow,
    uint32_t* __restrict__ d_def_struct_cnt,
    uint32_t max_def_structs,
    uint32_t* __restrict__ d_next_struct,
    TuEnv* __restrict__ d_envs,
    DeclScratch* __restrict__ d_decl_scratches)
{
    if (n_slow == 0u) return;
    DeclScratch* my_dscr = &d_decl_scratches[blockIdx.x];
    uint32_t step = (n_slow > 512u) ? 4u : 1u;
    while (true) {
        uint32_t base = atomicAdd(d_next_struct, step);
        if (base >= n_slow) break;
        uint32_t end = (base + step < n_slow) ? (base + step) : n_slow;
        for (uint32_t slot = base; slot < end; slot++) {
            uint32_t idx = d_slow_structs[slot];
            DeferredStructDef& def = d_def_structs[idx];
            if (!def.done && !def.parsed) {
                run_deferred_struct_parse_dev(ts, def, d_envs[def.tu_id], my_dscr,
                                              d_def_structs, d_def_struct_cnt, max_def_structs);
            }
        }
    }
}

// Phase 3B-Struct Part 1 (legacy all-in-one, kept for PCH): Zero-divergence 1-thread-per-block parallel field-list parser
__global__ void k_arch_d_decl_deferred_structs(
    TokenStreamSoA ts,
    DeferredStructDef* __restrict__ d_def_structs,
    uint32_t* __restrict__ d_def_struct_cnt,
    uint32_t max_def_structs,
    uint32_t* __restrict__ d_next_struct,
    TuEnv* __restrict__ d_envs,
    DeclScratch* __restrict__ d_decl_scratches)
{
    uint32_t n = *d_def_struct_cnt;
    if (n > max_def_structs) n = max_def_structs;
    if (n == 0u) return;
    DeclScratch* my_dscr = &d_decl_scratches[blockIdx.x];
    while (true) {
        uint32_t base = atomicAdd(d_next_struct, 8u);
        if (base >= n) break;
        uint32_t end = (base + 8u < n) ? (base + 8u) : n;
        for (uint32_t idx = base; idx < end; idx++) {
            DeferredStructDef& def = d_def_structs[idx];
            if (!def.done && !def.parsed) {
                run_deferred_struct_parse_dev(ts, def, d_envs[def.tu_id], my_dscr,
                                              d_def_structs, d_def_struct_cnt, max_def_structs);
            }
        }
    }
}

// Phase 3B-Struct Part 2 (Pass 0): Parallel SysV AMD64 byte/bitfield layout + compact active-list emission!
__global__ void k_arch_d_layout_deferred_structs(
    DeferredStructDef* __restrict__ d_def_structs,
    const uint32_t* __restrict__ d_def_struct_cnt,
    uint32_t max_def_structs,
    TuEnv* __restrict__ d_envs,
    uint32_t pass_tag,
    uint32_t force_complete,
    uint32_t* __restrict__ d_pend_out,
    uint32_t* __restrict__ d_pend_cnt)
{
    uint32_t n = *d_def_struct_cnt;
    if (n > max_def_structs) n = max_def_structs;
    uint32_t lane = threadIdx.x & 31u;
    for (uint32_t base = (blockIdx.x * blockDim.x) + (threadIdx.x & ~31u); base < n; base += gridDim.x * blockDim.x) {
        uint32_t i = base + lane;
        bool still_pend = false;
        if (i < n) {
            DeferredStructDef& def = d_def_structs[i];
            if (!def.done) {
                run_deferred_struct_layout_dev(def, d_envs[def.tu_id], force_complete != 0u, d_def_structs, (uint8_t)pass_tag);
                if (!def.done) still_pend = true;
            }
        }
        if (d_pend_cnt) { // without d_pend_out they are only counted
            uint32_t pm = __ballot_sync(0xFFFFFFFFu, still_pend);
            if (pm != 0u) {
                uint32_t wbase = 0u;
                if (lane == 0u) wbase = atomicAdd(d_pend_cnt, (uint32_t)__popc(pm));
                wbase = __shfl_sync(0xFFFFFFFFu, wbase, 0);
                if (still_pend && d_pend_out) {
                    uint32_t off = (uint32_t)__popc(pm & ((1u << lane) - 1u));
                    if (wbase + off < max_def_structs) d_pend_out[wbase + off] = i;
                }
            }
        }
    }
}

// Phase 3B-Struct Part 2 (all later passes): Active-list-only layout pass (reads ONLY still-incomplete structs!)
__global__ void k_arch_d_layout_deferred_structs_list(
    DeferredStructDef* __restrict__ d_def_structs,
    const uint32_t* __restrict__ d_pend_in,
    uint32_t n_in,
    uint32_t max_def_structs,
    TuEnv* __restrict__ d_envs,
    uint32_t pass_tag,
    uint32_t force_complete,
    uint32_t* __restrict__ d_pend_out,
    uint32_t* __restrict__ d_pend_cnt)
{
    uint32_t lane = threadIdx.x & 31u;
    for (uint32_t base = (blockIdx.x * blockDim.x) + (threadIdx.x & ~31u); base < n_in; base += gridDim.x * blockDim.x) {
        uint32_t slot = base + lane;
        uint32_t idx = (slot < n_in) ? d_pend_in[slot] : 0u;
        bool still_pend = false;
        if (slot < n_in) {
            DeferredStructDef& def = d_def_structs[idx];
            if (!def.done) {
                run_deferred_struct_layout_dev(def, d_envs[def.tu_id], force_complete != 0u, d_def_structs, (uint8_t)pass_tag);
                if (!def.done) still_pend = true;
            }
        }
        if (d_pend_out && d_pend_cnt) {
            uint32_t pm = __ballot_sync(0xFFFFFFFFu, still_pend);
            if (pm != 0u) {
                uint32_t wbase = 0u;
                if (lane == 0u) wbase = atomicAdd(d_pend_cnt, (uint32_t)__popc(pm));
                wbase = __shfl_sync(0xFFFFFFFFu, wbase, 0);
                if (still_pend) {
                    uint32_t off = (uint32_t)__popc(pm & ((1u << lane) - 1u));
                    if (wbase + off < max_def_structs) d_pend_out[wbase + off] = idx;
                }
            }
        }
    }
}

// Phase 3B (PCH eager): Massively parallel high-occupancy TU-chunked deferred function signature parser across ALL 82 SMs!
__global__ __launch_bounds__(32, 10) void k_arch_d_decl_deferred_funcs(
    TokenStreamSoA ts,
    DeferredFuncDecl* __restrict__ d_deferred,
    const uint32_t* __restrict__ d_deferred_cnt,
    uint32_t max_deferred,
    TuEnv* __restrict__ d_envs,
    FuncJob* __restrict__ d_raw_jobs,
    uint32_t max_jobs_per_tu)
{
    __shared__ FuncParamRec s_pbuf[32 * 8]; // 6,144 B SMEM -> 10 blocks/SM = 320 threads/SM!
    uint32_t n_def = *d_deferred_cnt;
    if (n_def > max_deferred) n_def = max_deferred;
    uint32_t n_chunks = (n_def + 31u) >> 5;
    FuncParamRec* my_pbuf = s_pbuf + threadIdx.x * 8u;
    for (uint32_t c = blockIdx.x; c < n_chunks; c += gridDim.x) {
        uint32_t i = (c << 5) + threadIdx.x;
        if (i >= n_def) continue;
        const DeferredFuncDecl& df = d_deferred[i];
        if (df.skip) continue;
        run_deferred_func_decl_dev(ts, df, d_envs[df.tu_id],
                                   d_raw_jobs + (size_t)df.tu_id * max_jobs_per_tu, my_pbuf, 8u, d_deferred);
    }
}

// Phase 3B-Func LAZY (Post-BFS!): Parses signatures ONLY for BFS-alive functions & prototypes actually referenced by live code!
// Cuts 4.87M raw deferred funcs down to ~200K (~20x fewer signatures parsed & TypeRec/ParamRec writes!)
__global__ __launch_bounds__(32, 10) void k_arch_d_decl_deferred_funcs_lazy(
    TokenStreamSoA ts,
    DeferredFuncDecl* __restrict__ d_deferred,
    const uint32_t* __restrict__ d_live_def_idx,
    uint32_t n_live_def,
    uint32_t max_deferred,
    TuEnv* __restrict__ d_envs,
    FuncJob* __restrict__ d_flat_raw,
    const uint32_t* __restrict__ d_foff)
{
    __shared__ FuncParamRec s_pbuf[32 * 8]; // 6,144 B SMEM -> 10 blocks/SM = 320 threads/SM!
    uint32_t n_chunks = (n_live_def + 31u) >> 5;
    FuncParamRec* my_pbuf = s_pbuf + threadIdx.x * 8u;
    for (uint32_t c = blockIdx.x; c < n_chunks; c += gridDim.x) {
        uint32_t slot = (c << 5) + threadIdx.x;
        if (slot >= n_live_def) continue;
        uint32_t didx = d_live_def_idx[slot];
        if (didx >= max_deferred) continue;
        const DeferredFuncDecl& df = d_deferred[didx];
        if (df.skip) continue;
        FuncJob* tu_jobs = (df.job_slot != UINT32_MAX) ? (d_flat_raw + d_foff[df.tu_id]) : nullptr;
        run_deferred_func_decl_dev(ts, df, d_envs[df.tu_id], tu_jobs, my_pbuf, 8u, d_deferred);
    }
}

// Multi-Warp Expansion for Giant Phase 3B-Init Arrays & Structs (>4096 tokens):
// 1. Giant TY_STRUCT of braced array fields (e.g. FFmpeg `twinvqdec.c` `tab`, 195K tokens, 79 fields!) -> 1 warp per field across all 82 SMs!
// 2. 2D int-expr arrays (e.g. Linux `crc32table_be[8][256]`) -> expand into R independent 1D row sub-jobs!
// 3. 1D positional braced arrays (e.g. FFmpeg `avcodec_options[]`) -> split into 8-16 warp-parallel slice sub-jobs!
__global__ void k_expand_big_inits(
    TokenStreamSoA ts,
    DeferredGlobalInit* __restrict__ d_inits,
    uint32_t orig_n,
    uint32_t* __restrict__ d_init_cnt,
    uint32_t max_def_inits,
    const TuEnv* __restrict__ d_envs)
{
    uint32_t i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= orig_n) return;
    DeferredGlobalInit di = d_inits[i];
    if (di.pad[0] != 0u || di.rbrace <= di.lbrace + 4096u) return;

    const TuEnv& env = d_envs[di.tu_id];
    if (di.decl_tid >= env.max_types) return;
    const TypeRec& vt = env.types[di.decl_tid];
    const uint8_t* kinds = ts.d_kind;
    if (!ts.d_match) return;

    // Case 0: Giant TY_STRUCT of braced fields (e.g. FFmpeg twinvqdec.c `tab`, 79 designated array fields = 195K tokens!)
    if (vt.kind == TY_STRUCT && vt.is_complete && vt.members_count >= 2u) {
        uint32_t p = di.lbrace + 1u;
        uint32_t fidx = 0u;
        uint32_t n_sub = 0u;
        uint64_t seen0 = 0ULL, seen1 = 0ULL;
        int32_t  last_fidx = -1;
        bool ok = true;
        while (p < di.rbrace) {
            uint8_t k = __ldg(kinds + p);
            if (k == TK_DOT) {
                if (p + 3u >= di.rbrace || __ldg(kinds + p + 1u) != TK_IDENT || __ldg(kinds + p + 2u) != TK_ASSIGN) {
                    ok = false; break;
                }
                uint64_t fh = __ldg(ts.d_val + p + 1u);
                uint32_t fl = __ldg(ts.d_len + p + 1u);
                uint32_t found = vt.members_count;
                for (uint32_t m = 0u; m < vt.members_count; m++) {
                    const FieldRec& cf = env.fields[vt.members_start + m];
                    if (!cf.is_anon && cf.name_hash == fh && cf.name_len == fl) { found = m; break; }
                }
                if (found >= vt.members_count) { ok = false; break; }
                fidx = found;
                p += 3u;
            }
            if (fidx >= vt.members_count) { ok = false; break; }
            const FieldRec& f = env.fields[vt.members_start + fidx];
            if (f.bit_width > 0 || f.is_anon || f.type_id >= env.max_types) { ok = false; break; }
            const TypeRec& ft = env.types[f.type_id];
            if (!ft.is_complete || ft.size == 0u) { ok = false; break; }
            if (__ldg(kinds + p) != TK_LBRACE) { ok = false; break; }
            uint32_t er = ts.d_match[p];
            if (er == UINT32_MAX || er >= di.rbrace) { ok = false; break; }
            // Guarantee zero duplicate writes to the same field!
            if (fidx < 64u) {
                uint64_t bit = 1ULL << fidx;
                if (seen0 & bit) { ok = false; break; }
                seen0 |= bit;
            } else if (fidx < 128u) {
                uint64_t bit = 1ULL << (fidx - 64u);
                if (seen1 & bit) { ok = false; break; }
                seen1 |= bit;
            } else {
                if ((int32_t)fidx <= last_fidx) { ok = false; break; }
            }
            last_fidx = (int32_t)fidx;
            n_sub++;
            fidx++;
            p = er + 1u;
            if (p < di.rbrace && __ldg(kinds + p) == TK_COMMA) p++;
        }
        if (ok && n_sub >= 2u) {
            uint32_t base = atomicAdd(d_init_cnt, n_sub);
            if (base + n_sub <= max_def_inits) {
                p = di.lbrace + 1u;
                fidx = 0u;
                uint32_t k = 0u;
                while (p < di.rbrace && k < n_sub) {
                    if (__ldg(kinds + p) == TK_DOT) {
                        uint64_t fh = __ldg(ts.d_val + p + 1u);
                        uint32_t fl = __ldg(ts.d_len + p + 1u);
                        for (uint32_t m = 0u; m < vt.members_count; m++) {
                            const FieldRec& cf = env.fields[vt.members_start + m];
                            if (!cf.is_anon && cf.name_hash == fh && cf.name_len == fl) { fidx = m; break; }
                        }
                        p += 3u;
                    }
                    const FieldRec& f = env.fields[vt.members_start + fidx];
                    const TypeRec& ft = env.types[f.type_id];
                    uint32_t er = ts.d_match[p];
                    d_inits[base + k++] = { di.tu_id, di.sid, f.type_id, di.doff + f.offset,
                                            ft.size, di.al, p, er, di.vsec, {0, 0, 0} };
                    fidx++;
                    p = er + 1u;
                    if (p < di.rbrace && __ldg(kinds + p) == TK_COMMA) p++;
                }
                d_inits[i].pad[0] = 255u; // mark original struct init expanded!
            }
        }
        return;
    }

    if (vt.kind != TY_ARRAY || !vt.is_complete || vt.base >= env.max_types) return;
    const TypeRec& et = env.types[vt.base];
    if (et.size == 0u) return;

    uint8_t fk1 = __ldg(kinds + di.lbrace + 1u);

    // Case 2b: Designated braced STRUCT array `[idx] = { ... }, [idx] = { ... }` (e.g. FFmpeg `av_pix_fmt_descriptors`, 18K tokens!)
    // Every element has its own explicit `[idx] =` designator -> every slice shares `di.doff` and runs across 8-16 warps in parallel!
    if (fk1 == TK_LBRACK && et.kind == TY_STRUCT) {
        uint32_t p = di.lbrace + 1u;
        uint32_t nelems = 0u;
        bool ok = true;
        while (p < di.rbrace) {
            if (__ldg(kinds + p) != TK_LBRACK) { ok = false; break; }
            uint32_t q = p + 1u;
            uint32_t qlim = (p + 64u < di.rbrace) ? (p + 64u) : di.rbrace;
            int brd = 1;
            while (q < qlim && brd > 0) {
                uint8_t qk = __ldg(kinds + q);
                if (qk == TK_LBRACK) brd++;
                else if (qk == TK_RBRACK) brd--;
                else if (qk == TK_ELLIPSIS) { ok = false; break; }
                if (brd > 0) q++;
            }
            if (!ok || brd != 0 || q + 2u >= di.rbrace || __ldg(kinds + q + 1u) != TK_ASSIGN ||
                __ldg(kinds + q + 2u) != TK_LBRACE) { ok = false; break; }
            uint32_t er = ts.d_match[q + 2u];
            if (er == UINT32_MAX || er >= di.rbrace) { ok = false; break; }
            nelems++;
            p = er + 1u;
            if (p < di.rbrace && __ldg(kinds + p) == TK_COMMA) p++;
        }
        if (ok && nelems >= 32u) {
            uint32_t S = (nelems >= 64u && (di.rbrace - di.lbrace) > 12288u) ? 16u : 8u;
            uint32_t per = (nelems + S - 1u) / S;
            uint32_t actual_s = (nelems + per - 1u) / per;
            uint32_t base = atomicAdd(d_init_cnt, actual_s);
            if (base + actual_s <= max_def_inits) {
                p = di.lbrace + 1u;
                uint32_t el = 0u;
                for (uint32_t s = 0u; s < actual_s; s++) {
                    uint32_t s_tok_start = p;
                    uint32_t s_tok_end   = p;
                    uint32_t target = (el + per < nelems) ? (el + per) : nelems;
                    while (el < target) {
                        uint32_t q = p + 1u;
                        int brd = 1;
                        while (q < di.rbrace && brd > 0) {
                            uint8_t qk = __ldg(kinds + q);
                            if (qk == TK_LBRACK) brd++; else if (qk == TK_RBRACK) brd--;
                            if (brd > 0) q++;
                        }
                        uint32_t er = ts.d_match[q + 2u];
                        s_tok_end = er + 1u;
                        p = er + 1u;
                        if (p < di.rbrace && __ldg(kinds + p) == TK_COMMA) p++;
                        el++;
                    }
                    d_inits[base + s] = { di.tu_id, di.sid, di.decl_tid, di.doff,
                                          di.sz, di.al, s_tok_start, s_tok_end, di.vsec, {1, 0, 0} };
                }
                d_inits[i].pad[0] = 255u; // mark original expanded!
            }
        }
        return;
    }

    if (fk1 != TK_LBRACE) return;

    // Validate all outer elements are positional `{ ... }` with valid d_match (no `[idx]=` designators!)
    uint32_t p = di.lbrace + 1u;
    uint32_t nelems = 0u;
    bool ok = true;
    while (p < di.rbrace) {
        if (__ldg(kinds + p) != TK_LBRACE) { ok = false; break; }
        uint32_t er = ts.d_match[p];
        if (er == UINT32_MAX || er >= di.rbrace) { ok = false; break; }
        nelems++;
        p = er + 1u;
        if (p < di.rbrace && __ldg(kinds + p) == TK_COMMA) p++;
    }
    if (!ok || nelems == 0u || nelems > vt.array_len) return;

    // Case 1: 2D/3D positional array with <=16 outer rows (e.g. Linux `crc32table_be[8][256]`, FFmpeg `long_codes_def[3][125][224]`)!
    if (et.kind == TY_ARRAY && et.is_complete && nelems >= 2u && nelems <= 16u) {
        uint32_t base = atomicAdd(d_init_cnt, nelems);
        if (base + nelems <= max_def_inits) {
            p = di.lbrace + 1u;
            for (uint32_t r = 0; r < nelems; r++) {
                uint32_t er = ts.d_match[p];
                d_inits[base + r] = { di.tu_id, di.sid, vt.base, di.doff + r * et.size,
                                      et.size, di.al, p, er, di.vsec, {0, 0, 0} };
                p = er + 1u;
                if (p < di.rbrace && __ldg(kinds + p) == TK_COMMA) p++;
            }
            d_inits[i].pad[0] = 255u; // mark original expanded!
        }
        return;
    }

    // Case 2: 1D positional braced STRUCT array (e.g. FFmpeg `avcodec_options[]`) -> split into 8-16 warp-sized slices!
    // (Skip pure-numeric 2D arrays so they stay on fast 32-lane `warp_exec_flat_struct_or_2d`!)
    if (et.kind == TY_STRUCT && nelems >= 32u) {
        uint32_t S = (nelems >= 64u && (di.rbrace - di.lbrace) > 16384u) ? 16u : 8u;
        uint32_t per = (nelems + S - 1u) / S;
        uint32_t actual_s = (nelems + per - 1u) / per;
        uint32_t base = atomicAdd(d_init_cnt, actual_s);
        if (base + actual_s <= max_def_inits) {
            p = di.lbrace + 1u;
            uint32_t el = 0u;
            for (uint32_t s = 0; s < actual_s; s++) {
                uint32_t s_start_el = el;
                uint32_t s_tok_start = p;
                uint32_t s_tok_end = p;
                uint32_t target = (el + per < nelems) ? (el + per) : nelems;
                while (el < target) {
                    uint32_t er = ts.d_match[p];
                    s_tok_end = er + 1u;
                    p = er + 1u;
                    if (p < di.rbrace && __ldg(kinds + p) == TK_COMMA) p++;
                    el++;
                }
                d_inits[base + s] = { di.tu_id, di.sid, di.decl_tid, di.doff + s_start_el * et.size,
                                      di.sz, di.al, s_tok_start, s_tok_end, di.vsec, {1, 0, 0} };
            }
            d_inits[i].pad[0] = 255u; // mark original expanded!
        }
    }
}

__global__ void k_extract_init_lens(
    const DeferredGlobalInit* __restrict__ d_inits, uint32_t n,
    uint32_t* __restrict__ d_keys, uint32_t* __restrict__ d_vals)
{
    uint32_t i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i < n) {
        d_keys[i] = (d_inits[i].pad[0] == 255u) ? 0u : (d_inits[i].rbrace - d_inits[i].lbrace);
        d_vals[i] = i;
    }
}

// Phase 3B-Init: Massively parallel 32-lane warp-cooperative global initializer pass across ALL 82 SMs!
// Runs AFTER Phase 3B-Struct so all struct layouts are complete and sym_hash is RO!
__global__ __launch_bounds__(32, 7) void k_arch_d_decl_deferred_inits(
    TokenStreamSoA ts,
    const DeferredGlobalInit* __restrict__ d_def_inits,
    const uint32_t* __restrict__ d_init_order,
    const uint32_t* __restrict__ d_def_init_cnt,
    uint32_t max_def_inits,
    uint32_t* __restrict__ d_next_init,
    TuEnv* __restrict__ d_envs,
    DeferredFuncDecl* __restrict__ d_deferred,
    uint32_t* __restrict__ d_init_trace)
{
    __shared__ WarpDeclSmem s_ws;
    __shared__ uint32_t     s_idx;
    uint32_t n = *d_def_init_cnt;
    if (n > max_def_inits) n = max_def_inits;
    if (n == 0u) return;
    uint32_t lane = threadIdx.x;
    while (true) {
        if (lane == 0) s_idx = atomicAdd(d_next_init, 1u);
        __syncwarp();
        uint32_t slot = s_idx;
        if (slot >= n) break;
        uint32_t idx = d_init_order ? d_init_order[slot] : slot;
        const DeferredGlobalInit di = d_def_inits[idx];
        if (di.pad[0] == 255u) continue;
        uint64_t t0 = (lane == 0 && d_init_trace) ? clock64() : 0ULL;
        uint32_t mode_fb = 0u;
        run_deferred_global_init_warp(ts, di, d_envs[di.tu_id], s_ws, lane, d_deferred,
                                      d_init_trace ? &mode_fb : nullptr);
        if (lane == 0 && d_init_trace) {
            if (mode_fb & 1u) atomicAdd(d_init_trace + 6, 1u);
            uint32_t kclk = (uint32_t)((clock64() - t0) >> 10);
            if (kclk > atomicMax(d_init_trace + 0, kclk)) {
                const TuEnv& te = d_envs[di.tu_id];
                uint32_t vtk = (di.decl_tid < te.max_types) ? te.types[di.decl_tid].kind : 255u;
                uint32_t etk = (vtk == TY_ARRAY && te.types[di.decl_tid].base < te.max_types)
                               ? te.types[te.types[di.decl_tid].base].kind : 255u;
                d_init_trace[1] = di.tu_id;
                d_init_trace[2] = di.sid;
                d_init_trace[3] = di.rbrace - di.lbrace;
                d_init_trace[4] = (vtk << 8) | etk;
                d_init_trace[5] = mode_fb;
            }
        }
        __syncwarp();
    }
}

// ============================================================
// 256-Thread-Per-Array GPU-Parallel Deferred Local Static Array Initializer!
// Crushes FFmpeg xbmdec.c:get_nibble & xpmdec.c:hex_char_to_number (75K toks: 98ms -> <0.3ms!)
// ============================================================
__device__ __noinline__ bool par_static_eval_int(
    const TokenStreamSoA& cts, const TuEnv& env, const char* wave_src,
    uint32_t s, uint32_t e, int64_t& out_val)
{
    int64_t vst[24];
    uint8_t ust[24];
    uint8_t ost[24];
    vst[0] = 0; ust[0] = 0; ost[0] = 0;
    int vsp = 0, osp = 0;
    bool expect_val = true;
    auto op_prec = [](uint8_t op) -> int {
        if (op >= 200u) return 11;
        switch (op) {
            case TK_STAR: case TK_SLASH: case TK_PERCENT: return 10;
            case TK_PLUS: case TK_MINUS:                  return 9;
            case TK_SHL:  case TK_SHR:                    return 8;
            case TK_LT: case TK_LE: case TK_GT: case TK_GE: return 7;
            case TK_EQ: case TK_NE:                       return 6;
            case TK_AMP:                                  return 5;
            case TK_CARET:                                return 4;
            case TK_PIPE:                                 return 3;
            case TK_LAND:                                 return 2;
            case TK_LOR:                                  return 1;
            default: return 0;
        }
    };
    auto apply_top = [&]() -> bool {
        uint8_t op = ost[--osp];
        if (op >= 200u) {
            if (vsp < 1) return false;
            if (op == 201u) vst[vsp - 1] = -vst[vsp - 1];
            else if (op == 202u) vst[vsp - 1] = ~vst[vsp - 1];
            else if (op == 203u) { vst[vsp - 1] = (vst[vsp - 1] == 0) ? 1 : 0; ust[vsp - 1] = 0; }
            return true;
        }
        if (vsp < 2) return false;
        int64_t r = vst[--vsp]; uint8_t ru = ust[vsp];
        int64_t l = vst[vsp - 1]; uint8_t lu = ust[vsp - 1];
        uint8_t cu = lu | ru;
        int64_t res = 0; uint8_t res_u = cu;
        switch (op) {
            case TK_PLUS:    res = l + r; break;
            case TK_MINUS:   res = l - r; break;
            case TK_STAR:    res = l * r; break;
            case TK_SLASH:   if (r == 0) return false; res = cu ? (int64_t)((uint64_t)l / (uint64_t)r) : (l / r); break;
            case TK_PERCENT: if (r == 0) return false; res = cu ? (int64_t)((uint64_t)l % (uint64_t)r) : (l % r); break;
            case TK_SHL:     res = (int64_t)((uint64_t)l << ((uint64_t)r & 63u)); res_u = lu; break;
            case TK_SHR:     res = lu ? (int64_t)((uint64_t)l >> ((uint64_t)r & 63u)) : (l >> ((uint64_t)r & 63u)); res_u = lu; break;
            case TK_AMP:     res = l & r; break;
            case TK_CARET:   res = l ^ r; break;
            case TK_PIPE:    res = l | r; break;
            case TK_EQ:      res = (l == r) ? 1 : 0; res_u = 0; break;
            case TK_NE:      res = (l != r) ? 1 : 0; res_u = 0; break;
            case TK_LT:      res = (cu ? ((uint64_t)l <  (uint64_t)r) : (l <  r)) ? 1 : 0; res_u = 0; break;
            case TK_LE:      res = (cu ? ((uint64_t)l <= (uint64_t)r) : (l <= r)) ? 1 : 0; res_u = 0; break;
            case TK_GT:      res = (cu ? ((uint64_t)l >  (uint64_t)r) : (l >  r)) ? 1 : 0; res_u = 0; break;
            case TK_GE:      res = (cu ? ((uint64_t)l >= (uint64_t)r) : (l >= r)) ? 1 : 0; res_u = 0; break;
            case TK_LAND:    res = (l != 0 && r != 0) ? 1 : 0; res_u = 0; break;
            case TK_LOR:     res = (l != 0 || r != 0) ? 1 : 0; res_u = 0; break;
            default: return false;
        }
        vst[vsp - 1] = res;
        ust[vsp - 1] = res_u;
        return true;
    };
    for (uint32_t p = s; p < e; p++) {
        uint8_t k = __ldg(cts.d_kind + p);
        if (expect_val) {
            if (k == TK_INT) {
                if (vsp >= 24) return false;
                vst[vsp] = (int64_t)__ldg(cts.d_val + p);
                ust[vsp] = (__ldg(cts.d_flags + p) & TF_UNSIGNED) ? 1u : 0u;
                vsp++; expect_val = false;
            } else if (k == TK_CHAR) {
                if (vsp >= 24) return false;
                vst[vsp] = (int64_t)__ldg(cts.d_val + p);
                ust[vsp] = 0u;
                vsp++; expect_val = false;
            } else if (k == TK_LPAREN) {
                if (osp >= 24) return false;
                ost[osp++] = 0u;
            } else if (k == TK_PLUS || k == TK_MINUS || k == TK_TILDE || k == TK_BANG) {
                if (osp >= 24) return false;
                ost[osp++] = (k == TK_PLUS) ? 200u : (k == TK_MINUS) ? 201u : (k == TK_TILDE) ? 202u : 203u;
            } else if (k == TK_IDENT) {
                uint64_t h = __ldg(cts.d_val + p);
                int32_t sid = tu_find_sym_ro(env, wave_src, env.sym_hash, h, cts.d_src + __ldg(cts.d_off + p), __ldg(cts.d_len + p));
                if (sid >= 0 && env.syms[sid].kind == SYM_ENUMVAL) {
                    if (vsp >= 24) return false;
                    vst[vsp] = env.syms[sid].val; ust[vsp] = 0u;
                    vsp++; expect_val = false;
                } else return false;
            } else return false;
        } else {
            if (k == TK_RPAREN) {
                while (osp > 0 && ost[osp - 1] != 0u) { if (!apply_top()) return false; }
                if (osp == 0) return false;
                osp--;
            } else {
                int pr = op_prec(k);
                if (pr <= 0) return false;
                while (osp > 0 && ost[osp - 1] != 0u && op_prec(ost[osp - 1]) >= pr) {
                    if (!apply_top()) return false;
                }
                if (osp >= 24) return false;
                ost[osp++] = k; expect_val = true;
            }
        }
    }
    if (expect_val) return false;
    while (osp > 0) { if (ost[osp - 1] == 0u || !apply_top()) return false; }
    if (vsp != 1) return false;
    out_val = vst[0];
    return true;
}

__global__ void k_par_local_static_init(
    TokenStreamSoA ts,
    TokenStreamSoA pch_ts,
    TuEnv* __restrict__ d_envs,
    const DeferredLocalStaticInit* __restrict__ d_items,
    uint32_t n_items)
{
    uint32_t bi = blockIdx.x;
    if (bi >= n_items) return;
    uint32_t tid = threadIdx.x;

    __shared__ uint32_t s_es[2048];
    __shared__ uint32_t s_ee[2048];
    __shared__ uint32_t s_vs[2048];
    __shared__ int32_t  s_idx[2048];
    __shared__ uint32_t s_seen[128]; // 4096-bit duplicate-index guard for designated inits
    __shared__ uint32_t s_nelems;
    __shared__ uint32_t s_fallback;
    __shared__ uint32_t s_has_desig;

    const DeferredLocalStaticInit it = d_items[bi];
    TuEnv& env = d_envs[it.tu_id];
    const TokenStreamSoA& cts = (it.in_pch && pch_ts.d_kind) ? pch_ts : ts;
    const uint8_t*  kinds = cts.d_kind;
    const uint32_t* dm    = cts.d_match;
    const TypeRec& at = env.types[it.decl_tid];
    const TypeRec& et = env.types[at.base];
    bool is_fp   = (et.kind == TY_F32 || et.kind == TY_F64);
    bool is_bool = (et.kind == TY_BOOL);
    uint32_t esz = et.size;
    uint32_t rb  = it.rb_pos;

    if (tid == 0u) {
        s_nelems    = 0u;
        s_fallback  = 0u;
        s_has_desig = 0u;
        uint32_t p = it.brace_pos + 1u;
        while (p < rb) {
            uint8_t k = __ldg(kinds + p);
            if (k == TK_DOT || k == TK_LBRACE) { s_fallback = 1u; break; }
            if (k == TK_LBRACK) s_has_desig = 1u;
            if (s_nelems >= 2048u) { s_fallback = 1u; break; }
            uint32_t es = p;
            int pd = 0, bd = 0, sd = 0;
            while (p < rb) {
                uint8_t vk = __ldg(kinds + p);
                if (vk == TK_LPAREN || vk == TK_LBRACE || vk == TK_LBRACK) {
                    uint32_t m = __ldg(dm + p);
                    if (m != UINT32_MAX && m < rb) { p = m + 1u; continue; }
                    if (vk == TK_LPAREN) pd++; else if (vk == TK_LBRACE) bd++; else sd++;
                } else if (vk == TK_RPAREN) pd--;
                else if (vk == TK_RBRACE) bd--;
                else if (vk == TK_RBRACK) sd--;
                else if (vk == TK_COMMA && pd == 0 && bd == 0 && sd == 0) break;
                p++;
            }
            if (p > es) {
                s_es[s_nelems] = es;
                s_ee[s_nelems] = p;
                s_nelems++;
            }
            if (p < rb && __ldg(kinds + p) == TK_COMMA) p++;
        }
    }
    if (tid < 128u) s_seen[tid] = 0u;
    __syncthreads();

    if (!s_fallback) {
        // Phase 2a: Parse optional `[idx] =` designators in parallel across all 256 threads!
        for (uint32_t i = tid; i < s_nelems; i += blockDim.x) {
            uint32_t es = s_es[i], ee = s_ee[i];
            if (__ldg(kinds + es) == TK_LBRACK) {
                uint32_t rbr = __ldg(dm + es);
                if (rbr == UINT32_MAX || rbr >= ee || rbr <= es + 1u) {
                    atomicOr(&s_fallback, 1u);
                } else {
                    int64_t iv = 0;
                    if (!par_static_eval_int(cts, env, ts.d_src, es + 1u, rbr, iv) || iv < 0 || iv > 65536LL) {
                        atomicOr(&s_fallback, 1u);
                    } else {
                        s_idx[i] = (int32_t)iv;
                        uint32_t vp = rbr + 1u;
                        if (vp < ee && __ldg(kinds + vp) == TK_ASSIGN) vp++;
                        s_vs[i] = vp;
                    }
                }
            } else {
                s_idx[i] = -1;
                s_vs[i]  = es;
            }
        }
        __syncthreads();

        // Phase 2b: Resolve final element indices & guard against duplicate designated indices!
        if (tid == 0u && !s_fallback) {
            if (s_has_desig && it.arr_len > 4096u) {
                s_fallback = 1u;
            } else {
                uint32_t cur_i = 0u;
                for (uint32_t i = 0u; i < s_nelems; i++) {
                    if (s_idx[i] >= 0) cur_i = (uint32_t)s_idx[i];
                    else s_idx[i] = (int32_t)cur_i;
                    if (s_has_desig && cur_i < 4096u) {
                        uint32_t w = cur_i >> 5, b = 1u << (cur_i & 31u);
                        if (s_seen[w] & b) { s_fallback = 1u; break; }
                        s_seen[w] |= b;
                    }
                    cur_i++;
                }
            }
        }
        __syncthreads();

        // Phase 2c: ALL 256 threads evaluate element values & write to env.data in parallel!
        if (!s_fallback) {
            for (uint32_t i = tid; i < s_nelems; i += blockDim.x) {
                uint32_t val_s = s_vs[i], val_e = s_ee[i];
                uint64_t uv = 0ULL;
                bool ok = false;
                if (is_fp) {
                    double dv = 0.0;
                    if (eval_fp_range(cts, val_s, val_e, dv)) {
                        if (et.kind == TY_F32) { float fv = (float)dv; uint32_t fb; memcpy(&fb, &fv, 4); uv = fb; }
                        else memcpy(&uv, &dv, 8);
                        ok = true;
                    }
                } else {
                    int64_t ev = 0;
                    uint32_t es = val_s, ee = val_e;
                    for (int t_iter = 0; t_iter < 32 && es < ee; t_iter++) {
                        while (es + 1u < ee && __ldg(kinds + es) == TK_LPAREN && __ldg(dm + es) == ee - 1u) {
                            es++; ee--;
                        }
                        uint32_t qpos = UINT32_MAX;
                        for (uint32_t q = es; q < ee; ) {
                            uint8_t qk = __ldg(kinds + q);
                            if (qk == TK_LPAREN || qk == TK_LBRACE || qk == TK_LBRACK) {
                                uint32_t m = __ldg(dm + q);
                                if (m != UINT32_MAX && m < ee) { q = m + 1u; continue; }
                                qpos = UINT32_MAX; break;
                            }
                            if (qk == TK_QUEST) { qpos = q; break; }
                            q++;
                        }
                        if (qpos == UINT32_MAX) {
                            ok = par_static_eval_int(cts, env, ts.d_src, es, ee, ev);
                            break;
                        }
                        uint32_t colpos = UINT32_MAX;
                        int qd = 0;
                        for (uint32_t q = qpos + 1u; q < ee; ) {
                            uint8_t qk = __ldg(kinds + q);
                            if (qk == TK_LPAREN || qk == TK_LBRACE || qk == TK_LBRACK) {
                                uint32_t m = __ldg(dm + q);
                                if (m != UINT32_MAX && m < ee) { q = m + 1u; continue; }
                                break;
                            }
                            if (qk == TK_QUEST) qd++;
                            else if (qk == TK_COLON) {
                                if (qd == 0) { colpos = q; break; }
                                qd--;
                            }
                            q++;
                        }
                        if (colpos == UINT32_MAX) break;
                        int64_t cv = 0;
                        if (!par_static_eval_int(cts, env, ts.d_src, es, qpos, cv)) break;
                        if (cv != 0) { es = qpos + 1u; ee = colpos; }
                        else         { es = colpos + 1u; }
                    }
                    if (!ok) {
                        double dv = 0.0;
                        if (eval_fp_range(cts, val_s, val_e, dv)) { ev = (int64_t)dv; ok = true; }
                    }
                    if (ok) {
                        if (is_bool) ev = (ev != 0) ? 1 : 0;
                        uv = (uint64_t)ev;
                    }
                }
                if (!ok) {
                    atomicOr(&s_fallback, 1u);
                } else {
                    uint32_t idx = (uint32_t)s_idx[i];
                    if (idx < it.arr_len && it.doff + (idx + 1u) * esz <= env.data_cap) {
                        uint8_t* dst = env.data + it.doff + idx * esz;
                        for (uint32_t b = 0; b < esz; b++) dst[b] = (uint8_t)((uv >> (b * 8u)) & 0xFFu);
                    }
                }
            }
        }
    }
    __syncthreads();

    // Phase 3: Rare exact fallback to serial emit_global_init if any element had non-trivial exprs/relocs!
    if (s_fallback && tid == 0u) {
        uint32_t sz = at.size ? at.size : 8u;
        for (uint32_t z = 0; z < sz && it.doff + z < env.data_cap; z++) env.data[it.doff + z] = 0u;
        TokCursor ec{&cts, it.brace_pos, it.rb_pos + 1u, nullptr};
        emit_global_init(ec, env, it.doff, it.decl_tid, 0, it.ssec, nullptr);
    }
}
