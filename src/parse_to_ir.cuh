#pragma once
// Turns the C code of functions into intermediate code. This is the largest part of the compiler, so its two versions are
// built separately and at the same time: parse_to_ir_plain.cu, and parse_to_ir_asm.cu for code with inline assembly.
#define GPUCC_ARCH_D_ONLY 1
#include "gpu_x86_enc.cuh"
#include "gpu_types.cuh"
#include "gpu_decl_pass.cuh"
#include "gpu_func_codegen.cuh"
#include "gpu_ir.cuh"

struct ParseTraceRec {
    uint32_t max_kclk;
    uint32_t tu_id;
    uint32_t tok_len;
    uint32_t ir_len;
    uint32_t sym_id;
    uint32_t pad;
    FuncProf prof;
};

using ParseToIr = void(TokenStreamSoA, TokenStreamSoA, TuEnv*, FuncJob*, const uint32_t*, uint32_t, uint32_t*, FuncScratch*, IrOp*,
                       uint32_t*, uint32_t, IrFuncMeta*, uint32_t, uint32_t*, uint32_t*, uint32_t, ParFuncDesc*,
                       uint32_t, ParChunkResult*, uint32_t, uint32_t*, const uint32_t*, uint32_t, uint32_t,
                       uint32_t, const uint32_t*, uint32_t, uint32_t*, DeferredLocalStaticInit*, uint32_t*,
                       uint32_t, uint32_t, ParseTraceRec*);
ParseToIr* parse_to_ir_plain();
ParseToIr* parse_to_ir_asm();

