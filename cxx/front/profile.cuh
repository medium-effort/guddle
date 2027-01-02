// Env-gated Phase 0 timing for the CPU front end (see FRONT_PROFILE).
// Disabled by default: all timing hooks check the enabled flag before reading
// the clock, so the one-shot path pays only a predictable branch.
#pragma once
#include <chrono>
#include <cstdio>
#include <string>

#include "../../driver/tool_env.h"

#if defined(_WIN32) && !defined(__CUDA_ARCH__)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <psapi.h>
#pragma comment(lib, "psapi.lib")
#endif

struct FrontMemSnapshot {
    unsigned long long page_faults = 0;
    unsigned long long working_set_bytes = 0;
    unsigned long long peak_working_set_bytes = 0;
};

static inline FrontMemSnapshot front_mem_snapshot() {
    FrontMemSnapshot s;
#if defined(_WIN32) && !defined(__CUDA_ARCH__)
    PROCESS_MEMORY_COUNTERS pmc{};
    if (GetProcessMemoryInfo(GetCurrentProcess(), &pmc, sizeof(pmc))) {
        s.page_faults = static_cast<unsigned long long>(pmc.PageFaultCount);
        s.working_set_bytes = static_cast<unsigned long long>(pmc.WorkingSetSize);
        s.peak_working_set_bytes = static_cast<unsigned long long>(pmc.PeakWorkingSetSize);
    }
#endif
    return s;
}

static inline double front_profile_clock_ms() {
    return std::chrono::duration<double, std::milli>(
               std::chrono::steady_clock::now().time_since_epoch())
        .count();
}

static inline unsigned long front_process_id() {
#if defined(_WIN32) && !defined(__CUDA_ARCH__)
    return static_cast<unsigned long>(GetCurrentProcessId());
#else
    return 0;
#endif
}

struct FrontProfile {
    bool enabled = false;
    bool has_after_pch = false;
    bool has_after_compile = false;
    std::string trace_path;
    std::string mode;
    double started_ms = 0.0;

    double startup_ms = 0.0;
    double pch_use_ms = 0.0;

    double pch_read_ms = 0.0;
    double pch_input_read_ms = 0.0;
    double pch_header_ms = 0.0;
    double pch_checksum_ms = 0.0;
    double pch_prefix_prep_ms = 0.0;
    double pch_allocate_db_ms = 0.0;
    double pch_copy_tables_ms = 0.0;
    double pch_rebuild_names_ms = 0.0;
    double pch_token_decode_ms = 0.0;
    double pch_suffix_lex_ms = 0.0;
    double pch_brackets_ms = 0.0;
    double pch_declarations_ms = 0.0;
    double pch_wave_reorder_ms = 0.0;

    double pch_emit_ms = 0.0;
    double open_ms = 0.0;
    double tokens_ms = 0.0;
    double declarations_ms = 0.0;
    double ready_ms = 0.0;
    double compile_ms = 0.0;
    double host_copy_ms = 0.0;
    double lower_all_ms = 0.0;
    double to_bundle_ms = 0.0;
    double to_json_ms = 0.0;
    double write_bundle_ms = 0.0;
    double write_c_ms = 0.0;
    double asserts_ms = 0.0;

    unsigned long long pch_bytes = 0;
    unsigned long long pch_prefix_bytes = 0;
    unsigned long long pch_tokens = 0;
    unsigned long long pch_entities = 0;
    unsigned long long source_bytes = 0;
    unsigned long long token_count = 0;
    unsigned long long entity_count = 0;
    unsigned long long arena_capacity_bytes = 0;
    unsigned long long arena_peak_bytes = 0;
    int pch_used = 0;

    FrontMemSnapshot mem_start{};
    FrontMemSnapshot mem_after_pch{};
    FrontMemSnapshot mem_after_compile{};
    FrontMemSnapshot mem_end{};

    void init(double main_entry_ms, bool cli_enabled) {
        enabled = cli_enabled || drv::tool_env::get_bool(drv::tool_env::EnvVar::FRONT_PROFILE);
        if (!enabled) return;
        trace_path = drv::tool_env::get_string(drv::tool_env::EnvVar::FRONT_PROFILE_FILE);
        started_ms = front_profile_clock_ms();
        startup_ms = started_ms - main_entry_ms;
        mem_start = front_mem_snapshot();
    }

    double begin() const { return enabled ? front_profile_clock_ms() : 0.0; }

    void end(double t0, double& slot) const {
        if (!enabled || t0 <= 0.0) return;
        slot += front_profile_clock_ms() - t0;
    }

    void mark_after_pch() {
        if (!enabled) return;
        mem_after_pch = front_mem_snapshot();
        has_after_pch = true;
    }