template <bool ENABLE_ASM, bool KERNEL_MODEL>
__global__ __launch_bounds__(64, 10) void k_arch_d_parse_to_ir(
    TokenStreamSoA ts,
    TokenStreamSoA pch_ts,
    TuEnv* __restrict__ d_envs,
    FuncJob* __restrict__ d_jobs,
    const uint32_t* __restrict__ d_sorted_job_idx,
    uint32_t num_jobs,
    uint32_t* __restrict__ d_next_job,
    FuncScratch* __restrict__ d_scratches,
    IrOp* __restrict__ d_ir_arena,
    uint32_t* __restrict__ d_ir_bump,
    uint32_t ir_arena_cap,
    IrFuncMeta* __restrict__ d_meta,
    uint32_t sm_cnt,
    uint32_t* __restrict__ d_sm_heavy,
    uint32_t* __restrict__ d_heavy_armed,
    uint32_t par_phase, // 0=skeletons, 1=chunks+bulk, 2=fallback
    ParFuncDesc* __restrict__ d_par_funcs,
    uint32_t n_par_funcs,
    ParChunkResult* __restrict__ d_par_chunks,
    uint32_t n_par_chunks,
    uint32_t* __restrict__ d_job_par_id,
    const uint32_t* __restrict__ d_solo_ids,
    uint32_t n_solo_total,
    uint32_t n_solo_cap,
    uint32_t solo_drain_lim,
    const uint32_t* __restrict__ d_fallback_jids,
    uint32_t n_fallback,
    uint32_t* __restrict__ d_par_sched, // [0]=skel_next [1]=skel_done [2..17]=skel_ready_mask[16] [18]=fb_next [32..32+PAR_MAX_FUNCS-1]=pf_chunk_next
    DeferredLocalStaticInit* __restrict__ d_def_static,
    uint32_t* __restrict__ d_def_static_cnt,
    uint32_t lpw,
    uint32_t use_cas_claim,
    ParseTraceRec* __restrict__ d_trace)
{
    uint32_t lane = threadIdx.x & 31u;
    uint32_t w_in_blk = threadIdx.x >> 5;
    uint32_t warps_per_blk = (blockDim.x >= 64u) ? (blockDim.x >> 5) : 1u;
    uint32_t wid = blockIdx.x * warps_per_blk + w_in_blk;
    if (par_phase == 0u && wid >= n_par_funcs) return;
    // SMEM-resident hot parser state (~5.0 KB/block -> 50 KB at 10 blks/SM inside 64 KB SMEM carveout -> occ=10 + 64 KB L1D!)
    // Eliminates 32-lane interleaved local-memory L1D thrashing for FuncCompilerT, local_hash[256], sym_cache[32], and field_cache[16]!
    __shared__ alignas(16) uint8_t s_fc_raw[2][sizeof(FuncCompilerT<X64IrRec, ENABLE_ASM, KERNEL_MODEL>)];
    __shared__ int16_t         s_local_hash[2][256];
    __shared__ SymCacheEntry   s_sym_cache[2][32];
    __shared__ FieldCacheEntry s_field_cache[2][16];
    (void)lpw;
    // 32-lane warp-parallel ONCE-per-worker init (~8 cycles in SMEM + ~8 cycles in VRAM!)
    FuncScratch* my_sc = &d_scratches[wid];
    for (uint32_t i = lane; i < 256u; i += 32u) {
        s_local_hash[w_in_blk][i] = -1;
        my_sc->const_memo[i].epoch = 0u;
    }
    s_sym_cache[w_in_blk][lane].epoch = 0u;
    if (lane < 16u) s_field_cache[w_in_blk][lane].pad = 0u;
    if (lane == 0u) {
        my_sc->memo_epoch  = 1u;
        my_sc->cache_epoch = 1u;
    }
    __syncwarp();
    if (lane != 0u) return;
    FuncCompilerT<X64IrRec, ENABLE_ASM, KERNEL_MODEL>& fc =
        *reinterpret_cast<FuncCompilerT<X64IrRec, ENABLE_ASM, KERNEL_MODEL>*>(s_fc_raw[w_in_blk]);
    FuncProf& local_prof = my_sc->prof_buf;

    auto run_full_func = [&](uint32_t jid, ParFuncDesc* pdesc) {
        uint64_t t0 = d_trace ? clock64() : 0ULL;
        if (d_trace) local_prof = {};
        FuncJob& fj = d_jobs[jid];

        uint32_t est_ir = fj.tok_len * 6u + 1536u;
        if (est_ir > 512 * 1024u) est_ir = 512 * 1024u;
        uint32_t ir_off = atomicAdd(d_ir_bump, est_ir);
        if (ir_off + est_ir > ir_arena_cap) {
            fj.error_code = -99;
            d_meta[jid] = {0, 0, 0, 0};
            if (pdesc) pdesc->skel_ok = 0;
            return;
        }

        my_sc->dscr.field_sp = 0;
        my_sc->dscr.param_sp = 0;
        my_sc->if_jmp_sp     = 0;

        bool in_pch = ((fj.func_flags & 256u) != 0) && (pch_ts.d_src != nullptr);
        fc = {};
        fc.cur = {in_pch ? &pch_ts : &ts, fj.body_start, fj.body_end + 1, &my_sc->dscr};
        fc.wave_ts = &ts;
        fc.pch_ts  = pch_ts.d_src ? &pch_ts : nullptr;
        fc.env = &d_envs[fj.tu_id];
        fc.a   = {d_ir_arena + ir_off, 0, est_ir, 0, false};
        fc.sc  = my_sc;
        fc.local_hash_ptr   = s_local_hash[w_in_blk];
        fc.sym_cache_ptr    = s_sym_cache[w_in_blk];
        fc.sym_cache_mask   = 31u;
        fc.field_cache_ptr  = s_field_cache[w_in_blk];
        fc.field_cache_mask = 15u;
        if (fj.func_flags & FJ_VOLATILE_PARTS) { fc.a.words = &fc.cur.ts; fc.a.word = &fc.cur.pos; }
        fc.func_sym_id  = fj.sym_id;
        fc.func_type_id = fj.type_id;
        fc.tu_id        = fj.tu_id;
        fc.prof         = d_trace ? &local_prof : nullptr;
        fc.par_desc     = pdesc;
        fc.d_def_static     = d_def_static;
        fc.d_def_static_cnt = d_def_static_cnt;

        fc.compile_function();

        uint32_t actual_ir = (fc.a.pos <= est_ir) ? fc.a.pos : est_ir;
        if (pdesc) pdesc->skel_ir_off = ir_off;
        d_meta[jid] = {ir_off, actual_ir, 0, 0};
        fj.error_code = fc.a.overflow ? -98 : fc.err_code;
        if (fj.error_code >= FN_ERR_UNDECLARED) fj.code_off = fc.err_tok;
        if (d_trace) {
            uint32_t kclk = (uint32_t)((clock64() - t0) >> 10);
            if (kclk > atomicMax(&d_trace->max_kclk, kclk)) {
                d_trace->tu_id = fj.tu_id;
                d_trace->tok_len = fj.tok_len;
                d_trace->ir_len = actual_ir;
                d_trace->sym_id = fj.sym_id;
                d_trace->prof = local_prof;
            }
        }
    };

    auto run_par_chunk = [&](uint32_t cid) {
        ParChunkResult& cr = d_par_chunks[cid];
        const ParFuncDesc& pd = d_par_funcs[cr.par_fid & 0x7FFFFFFFu];
        if (!pd.skel_ok) {
            cr.abort_flag = 0;
            cr.ir_len = 0;
            return;
        }
        uint64_t t0 = d_trace ? clock64() : 0ULL;
        if (d_trace) local_prof = {};
        const FuncJob& fj = d_jobs[pd.jid];
        uint32_t c_tlen = (cr.tok_end > cr.tok_start) ? (cr.tok_end - cr.tok_start) : 1u;
        uint32_t est_ir = c_tlen * 6u + 1536u;
        if (est_ir > 256 * 1024u) est_ir = 256 * 1024u;
        uint32_t ir_off = atomicAdd(d_ir_bump, est_ir);
        if (ir_off + est_ir > ir_arena_cap) {
            cr.abort_flag = 1u;
            cr.err_code   = -99;
            return;
        }
        cr.ir_off = ir_off;
        my_sc->dscr.field_sp = 0;
        my_sc->dscr.param_sp = 0;
        my_sc->if_jmp_sp     = 0;

        bool in_pch = ((fj.func_flags & 256u) != 0) && (pch_ts.d_src != nullptr);
        fc = {};
        fc.cur = {in_pch ? &pch_ts : &ts, cr.tok_start, cr.tok_end, &my_sc->dscr};
        fc.wave_ts = &ts;
        fc.pch_ts  = pch_ts.d_src ? &pch_ts : nullptr;
        fc.env = &d_envs[fj.tu_id];
        fc.a   = {d_ir_arena + ir_off, 0, est_ir, 0, false};
        fc.sc  = my_sc;
        fc.local_hash_ptr   = s_local_hash[w_in_blk];
        fc.sym_cache_ptr    = s_sym_cache[w_in_blk];
        fc.sym_cache_mask   = 31u;
        fc.field_cache_ptr  = s_field_cache[w_in_blk];
        fc.field_cache_mask = 15u;
        if (fj.func_flags & FJ_VOLATILE_PARTS) { fc.a.words = &fc.cur.ts; fc.a.word = &fc.cur.pos; }
        fc.func_sym_id  = fj.sym_id;
        fc.func_type_id = fj.type_id;
        fc.tu_id        = fj.tu_id;
        fc.prof         = d_trace ? &local_prof : nullptr;
        fc.d_def_static     = d_def_static;
        fc.d_def_static_cnt = d_def_static_cnt;

        fc.compile_par_chunk(pd, cr);

        if (d_trace) {
            uint32_t kclk = (uint32_t)((clock64() - t0) >> 10);
            if (kclk > atomicMax(&d_trace->max_kclk, kclk)) {
                d_trace->tu_id = fj.tu_id;
                d_trace->tok_len = c_tlen;
                d_trace->ir_len = cr.ir_len;
                d_trace->sym_id = fj.sym_id;
                d_trace->prof = local_prof;
            }
        }
    };

    auto run_solo_item = [&](uint32_t packed) {
        if (packed & 0x80000000u) run_par_chunk(packed & 0x7FFFFFFFu);
        else run_full_func(packed, nullptr);
    };

    auto run_skel = [&](uint32_t pf) {
        ParFuncDesc& pd = d_par_funcs[pf];
        run_full_func(pd.jid, &pd);
        __threadfence();
        if (pd.skel_ok && pd.num_chunks > 0u) {
            atomicOr(&d_par_sched[2u + (pf >> 5)], 1u << (pf & 31u));
            __threadfence();
        }
        atomicAdd(&d_par_sched[1u], 1u);
    };

    // Phase 0: Legacy standalone skeleton phase (unused when fused in Phase 1!)
    if (par_phase == 0u) {
        if (wid >= n_par_funcs) return;
        ParFuncDesc& pd = d_par_funcs[wid];
        run_full_func(pd.jid, &pd);
        return;
    }

    // Phase 2: Work-stealing fallback for aborted split funcs OR ICF fallback funcs!
    if (par_phase == 2u) {
        while (true) {
            uint32_t fi = atomicAdd(&d_par_sched[18u], 1u);
            if (fi >= n_fallback) break;
            run_full_func(d_fallback_jids[fi], nullptr);
        }
        return;
    }

    // Phase 1: FUSED Skeletons + Solo-SM Heavy Funcs + Dynamic Chunks + Bulk across ALL 82 SMs AT t=0!
    // Eliminates the entire serial `skel` barrier (~7-10ms/wave)!
    uint32_t smid = 0u;
    asm("mov.u32 %0, %%smid;" : "=r"(smid));
    smid &= 127u;

    uint32_t* d_sm_owner = d_sm_heavy ? (d_sm_heavy + 132) : nullptr;
    bool is_sm_primary = (!d_sm_owner) ? true : (atomicCAS(&d_sm_owner[smid], 0u, 1u) == 0u);
    const uint32_t total_top = n_par_funcs + n_solo_total;
    const uint32_t drain_lim = (n_solo_cap > 0u && solo_drain_lim < n_solo_total) ? solo_drain_lim : ((n_solo_cap > 0u) ? n_solo_total : 0u);

    if (n_solo_cap > 0u && total_top > 0u && d_sm_heavy && d_heavy_armed) {
        if (is_sm_primary) {
            uint32_t h = atomicAdd(&d_heavy_armed[1], 1u);
            if (h < n_solo_cap) {
                atomicAdd(&d_sm_heavy[smid], 1u);
                __threadfence();
                atomicAdd(&d_heavy_armed[0], 1u);
                // ADAPTIVE SOLO-SM DRAIN: run top skeletons + top `drain_lim` unsplit heavy functions
                // at 1 warp/SM (ZERO SM contention -> 4x faster per straggler!), then release SM back to bulk!
                uint32_t skel_solo_cap = (n_par_funcs > 0u) ? ((n_par_funcs < (n_solo_cap >> 2)) ? n_par_funcs : (n_solo_cap >> 2)) : 0u;
                if (skel_solo_cap == 0u && n_par_funcs > 0u) skel_solo_cap = 1u;
                if (h < skel_solo_cap) {
                    uint32_t ord_pf = atomicAdd(&d_par_sched[0u], 1u);
                    if (ord_pf < n_par_funcs) run_skel(d_par_sched[32u + PAR_MAX_FUNCS + ord_pf]);
                }
                while (true) {
                    uint32_t si = atomicAdd(&d_heavy_armed[2], 1u);
                    if (si >= drain_lim) break;
                    run_solo_item(d_solo_ids[si]);
                }
                atomicSub(&d_sm_heavy[smid], 1u);
                __threadfence();
            }
        } else {
            uint64_t w0 = clock64();
            while (*((volatile uint32_t*)&d_heavy_armed[0]) < n_solo_cap && (clock64() - w0) < 131072ULL) {}
        }
    }

    const uint32_t n_arm = (total_top == 0u) ? ((num_jobs < 24u) ? num_jobs : 24u) : 0u;
    if (!is_sm_primary && d_sm_heavy && d_heavy_armed && n_arm > 0u) {
        uint64_t w0 = clock64();
        while (*((volatile uint32_t*)d_heavy_armed) < n_arm && (clock64() - w0) < 65536ULL) {}
    }

    const uint32_t rem_solo = (n_solo_total > drain_lim) ? (n_solo_total - drain_lim) : 0u;
    bool first_primary = is_sm_primary;
    while (true) {
        if (!is_sm_primary && d_sm_heavy && *((volatile uint32_t*)&d_sm_heavy[smid]) != 0u) {
            if (*((volatile uint32_t*)d_next_job) >= num_jobs &&
                *((volatile uint32_t*)&d_par_sched[1u]) >= n_par_funcs &&
                *((volatile uint32_t*)&d_heavy_armed[3]) >= rem_solo) {
                uint32_t any_m = 0u;
                for (uint32_t w = 0u; w < (PAR_MAX_FUNCS >> 5); w++) any_m |= *((volatile uint32_t*)&d_par_sched[2u + w]);
                if (!any_m) break;
            }
            gpu_spin_backoff(4096u);
            continue;
        }
        // 1. Drain remaining skeletons immediately across all active SMs!
        if (n_par_funcs > 0u && *((volatile uint32_t*)&d_par_sched[0u]) < n_par_funcs) {
            uint32_t ord_pf = atomicAdd(&d_par_sched[0u], 1u);
            if (ord_pf < n_par_funcs) {
                uint32_t pf = d_par_sched[32u + PAR_MAX_FUNCS + ord_pf];
                run_skel(pf);
                continue;
            }
        }
        // 2. Claim any ready parallel chunks from finished skeletons (~8 cycles check!)
        if (n_par_chunks > 0u) {
            uint32_t claimed_cid = UINT32_MAX;
            for (uint32_t w = 0u; w < (PAR_MAX_FUNCS >> 5); w++) {
                uint32_t m = *((volatile uint32_t*)&d_par_sched[2u + w]);
                if (!m) continue;
                uint32_t b = (uint32_t)(__ffs((int)m) - 1);
                uint32_t pf = (w << 5) | b;
                uint32_t c = atomicAdd(&d_par_sched[32u + pf], 1u);
                uint32_t nc = d_par_funcs[pf].num_chunks;
                if (c < nc) {
                    claimed_cid = d_par_funcs[pf].chunk_base + c;
                    if (c + 1u >= nc) atomicAnd(&d_par_sched[2u + w], ~(1u << b));
                    break;
                } else {
                    atomicAnd(&d_par_sched[2u + w], ~(1u << b));
                }
            }
            if (claimed_cid != UINT32_MAX) {
                run_par_chunk(claimed_cid);
                continue;
            }
        }
        // 3. Drain remaining heavy unsplit solo items [drain_lim .. n_solo_total)!
        if (rem_solo > 0u && d_heavy_armed && *((volatile uint32_t*)&d_heavy_armed[3]) < rem_solo) {
            uint32_t h2 = atomicAdd(&d_heavy_armed[3], 1u);
            if (h2 < rem_solo) {
                run_solo_item(d_solo_ids[drain_lim + h2]);
                continue;
            }
        }
        // 4. Bulk functions!
        uint32_t fslot = atomicAdd(d_next_job, 1u);
        if (fslot >= num_jobs) {
            // Check if all skeletons finished AND all ready chunks drained
            if (*((volatile uint32_t*)&d_par_sched[1u]) >= n_par_funcs &&
                (!d_heavy_armed || *((volatile uint32_t*)&d_heavy_armed[3]) >= rem_solo)) {
                uint32_t any_m = 0u;
                for (uint32_t w = 0u; w < (PAR_MAX_FUNCS >> 5); w++) any_m |= *((volatile uint32_t*)&d_par_sched[2u + w]);
                if (!any_m) break;
                continue; // grab remaining chunk right away!
            }
            gpu_spin_backoff(2048u);
            continue;
        }

        bool is_first_arm = (first_primary && fslot < n_arm);
        first_primary = false;

        uint32_t jid = d_sorted_job_idx ? d_sorted_job_idx[fslot] : fslot;
        if (d_job_par_id) {
            if (use_cas_claim) {
                if (*((volatile uint32_t*)&d_job_par_id[jid]) != UINT32_MAX ||
                    atomicCAS(&d_job_par_id[jid], UINT32_MAX, 0xFFFFFFFBu) != UINT32_MAX) {
                    if (is_first_arm && d_heavy_armed) atomicAdd(d_heavy_armed, 1u);
                    continue;
                }
            } else if (d_job_par_id[jid] != UINT32_MAX) {
                if (is_first_arm && d_heavy_armed) atomicAdd(d_heavy_armed, 1u);
                continue;
            }
        }
        FuncJob& fj = d_jobs[jid];
        bool is_heavy = (is_sm_primary && d_sm_heavy != nullptr && total_top == 0u && fslot < 24u && fj.tok_len >= 4000u);
        if (is_heavy) {
            atomicAdd(&d_sm_heavy[smid], 1u);
            __threadfence();
        }
        if (is_first_arm && d_heavy_armed) atomicAdd(d_heavy_armed, 1u);

        run_full_func(jid, nullptr);
        if (is_heavy) atomicSub(&d_sm_heavy[smid], 1u);
    }
}