    void mark_after_compile() {
        if (!enabled) return;
        mem_after_compile = front_mem_snapshot();
        has_after_compile = true;
    }

    void emit(int rc) {
        if (!enabled) return;
        const double wall_ms = front_profile_clock_ms() - started_ms;
        mem_end = front_mem_snapshot();
        const FrontMemSnapshot& pf_base = has_after_pch ? mem_after_pch : mem_start;
        const FrontMemSnapshot& cmp_base = has_after_compile ? mem_after_compile : pf_base;
        const unsigned long long pf_pch =
            has_after_pch && mem_after_pch.page_faults >= mem_start.page_faults
                ? mem_after_pch.page_faults - mem_start.page_faults
                : 0;
        const unsigned long long pf_compile =
            has_after_compile && mem_after_compile.page_faults >= pf_base.page_faults
                ? mem_after_compile.page_faults - pf_base.page_faults
                : 0;
        const unsigned long long pf_other =
            mem_end.page_faults >= cmp_base.page_faults ? mem_end.page_faults - cmp_base.page_faults : 0;
        const unsigned long long pf_total =
            mem_end.page_faults >= mem_start.page_faults ? mem_end.page_faults - mem_start.page_faults : 0;

        char line[4096];
        const int n = std::snprintf(
            line, sizeof(line),
            "[front-profile] pid=%lu rc=%d mode=%s wall_ms=%.3f startup_ms=%.3f "
            "pch_use_ms=%.3f pch_emit_ms=%.3f open_ms=%.3f tokens_ms=%.3f "
            "declarations_ms=%.3f ready_ms=%.3f compile_ms=%.3f host_copy_ms=%.3f "
            "lower_all_ms=%.3f to_bundle_ms=%.3f to_json_ms=%.3f write_bundle_ms=%.3f "
            "write_c_ms=%.3f asserts_ms=%.3f "
            "pch_used=%d pch_read_ms=%.3f pch_input_read_ms=%.3f pch_header_ms=%.3f "
            "pch_checksum_ms=%.3f pch_prefix_prep_ms=%.3f pch_allocate_db_ms=%.3f "
            "pch_copy_tables_ms=%.3f pch_rebuild_names_ms=%.3f pch_token_decode_ms=%.3f "
            "pch_suffix_lex_ms=%.3f pch_brackets_ms=%.3f pch_declarations_ms=%.3f "
            "pch_wave_reorder_ms=%.3f "
            "pch_bytes=%llu pch_prefix_bytes=%llu pch_tokens=%llu pch_entities=%llu "
            "source_bytes=%llu tokens=%llu entities=%llu "
            "page_faults_total=%llu page_faults_pch=%llu page_faults_compile=%llu "
            "page_faults_other=%llu working_set_start_kb=%llu working_set_pch_kb=%llu "
            "working_set_compile_kb=%llu working_set_end_kb=%llu peak_working_set_kb=%llu "
            "arena_capacity_bytes=%llu arena_peak_bytes=%llu",
            front_process_id(), rc,
            mode.empty() ? "unknown" : mode.c_str(), wall_ms, startup_ms, pch_use_ms,
            pch_emit_ms, open_ms, tokens_ms, declarations_ms, ready_ms, compile_ms,
            host_copy_ms, lower_all_ms, to_bundle_ms, to_json_ms, write_bundle_ms,
            write_c_ms, asserts_ms, pch_used, pch_read_ms, pch_input_read_ms,
            pch_header_ms, pch_checksum_ms, pch_prefix_prep_ms, pch_allocate_db_ms,
            pch_copy_tables_ms, pch_rebuild_names_ms, pch_token_decode_ms,
            pch_suffix_lex_ms, pch_brackets_ms, pch_declarations_ms, pch_wave_reorder_ms,
            pch_bytes, pch_prefix_bytes, pch_tokens, pch_entities, source_bytes, token_count,
            entity_count, pf_total, pf_pch, pf_compile, pf_other,
            mem_start.working_set_bytes / 1024, mem_after_pch.working_set_bytes / 1024,
            mem_after_compile.working_set_bytes / 1024, mem_end.working_set_bytes / 1024,
            mem_end.peak_working_set_bytes / 1024, arena_capacity_bytes, arena_peak_bytes);
        if (n <= 0) return;
        const size_t len = static_cast<size_t>(n) < sizeof(line) ? static_cast<size_t>(n) : sizeof(line) - 1;
        if (!trace_path.empty()) {
            FILE* f = std::fopen(trace_path.c_str(), "ab");
            if (f) {
                std::fwrite(line, 1, len, f);
                std::fputc('\n', f);
                std::fclose(f);
                return;
            }
        }
        std::fwrite(line, 1, len, stderr);
        std::fputc('\n', stderr);
        std::fflush(stderr);
    }
};
