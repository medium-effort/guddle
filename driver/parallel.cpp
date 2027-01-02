#include "parallel.h"

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <exception>
#include <filesystem>
#include <functional>
#include <future>
#include <limits>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <set>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "coff.h"
#include "depfile.h"
#include "route_cache.h"
#include "state.h"
#include "steal_policy.h"
#include "tool_env.h"
#include "util.h"

namespace fs = std::filesystem;

namespace drv {

namespace {

constexpr size_t kPchEmitMaxParallel = 4;
constexpr long long kPchEmitMemUnitMb = 512;
constexpr double kMemBudgetFraction = 0.70;
constexpr long long kMemBudgetCushionMb = 512;
constexpr long long kMemBudgetMinMb = 128;
constexpr long long kGpuWorkReserveMb = 512;
constexpr double kMemBackoffMaxWaitS = 30.0;
constexpr long long kPchEmitLowHeadroomMb = 6144;
constexpr int kPchEmitLowHeadroomLimit = 2;

long long pch_emit_reserve_mb(const std::string& prefix) {
    double mb = (static_cast<double>(prefix.size()) / (1024.0 * 1024.0)) * 110.0;
    long long value = static_cast<long long>(mb);
    return std::max(300LL, value);
}

long long env_mem_budget_mb() {
    std::string raw = trim_copy(tool_env::get_string(tool_env::EnvVar::MEM_BUDGET_MB));
    if (raw.empty()) return -1;
    char* end = nullptr;
    double value = std::strtod(raw.c_str(), &end);
    if (end == raw.c_str() || value <= 0.0 || !std::isfinite(value)) return -1;
    return std::max(kMemBudgetMinMb, static_cast<long long>(value));
}

bool is_memory_pressure_reason(const std::string& reason) {
    return reason == "front_oom" || reason == "front_crash" || reason == "gpu2exe_oom";
}

struct Item {
    size_t idx = 0;
    std::string source;
    std::string obj_abs;
    std::string obj;
    std::string kind;
    std::string tu_display;
    JsonValue record;
    double started = 0.0;
    bool cached_hit = false;
    std::string route_cache_reason;
    bool route_cache_hit = false;
    std::optional<std::string> depfile;

    std::string tmp_dir;
    std::string pre;
    std::string c;
    std::string bundle;
    std::string gpu_obj;
    bool has_tmp_paths = false;

    double preprocess_seconds = 0.0;
    double front_seconds = 0.0;
    double gpu2exe_seconds = 0.0;
    std::string pre_summary;

    long long source_bytes = 0;
    long long tu_bytes = 0;
    bool stealable = false;
    bool direct_ir_steal = false;
    bool steal_retry = false;

    bool preprocess_done = false;
    std::string pre_fail_reason;
    std::string pre_fail_log;

    std::string mode;
    std::string gpu_src;
    std::vector<std::string> extra_flags;
    bool batchable = true;
    std::string route_hint;
    bool used_gpu_front = false;
    bool cpu_c_tried = false;
    bool gpu_done = false;

    bool pch_used = false;
    bool has_pch_used_key = false;
    bool has_pch_path = false;
    std::string pch_path;
    long long pch_prefix_len = 0;
    bool pch_cache_hit = false;
    std::string pch_digest;
    std::optional<std::string> pch_anchor;
    long long pch_skip_len = 0;
};

class ThreadPool {
public:
    explicit ThreadPool(int workers) {
        for (int i = 0; i < workers; ++i) {
            workers_.emplace_back([this]() { worker_loop(); });
        }
    }

    ~ThreadPool() { shutdown(); }

    void shutdown() {
        {
            std::lock_guard<std::mutex> lock(mu_);
            if (stopping_) return;
            stopping_ = true;
        }
        cv_.notify_all();
        for (auto& t : workers_) {
            if (t.joinable()) t.join();
        }
        workers_.clear();
    }

    std::future<void> submit(std::function<void()> fn) {
        auto task = std::make_shared<std::packaged_task<void()>>(std::move(fn));
        std::future<void> fut = task->get_future();
        {
            std::lock_guard<std::mutex> lock(mu_);
            if (stopping_) throw std::runtime_error("thread pool stopped");
            tasks_.push_back([task]() { (*task)(); });
        }
        cv_.notify_one();
        return fut;
    }

private:
    void worker_loop() {
        while (true) {
            std::function<void()> task;
            {
                std::unique_lock<std::mutex> lock(mu_);
                cv_.wait(lock, [this]() { return stopping_ || !tasks_.empty(); });
                if (stopping_ && tasks_.empty()) return;
                task = std::move(tasks_.front());
                tasks_.pop_front();
            }
            try {
                task();
            } catch (...) {
            }
        }
    }

    std::mutex mu_;
    std::condition_variable cv_;
    std::deque<std::function<void()>> tasks_;
    std::vector<std::thread> workers_;
    bool stopping_ = false;
};

std::string rstrip_ws_local(const std::string& s) {
    size_t b = s.size();
    while (b > 0) {
        char c = s[b - 1];
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v') --b;
        else break;
    }
    return s.substr(0, b);
}

JsonValue make_seconds_json(std::initializer_list<std::pair<const char*, JsonValue>> items) {
    JsonValue seconds = JsonValue::make_object();
    for (const auto& kv : items) seconds.set(kv.first, kv.second);
    return seconds;
}

long long available_memory_mb() {
    MEMORYSTATUSEX status;
    ZeroMemory(&status, sizeof(status));
    status.dwLength = sizeof(status);
    if (!GlobalMemoryStatusEx(&status)) return -1;
    unsigned long long avail = std::min(status.ullAvailPhys, status.ullAvailPageFile);
    long long mb = static_cast<long long>(avail / (1024ULL * 1024ULL));
    const long long reserved = front_server_reserved_mb();
    if (reserved > 0) mb = mb > reserved ? mb - reserved : 0;
    return mb;
}

std::string driver_gpu_stem(const std::string& path) {
    std::string p = replace_all(path, "\\", "/");
    size_t start = p.rfind('/') == std::string::npos ? 0 : p.rfind('/') + 1;
    size_t dot = p.rfind('.');
    if (dot != std::string::npos && dot > start) return p.substr(start, dot - start);
    return p.substr(start);
}

std::vector<std::string> front_c_command(const std::string& front_path, bool is_gpu,
                                         const std::string& pre_path, const std::string& c_path,
                                         const std::string& pch_path) {
    std::vector<std::string> cmd = tool_command(front_path);
    if (!is_gpu) {
        cmd.push_back("--cpu");
        if (!pch_path.empty()) {
            cmd.push_back("--use-pch");
            cmd.push_back(pch_path);
        }
    }
    cmd.push_back("--all");
    cmd.push_back("--export-all");
    cmd.push_back(pre_path);
    cmd.push_back(c_path);
    return cmd;
}

std::vector<std::string> front_ir_command(const std::string& front_path, bool is_gpu,
                                          const std::string& bundle_path,
                                          const std::string& pre_path,
                                          const std::string& pch_path) {
    std::vector<std::string> cmd = tool_command(front_path);
    if (!is_gpu) {
        cmd.push_back("--cpu");
        if (!pch_path.empty()) {
            cmd.push_back("--use-pch");
            cmd.push_back(pch_path);
        }
    }
    cmd.push_back("--export-all");
    cmd.push_back("--ir-bundle");
    cmd.push_back(bundle_path);
    cmd.push_back(pre_path);
    return cmd;
}

bool ascii_digits_local(const std::string& text) {
    if (text.empty()) return false;
    for (char c : text) {
        if (c < '0' || c > '9') return false;
    }
    return true;
}

bool parse_u64_local(const std::string& text, unsigned long long& out) {
    if (!ascii_digits_local(text)) return false;
    unsigned long long value = 0;
    const unsigned long long limit = std::numeric_limits<unsigned long long>::max();
    for (char c : text) {
        unsigned long long digit = static_cast<unsigned long long>(c - '0');
        if (value > (limit - digit) / 10ULL) return false;
        value = value * 10ULL + digit;
    }
    out = value;
    return true;
}

struct FromIrStatusEntry {
    std::string kind;
    bool has_elapsed = false;
    unsigned long long elapsed_ms = 0;
    std::string payload;
};

std::string unescape_from_ir_status_local(const std::string& text) {
    std::string out;
    out.reserve(text.size());
    size_t i = 0;
    while (i < text.size()) {
        char c = text[i];
        if (c == '\\' && i + 1 < text.size()) {
            char nxt = text[i + 1];
            if (nxt == '\\') {
                out.push_back('\\');
                i += 2;
                continue;
            }
            if (nxt == 't') {
                out.push_back('\t');
                i += 2;
                continue;
            }
            if (nxt == 'r') {
                out.push_back('\r');
                i += 2;
                continue;
            }
            if (nxt == 'n') {
                out.push_back('\n');
                i += 2;
                continue;
            }
            out.push_back('\\');
            out.push_back(nxt);
            i += 2;
            continue;
        }
        out.push_back(c);
        i += 1;
    }
    return out;
}

std::map<size_t, FromIrStatusEntry> parse_from_ir_status_file(const std::string& path,
                                                              size_t count) {
    std::map<size_t, FromIrStatusEntry> statuses;
    auto raw = read_file_bytes(path);
    if (!raw) return statuses;
    const std::string& data = *raw;
    size_t start = 0;
    while (start <= data.size()) {
        size_t end = data.find('\n', start);
        std::string line;
        if (end == std::string::npos) {
            if (start == data.size()) break;
            line = data.substr(start);
        } else {
            line = data.substr(start, end - start);
        }
        if (!line.empty() && line.back() == '\r') line.pop_back();
        if (!line.empty()) {
            std::vector<std::string> parts;
            size_t pos = 0;
            bool split_ok = true;
            for (int k = 0; k < 3; ++k) {
                size_t tab = line.find('\t', pos);
                if (tab == std::string::npos) {
                    split_ok = false;
                    break;
                }
                parts.push_back(line.substr(pos, tab - pos));
                pos = tab + 1;
            }
            if (split_ok) {
                parts.push_back(line.substr(pos));
                unsigned long long idx_val = 0;
                if (parts.size() == 4 && parse_u64_local(parts[0], idx_val) &&
                    idx_val < static_cast<unsigned long long>(count) &&
                    statuses.find(static_cast<size_t>(idx_val)) == statuses.end() &&
                    (parts[1] == "ok" || parts[1] == "fail")) {
                    unsigned long long ms_val = 0;
                    bool ms_ok = true;
                    bool has_ms = !parts[2].empty();
                    if (has_ms && !parse_u64_local(parts[2], ms_val)) ms_ok = false;
                    if (ms_ok) {
                        FromIrStatusEntry entry;
                        entry.kind = parts[1];
                        entry.has_elapsed = has_ms;
                        entry.elapsed_ms = ms_val;
                        entry.payload = parts[3];
                        statuses[static_cast<size_t>(idx_val)] = entry;
                    }
                }
            }
        }
        if (end == std::string::npos) break;
        start = end + 1;
        if (start > data.size()) break;
    }
    return statuses;
}

bool from_ir_batch_paths_safe_local(const std::vector<std::shared_ptr<Item>>& items) {
    for (const auto& it : items) {
        const std::string* paths[2] = {&it->bundle, &it->gpu_obj};
        for (const std::string* path : paths) {
            if (path->empty()) return false;
            if (path->find('\t') != std::string::npos ||
                path->find('\r') != std::string::npos ||
                path->find('\n') != std::string::npos) {
                return false;
            }
        }
    }
    return true;
}

class ParallelCompiler {
public:
    ParallelCompiler(std::vector<BatchTarget> targets, ClInfo cl_info, Options opts, Tools tools,
                     std::string root, ObjCacheHook* cache, PchEmitter* pch_emitter)
        : targets_(std::move(targets)),
          cl_info_(std::move(cl_info)),
          opts_(std::move(opts)),
          tools_(std::move(tools)),
          root_(std::move(root)),
          cache_(cache),
          pch_emitter_(pch_emitter ? pch_emitter : &default_pch_emitter_) {}

    int run() {
        profile_enabled_ = tool_env::get_bool(tool_env::EnvVar::DRIVER_PROFILE) ||
                           tool_env::get_bool(tool_env::EnvVar::DRIVER_PROFILE_PCH) ||
                           tool_env::get_bool(tool_env::EnvVar::DRIVER_PROFILE_MEM);
        profile_start_ = perf_counter();
        profile_log("run_start");
        jobs_ = std::max(1, opts_.jobs);
        batch_limit_ = std::max(1, opts_.gpu_batch_size);
        from_ir_batch_max_ = std::max(0, opts_.from_ir_batch_max);
        from_ir_batch_wait_ms_ = std::max(0, opts_.from_ir_batch_wait_ms);
        state_file_ = resolve_state_file(opts_);
        tmp_root_ = opts_.work_dir.has_value() ? *opts_.work_dir : temp_dir();
        create_dirs(tmp_root_);
        normalized_flags_ = normalize_cl_flags(cl_info_.flags, opts_.normalize_abi);
        base_flags_ = cl_info_.flags;
        show_includes_ = cl_info_.show_includes;
        cache_enabled_ = cache_ != nullptr && cache_->enabled();
        mem_override_mb_ = env_mem_budget_mb();
        avail_start_mb_ = available_memory_mb();
        if (mem_override_mb_ > 0) {
            mem_budget_ = std::max(kMemBudgetMinMb, mem_override_mb_);
        } else if (avail_start_mb_ < 0) {
            mem_budget_ = -1;
        } else {
            mem_budget_ = std::max(
                512LL, static_cast<long long>(avail_start_mb_ * kMemBudgetFraction) -
                           kMemBudgetCushionMb);
        }
        profile_log("mem_budget avail_mb=" + std::to_string(avail_start_mb_) +
                    " budget_mb=" + std::to_string(mem_budget_) +
                    " override_mb=" + std::to_string(mem_override_mb_) +
                    " fraction=0.70 cushion_mb=" + std::to_string(kMemBudgetCushionMb));

        for (size_t idx = 0; idx < targets_.size(); ++idx) {
            const BatchTarget& target = targets_[idx];
            const std::string& source = target.source;
            std::string kind = source_kind(source, cl_info_);
            std::string obj = target.obj;
            std::string obj_abs = absolute_path(obj);
            prepare_obj(obj_abs);
            auto item = std::make_shared<Item>();
            item->idx = idx;
            item->source = source;
            item->obj_abs = obj_abs;
            item->obj = obj;
            item->kind = kind;
            item->depfile = target.depfile;
            item->tu_display = display_tu(source);
            item->record = make_base_record(source, obj, kind);
            item->started = perf_counter();
            item->source_bytes = safe_file_size(source);
            items_.push_back(item);
        }
        profile_log("items_built count=" + std::to_string(items_.size()));

        if (cache_enabled_) {
            for (auto& item : items_) {
                try {
                    const double lookup_start = perf_counter();
                    ObjCacheHit hit = cache_->lookup_restore(item->source, item->kind,
                                                              item->obj_abs, normalized_flags_,
                                                              show_includes_);
                    if (hit.hit) {
                        double elapsed = round3(perf_counter() - lookup_start);
                        item->record.set("route", JsonValue::make_string("cached_obj"));
                        item->record.set("status", JsonValue::make_string("CACHE_HIT"));
                        item->record.set("reason", JsonValue::make_string("object_cache"));
                        item->record.set("cache_hit", JsonValue::make_bool(true));
                        item->record.set(
                            "seconds",
                            make_seconds_json({{"total", JsonValue::make_number(elapsed)},
                                               {"gpu", JsonValue::make_number(0.0)},
                                               {"preprocess", JsonValue::make_number(0.0)},
                                               {"front", JsonValue::make_number(0.0)},
                                               {"gpu2exe", JsonValue::make_number(0.0)},
                                               {"cl", JsonValue::make_number(0.0)}}));
                        if (show_includes_) {
                            for (const std::string& line : hit.include_notes) {
                                std::fwrite(line.data(), 1, line.size(), stdout);
                                std::fputc('\n', stdout);
                            }
                            std::fflush(stdout);
                        }
                        write_item_depfile_deps(item, hit.deps);
                        append_record(state_file_, item->record);
                        item->cached_hit = true;
                    }
                } catch (...) {
                }
            }
        }

        if (opts_.fallback && tools_.cl.has_value()) {
            bool any_route_lookup = false;
            for (const auto& item : items_) {
                if (item->cached_hit || is_cpu_o2(item->source, opts_.cpu_o2)) continue;
                any_route_lookup = true;
                break;
            }
            if (any_route_lookup) {
                route_cache_ = std::make_unique<NegativeRouteCache>(
                    opts_, tools_, normalized_flags_, show_includes_,
                    cache_ != nullptr ? cache_->binary_hash_cache() : nullptr);
                for (auto& item : items_) {
                    if (item->cached_hit || is_cpu_o2(item->source, opts_.cpu_o2)) continue;
                    try {
                        item->route_cache_reason =
                            route_cache_->lookup(item->source, item->kind);
                    } catch (...) {
                        item->route_cache_reason.clear();
                    }
                }
            }
        }

        profile_log("cache_prefetch_done");
        bool any_pending = false;
        for (const auto& item : items_) {
            if (!item->cached_hit) {
                any_pending = true;
                break;
            }
        }
        if (!any_pending) {
            pch_verbose_ = opts_.verbose;
            setup_pch();
            profile_log("pch_setup_done");
            profile_log("workers_idle rc=" + std::to_string(overall_rc_.load()));
            profile_log("mem_stats acquires=" + std::to_string(mem_acquires_) +
                        " waits=" + std::to_string(mem_waits_) +
                        " timeouts=" + std::to_string(mem_timeouts_) +
                        " backoffs=" + std::to_string(mem_backoffs_) +
                        " backoff_timeouts=" + std::to_string(mem_backoff_timeouts_) +
                        " peak_reserved_mb=" + std::to_string(mem_peak_reserved_));
            cleanup();
            profile_log("cleanup_done");
            return overall_rc_.load();
        }
        pool_ = std::make_unique<ThreadPool>(jobs_);
        pch_verbose_ = opts_.verbose;
        setup_pch();
        profile_log("pch_setup_done");

        if (opts_.work_steal && tools_.cl.has_value()) {
            steal_thread_running_ = true;
            steal_thread_ = std::thread([this]() { steal_worker_loop(); });
        }
        gpu_thread_ = std::thread([this]() {
            if (opts_.work_steal) gpu_worker_loop_steal();
            else gpu_worker_loop();
        });

        try {
            for (auto& item : items_) {
                if (item->cached_hit) continue;
                if (is_cpu_o2(item->source, opts_.cpu_o2)) {
                    submit_cpu([this, item]() { compile_o2_task(item); });
                    continue;
                }
                if (item->kind == "c" && !show_includes_ && !cache_enabled_ &&
                    !item_has_depfile(item)) {
                    item->mode = "c";
                    item->gpu_src = item->source;
                    item->extra_flags = translate_gpu_c_flags(base_flags_);
                    std::string cached_reason = item->route_cache_reason;
                    if (!cached_reason.empty()) {
                        item->route_cache_hit = true;
                        submit_cpu([this, item, cached_reason]() {
                            run_fallback_and_finalize(item, cached_reason, "", 0.0);
                        });
                    } else if (!tools_.gpu2exe.has_value()) {
                        submit_cpu([this, item]() {
                            run_fallback_and_finalize(item, "gpu2exe_missing",
                                                      toolchain_exe_name() + " not found", 0.0);
                        });
                    } else {
                        submit_gpu(item);
                    }
                    continue;
                }
                submit_cpu([this, item]() { preprocess_front_task(item); });
            }
            {
                std::unique_lock<std::mutex> lock(cond_mu_);
                while (cpu_ > 0 || gpu_ > 0) {
                    cond_cv_.wait_for(lock, std::chrono::milliseconds(50));
                }
                stop_ = true;
                cond_cv_.notify_all();
            }
        } catch (...) {
            {
                std::lock_guard<std::mutex> lock(cond_mu_);
                stop_ = true;
                cond_cv_.notify_all();
            }
            cleanup();
            throw;
        }
        profile_log("workers_idle rc=" + std::to_string(overall_rc_.load()));
        profile_log("mem_stats acquires=" + std::to_string(mem_acquires_) +
                    " waits=" + std::to_string(mem_waits_) +
                    " timeouts=" + std::to_string(mem_timeouts_) +
                    " backoffs=" + std::to_string(mem_backoffs_) +
                    " backoff_timeouts=" + std::to_string(mem_backoff_timeouts_) +
                    " peak_reserved_mb=" + std::to_string(mem_peak_reserved_));
        cleanup();
        profile_log("cleanup_done");
        return overall_rc_.load();
    }

private:
    class MemorySlot {
    public:
        MemorySlot(ParallelCompiler& pc, long long mb, double max_wait = 60.0) : pc_(pc) {
            pc_.acquire_memory(mb, max_wait, mb_, got_);
        }
        ~MemorySlot() {
            if (got_) pc_.release_memory(mb_);
        }

    private:
        ParallelCompiler& pc_;
        long long mb_ = 0;
        bool got_ = false;
    };

    long long current_memory_limit_mb() const {
        if (mem_override_mb_ > 0) {
            return std::max(kMemBudgetMinMb, mem_override_mb_);
        }
        long long avail = available_memory_mb();
        if (avail < 0) return -1;
        return std::max(512LL, static_cast<long long>(avail * kMemBudgetFraction) -
                                   kMemBudgetCushionMb);
    }

    void acquire_memory(long long mb, double max_wait, long long& out_mb, bool& got) {
        out_mb = 0;
        got = false;
        long long limit = current_memory_limit_mb();
        if (limit < 0) return;
        double start = perf_counter();
        double deadline = start + max_wait;
        bool waited = false;
        bool timed_out = false;
        long long clamped = 0;
        long long reserved_after = 0;
        {
            std::unique_lock<std::mutex> lock(mem_mu_);
            while (true) {
                limit = current_memory_limit_mb();
                if (limit < 0) {
                    got = true;
                    clamped = 0;
                    out_mb = 0;
                    break;
                }
                clamped = std::max(kMemBudgetMinMb, std::min(mb, limit));
                if (mem_reserved_ + clamped <= limit) {
                    mem_reserved_ += clamped;
                    if (mem_reserved_ > mem_peak_reserved_) {
                        mem_peak_reserved_ = mem_reserved_;
                    }
                    mem_acquires_++;
                    got = true;
                    out_mb = clamped;
                    reserved_after = mem_reserved_;
                    break;
                }
                waited = true;
                if (perf_counter() >= deadline) {
                    timed_out = true;
                    mem_timeouts_++;
                    reserved_after = mem_reserved_;
                    break;
                }
                mem_cv_.wait_for(lock, std::chrono::milliseconds(100));
            }
            if (waited) mem_waits_++;
        }
        double elapsed = perf_counter() - start;
        std::string limit_text = limit < 0 ? std::string("none") : std::to_string(limit);
        if (got && clamped > 0) {
            profile_log("mem_slot event=acquire mb=" + std::to_string(clamped) +
                        " reserved=" + std::to_string(reserved_after) +
                        " limit=" + limit_text + " wait_s=" + fmt_seconds(elapsed));
        } else if (timed_out || waited) {
            profile_log("mem_slot event=" + std::string(timed_out ? "timeout" : "wait") +
                        " mb=" + std::to_string(clamped) +
                        " reserved=" + std::to_string(reserved_after) +
                        " limit=" + limit_text + " wait_s=" + fmt_seconds(elapsed));
        }
    }

    void release_memory(long long mb) {
        long long remaining = 0;
        {
            std::lock_guard<std::mutex> lock(mem_mu_);
            mem_reserved_ -= mb;
            remaining = mem_reserved_;
            mem_cv_.notify_all();
        }
        if (mb > 0) {
            profile_log("mem_slot event=release mb=" + std::to_string(mb) +
                        " reserved=" + std::to_string(remaining));
        }
    }

    double wait_for_memory_headroom(long long mb, const char* context,
                                    double max_wait = kMemBackoffMaxWaitS) {
        double start = perf_counter();
        double deadline = start + max_wait;
        bool timed_out = false;
        bool waited = false;
        long long reserved_now = 0;
        long long limit_now = -1;
        {
            std::unique_lock<std::mutex> lock(mem_mu_);
            while (true) {
                limit_now = current_memory_limit_mb();
                if (limit_now < 0) break;
                long long need = std::max(kMemBudgetMinMb, std::min(mb, limit_now));
                reserved_now = mem_reserved_;
                if (reserved_now + need <= limit_now) break;
                waited = true;
                if (perf_counter() >= deadline) {
                    timed_out = true;
                    break;
                }
                mem_cv_.wait_for(lock, std::chrono::milliseconds(50));
            }
            mem_backoffs_++;
            if (timed_out) mem_backoff_timeouts_++;
        }
        double elapsed = perf_counter() - start;
        profile_log("mem_backoff context=" + std::string(context) +
                    " mb=" + std::to_string(mb) +
                    " wait_s=" + fmt_seconds(elapsed) +
                    " waited=" + (waited ? "1" : "0") +
                    " timed_out=" + (timed_out ? "1" : "0") +
                    " reserved=" + std::to_string(reserved_now) +
                    " limit=" + (limit_now < 0 ? std::string("none")
                                               : std::to_string(limit_now)));
        return elapsed;
    }

    static long long safe_file_size(const std::string& path) {
        if (path.empty()) return 0;
        long long sz = file_size(path);
        return sz > 0 ? sz : 0;
    }

    void lock_print(const std::string& message) {
        std::lock_guard<std::mutex> lock(print_mu_);
        std::fwrite(message.data(), 1, message.size(), stderr);
        std::fputc('\n', stderr);
        std::fflush(stderr);
    }

    void profile_log(const std::string& message) {
        if (!profile_enabled_) return;
        std::lock_guard<std::mutex> lock(print_mu_);
        std::fprintf(stderr, "gpu2exe-driver-profile: t=%.4f %s\n",
                     perf_counter() - profile_start_, message.c_str());
        std::fflush(stderr);
    }

    static std::string fmt_seconds(double value) {
        char buf[32];
        std::snprintf(buf, sizeof(buf), "%.3f", value);
        return std::string(buf);
    }

    void lock_write_stderr(const std::string& log) {
        if (log.empty()) return;
        std::lock_guard<std::mutex> lock(print_mu_);
        std::fwrite(log.data(), 1, log.size(), stderr);
        if (log.back() != '\n') std::fputc('\n', stderr);
        std::fflush(stderr);
    }

    void lock_forward_output(const RunResult& result, bool include_show_notes = true) {
        std::lock_guard<std::mutex> lock(print_mu_);
        forward_cl_output(result, include_show_notes);
    }

    void lock_emit_show_includes(const std::string& log) {
        std::lock_guard<std::mutex> lock(print_mu_);
        emit_show_includes(log);
    }

    void set_failure(int rc) {
        if (rc) {
            int expected = 0;
            overall_rc_.compare_exchange_strong(expected, rc);
        }
    }

    std::function<void()> make_cpu_wrapper(std::function<void()> fn, bool counts_front = true) {
        return [this, fn, counts_front]() {
            try {
                fn();
            } catch (const std::exception& exc) {
                lock_print(std::string("gpu2exe-driver: internal error: ") + exc.what());
            } catch (...) {
                lock_print("gpu2exe-driver: internal error: unknown exception");
            }
            {
                std::lock_guard<std::mutex> lock(cond_mu_);
                cpu_ -= 1;
                if (counts_front) front_cpu_ -= 1;
                cond_cv_.notify_all();
            }
        };
    }

    void submit_cpu(std::function<void()> fn) {
        {
            std::lock_guard<std::mutex> lock(cond_mu_);
            cpu_ += 1;
            front_cpu_ += 1;
        }
        try {
            pool_->submit(make_cpu_wrapper(std::move(fn), true));
        } catch (...) {
            {
                std::lock_guard<std::mutex> lock(cond_mu_);
                cpu_ -= 1;
                front_cpu_ -= 1;
                cond_cv_.notify_all();
            }
            throw;
        }
    }

    void submit_gpu(std::shared_ptr<Item> item) {
        item->gpu_done = false;
        if (opts_.work_steal) {
            long long max_bytes = item->source_bytes;
            if (!item->pre.empty()) max_bytes = std::max(max_bytes, safe_file_size(item->pre));
            if (!item->c.empty()) max_bytes = std::max(max_bytes, safe_file_size(item->c));
            if (!item->bundle.empty()) max_bytes = std::max(max_bytes, safe_file_size(item->bundle));
            item->tu_bytes = max_bytes;
            const StealEligibility elig = compute_steal_eligibility(
                opts_.direct_ir, item->kind, item->mode, item->source_bytes, item->tu_bytes,
                opts_.steal_min_bytes, item->steal_retry, tools_.cl.has_value());
            item->stealable = elig.stealable;
            item->direct_ir_steal = elig.direct_ir_steal;
        }
        {
            std::lock_guard<std::mutex> lock(cond_mu_);
            gpu_ += 1;
            gpu_queue_.push_back(item);
            cond_cv_.notify_all();
        }
    }

    void finish_gpu_only(std::shared_ptr<Item> item) {
        if (item) item->gpu_done = true;
        std::lock_guard<std::mutex> lock(cond_mu_);
        gpu_ -= 1;
        cond_cv_.notify_all();
    }

    void cleanup_item(std::shared_ptr<Item> item) {
        if (item->tmp_dir.empty()) return;
        if (opts_.keep_temp) lock_print("gpu2exe-driver: kept temp dir " + item->tmp_dir);
        else remove_tree(item->tmp_dir);
    }

    void prepare_obj(const std::string& obj_abs) {
        std::string parent = dirname(obj_abs);
        if (!parent.empty()) create_dirs(parent);
        remove_file(obj_abs);
    }

    bool item_has_depfile(const std::shared_ptr<Item>& item) const {
        return item->depfile.has_value() && !item->depfile->empty();
    }

    void write_item_depfile_deps(const std::shared_ptr<Item>& item,
                                 const std::vector<std::string>& deps) {
        if (!item_has_depfile(item)) return;
        try {
            if (write_depfile(*item->depfile, item->obj, item->source, deps)) return;
        } catch (...) {
        }
        lock_print("gpu2exe-driver: cannot write depfile " + *item->depfile + " for " +
                   item->tu_display);
        set_failure(1);
    }

    void write_item_depfile(const std::shared_ptr<Item>& item,
                            const std::string& extra_log = std::string()) {
        if (!item_has_depfile(item)) return;
        std::string pre = (!item->pre.empty() && file_exists(item->pre))
                              ? item->pre
                              : std::string();
        std::string log = item->pre_summary;
        if (!extra_log.empty()) {
            if (!log.empty()) log.push_back('\n');
            log += extra_log;
        }
        std::vector<std::string> deps =
            collect_dep_paths(pre, item->source, log, normalized_flags_);
        write_item_depfile_deps(item, deps);
    }

    std::string ensure_batch_root() {
        if (batch_root_.empty()) {
            batch_root_ = make_temp_dir("gpu2exe_driver_batch_", tmp_root_);
        }
        return batch_root_;
    }

    std::tuple<std::string, std::string, std::string, std::string, std::string> ensure_item_paths(
        std::shared_ptr<Item> item) {
        if (!item->tmp_dir.empty()) {
            return {item->tmp_dir, item->pre, item->c, item->bundle, item->gpu_obj};
        }
        std::string tmp_dir = make_temp_dir("gpu2exe_driver_", tmp_root_);
        char stem[64];
        std::snprintf(stem, sizeof(stem), "tu_%04zu", item->idx);
        std::string pre_path = join_path(tmp_dir, std::string(stem) + ".i");
        std::string c_path = join_path(tmp_dir, std::string(stem) + ".c");
        std::string bundle_path = join_path(tmp_dir, std::string(stem) + ".gxir");
        std::string gpu_obj = join_path(tmp_dir, std::string(stem) + ".gpu.obj");
        item->tmp_dir = tmp_dir;
        item->pre = pre_path;
        item->c = c_path;
        item->bundle = bundle_path;
        item->gpu_obj = gpu_obj;
        item->has_tmp_paths = true;
        item->preprocess_seconds = 0.0;
        item->front_seconds = 0.0;
        item->pre_summary = "";
        return {tmp_dir, pre_path, c_path, bundle_path, gpu_obj};
    }

    JsonValue make_base_record(const std::string& source, const std::string& obj,
                               const std::string& kind) {
        std::string obj_abs = absolute_path(obj);
        JsonValue record = JsonValue::make_object();
        record.set("key", JsonValue::make_string(normcase_path(obj_abs)));
        record.set("tu", JsonValue::make_string(display_tu(source)));
        record.set("kind", JsonValue::make_string(kind));
        record.set("obj", JsonValue::make_string(display_tu(obj)));
        record.set("cache_hit", JsonValue::make_bool(false));
        record.set("ts", JsonValue::make_number(round3(unix_time())));
        return record;
    }

    void cache_store_item(std::shared_ptr<Item> item) {
        if (!cache_) return;
        const JsonValue* hit_field = item->record.get("cache_hit");
        if (hit_field && json_truthy(*hit_field)) return;
        const std::string& pre_path = item->pre;
        if (pre_path.empty() || !file_exists(pre_path)) return;
        try {
            cache_->store(item->source, item->kind, item->obj_abs, pre_path, item->pre_summary,
                          item->pch_digest, normalized_flags_, show_includes_);
        } catch (const std::exception&) {
            if (opts_.verbose) {
                lock_print("gpu2exe-driver: object cache store failed for " + item->tu_display);
            }
        } catch (...) {
            if (opts_.verbose) {
                lock_print("gpu2exe-driver: object cache store failed for " + item->tu_display);
            }
        }
    }

    void apply_pch_record_fields(std::shared_ptr<Item> item) {
        if (!item->has_pch_path && !item->has_pch_used_key) return;
        item->record.set("pch_used", JsonValue::make_bool(item->pch_used));
        if (item->has_pch_path && !item->pch_path.empty()) {
            item->record.set("pch_prefix_len", JsonValue::make_int(item->pch_prefix_len));
            item->record.set("pch_cache_hit", JsonValue::make_bool(item->pch_cache_hit));
            if (item->pch_anchor.has_value() && !item->pch_anchor->empty()) {
                item->record.set("pch_anchor", JsonValue::make_string(*item->pch_anchor));
            }
        }
    }

    RunResult run_front_tool(const std::string& front_path, bool is_gpu,
                             const std::vector<std::string>& cmd, double timeout) {
        if (is_gpu) return run_gpu_tool(front_path, cmd, timeout, opts_.guard, root_);
        return run_front_cpu_tool(front_path, cmd, timeout, "front");
    }

    void run_fallback_and_finalize(std::shared_ptr<Item> item, std::string reason,
                                   const std::string& log, double gpu2exe_seconds) {
        apply_pch_record_fields(item);
        JsonValue& record = item->record;
        if (!log.empty()) {
            record.set("gpu_fail_log", JsonValue::make_string(log));
        }
        if (item->route_cache_hit) {
            record.set("route_cache_hit", JsonValue::make_bool(true));
        }
        const std::string& source = item->source;
        const std::string& obj_abs = item->obj_abs;
        double started = item->started;
        double pre_s = item->preprocess_seconds;
        double front_s = item->front_seconds;
        double gpu_s = item->gpu2exe_seconds + gpu2exe_seconds;
        double gpu_total = round3(pre_s + front_s + gpu_s);
        if (reason.empty()) reason = "gpu2exe_failed";
        if (!opts_.fallback) {
            lock_write_stderr(log);
            double elapsed = round3(perf_counter() - started);
            record.set("route", JsonValue::make_string("failed"));
            record.set("status", JsonValue::make_string("COMPILE_FAIL"));
            record.set("reason", JsonValue::make_string(reason));
            record.set("seconds",
                       make_seconds_json(
                           {{"total", JsonValue::make_number(elapsed)},
                            {"gpu", JsonValue::make_number(gpu_total)},
                            {"preprocess", JsonValue::make_number(round3(pre_s))},
                            {"front", JsonValue::make_number(round3(front_s))},
                            {"gpu2exe", JsonValue::make_number(round3(gpu_s))},
                            {"cl", JsonValue::make_number(0.0)}}));
            append_record(state_file_, record);
            lock_print("gpu2exe-driver: " + item->tu_display + ": GPU compile failed (" + reason +
                       "); fallback disabled");
            set_failure(1);
            cleanup_item(item);
            return;
        }
        if (!tools_.cl.has_value()) {
            double elapsed = round3(perf_counter() - started);
            record.set("route", JsonValue::make_string("failed"));
            record.set("status", JsonValue::make_string("COMPILE_FAIL"));
            record.set("reason", JsonValue::make_string(reason));
            record.set("seconds",
                       make_seconds_json({{"total", JsonValue::make_number(elapsed)},
                                          {"gpu", JsonValue::make_number(gpu_total)},
                                          {"cl", JsonValue::make_number(0.0)}}));
            append_record(state_file_, record);
            lock_print("gpu2exe-driver: " + item->tu_display + ": GPU path failed (" + reason +
                       ") and cl.exe was not found for fallback");
            set_failure(1);
            cleanup_item(item);
            return;
        }
        if (is_memory_pressure_reason(reason)) {
            wait_for_memory_headroom(500, "cl_fallback");
        }
        prepare_obj(obj_abs);
        std::vector<std::string> cmd = tool_command(*tools_.cl);
        cmd.push_back("/nologo");
        cmd.push_back("/c");
        cmd.insert(cmd.end(), normalized_flags_.begin(), normalized_flags_.end());
        if (show_includes_ || item_has_depfile(item)) cmd.push_back("/showIncludes");
        cmd.push_back("/Fo" + obj_abs);
        cmd.push_back(source);
        RunResult result;
        {
            MemorySlot slot(*this, 500);
            result = run_tool(cmd, *opts_.cl_timeout);
        }
        lock_forward_output(result, show_includes_);
        CoffCheck cc = coff_check(obj_abs);
        double elapsed = round3(perf_counter() - started);
        double cl_seconds = round3(result.seconds);
        if (result.rc == 0 && cc.ok) {
            record.set("route", JsonValue::make_string("msvc_fallback"));
            record.set("status", JsonValue::make_string("MSVC_FALLBACK"));
            record.set("reason", JsonValue::make_string(reason));
            record.set("seconds",
                       make_seconds_json(
                           {{"total", JsonValue::make_number(elapsed)},
                            {"gpu", JsonValue::make_number(gpu_total)},
                            {"preprocess", JsonValue::make_number(round3(pre_s))},
                            {"front", JsonValue::make_number(round3(front_s))},
                            {"gpu2exe", JsonValue::make_number(round3(gpu_s))},
                            {"cl", JsonValue::make_number(cl_seconds)}}));
            if (route_cache_) route_cache_->record(item->source, item->kind, reason);
            write_item_depfile(item, result.log);
            cache_store_item(item);
            append_record(state_file_, record);
            cleanup_item(item);
            return;
        }
        std::string cl_reason = result.timed_out ? "cl_timeout" : "cl_failed";
        if (result.rc == 0 && !cc.ok) cl_reason = "cl_bad_object";
        record.set("route", JsonValue::make_string("failed"));
        record.set("status", JsonValue::make_string("COMPILE_FAIL"));
        record.set("reason", JsonValue::make_string(reason));
        record.set("cl_reason", JsonValue::make_string(cl_reason));
        record.set("seconds",
                   make_seconds_json({{"total", JsonValue::make_number(elapsed)},
                                      {"gpu", JsonValue::make_number(gpu_total)},
                                      {"preprocess", JsonValue::make_number(round3(pre_s))},
                                      {"front", JsonValue::make_number(round3(front_s))},
                                      {"gpu2exe", JsonValue::make_number(round3(gpu_s))},
                                      {"cl", JsonValue::make_number(cl_seconds)}}));
        append_record(state_file_, record);
        lock_print("gpu2exe-driver: " + item->tu_display +
                   ": compile failed after GPU fallback (" + reason + "; cl " + cl_reason + ")");
        set_failure(result.rc ? result.rc : 1);
        cleanup_item(item);
    }

    void finalize_gpu_success(std::shared_ptr<Item> item, const std::string& out_path,
                              double gpu2exe_seconds) {
        apply_pch_record_fields(item);
        JsonValue& record = item->record;
        const std::string& obj_abs = item->obj_abs;
        std::error_code ec;
        fs::rename(upath(out_path), upath(obj_abs), ec);
        if (ec) {
            std::error_code copy_ec;
            fs::copy_file(upath(out_path), upath(obj_abs),
                          fs::copy_options::overwrite_existing, copy_ec);
        }
        if (show_includes_ && !item->pre_summary.empty()) {
            lock_emit_show_includes(item->pre_summary);
        }
        std::string route;
        if (item->kind == "c") route = "gpu_c";
        else if (!item->route_hint.empty()) route = item->route_hint;
        else if (opts_.direct_ir) route = "gpu_direct_ir";
        else route = "gpu_cpp";
        double elapsed = round3(perf_counter() - item->started);
        double pre_s = item->preprocess_seconds;
        double front_s = item->front_seconds;
        double gpu_s = item->gpu2exe_seconds + gpu2exe_seconds;
        double gpu_total = round3(pre_s + front_s + gpu_s);
        record.set("route", JsonValue::make_string(route));
        record.set("status", JsonValue::make_string("GPU_PASS"));
        record.set("reason", JsonValue::make_string("pass"));
        record.set("seconds",
                   make_seconds_json({{"total", JsonValue::make_number(elapsed)},
                                      {"gpu", JsonValue::make_number(gpu_total)},
                                      {"preprocess", JsonValue::make_number(round3(pre_s))},
                                      {"front", JsonValue::make_number(round3(front_s))},
                                      {"gpu2exe", JsonValue::make_number(round3(gpu_s))},
                                      {"cl", JsonValue::make_number(0.0)}}));
        write_item_depfile(item);
        cache_store_item(item);
        append_record(state_file_, record);
        cleanup_item(item);
    }

    void compile_o2_task(std::shared_ptr<Item> item) {
        JsonValue& record = item->record;
        const std::string& obj_abs = item->obj_abs;
        const std::string& source = item->source;
        double started = item->started;
        if (!tools_.cl.has_value()) {
            std::string message =
                "gpu2exe-driver: cl.exe not found for CPU_O2_TUS " + item->tu_display;
            lock_print(message);
            record.set("route", JsonValue::make_string("failed"));
            record.set("status", JsonValue::make_string("COMPILE_FAIL"));
            record.set("reason", JsonValue::make_string("cl_missing"));
            record.set("seconds",
                       make_seconds_json({{"total", JsonValue::make_number(
                                                       round3(perf_counter() - started))}}));
            append_record(state_file_, record);
            set_failure(1);
            return;
        }
        if (cache_enabled_ || item_has_depfile(item)) {
            try {
                ensure_item_paths(item);
                std::vector<std::string> pre_cmd = tool_command(*tools_.cl);
                pre_cmd.push_back("/nologo");
                pre_cmd.push_back("/P");
                pre_cmd.push_back("/Fi" + item->pre);
                pre_cmd.insert(pre_cmd.end(), normalized_flags_.begin(), normalized_flags_.end());
                if (show_includes_ || item_has_depfile(item)) pre_cmd.push_back("/showIncludes");
                pre_cmd.push_back(source);
                RunResult pre_result;
                {
                    MemorySlot slot(*this, 300);
                    pre_result = run_tool(pre_cmd, *opts_.preprocess_timeout);
                }
                item->preprocess_seconds = pre_result.seconds;
                if (pre_result.rc == 0 && file_exists(item->pre) && file_size(item->pre) > 0) {
                    item->pre_summary = pre_result.log;
                }
            } catch (...) {
            }
        }
        std::vector<std::string> flags = force_o2(normalized_flags_);
        std::vector<std::string> cmd = tool_command(*tools_.cl);
        cmd.push_back("/nologo");
        cmd.push_back("/c");
        cmd.insert(cmd.end(), flags.begin(), flags.end());
        if (show_includes_ || item_has_depfile(item)) cmd.push_back("/showIncludes");
        cmd.push_back("/Fo" + obj_abs);
        cmd.push_back(source);
        RunResult result;
        {
            MemorySlot slot(*this, 500);
            result = run_tool(cmd, *opts_.cl_timeout);
        }
        lock_forward_output(result, show_includes_);
        CoffCheck cc = coff_check(obj_abs);
        double elapsed = round3(perf_counter() - started);
        double cl_seconds = round3(result.seconds);
        if (result.rc == 0 && cc.ok) {
            record.set("route", JsonValue::make_string("cpu_o2"));
            record.set("status", JsonValue::make_string("CPU_O2"));
            record.set("reason", JsonValue::make_string("cpu_o2_list"));
            record.set("seconds",
                       make_seconds_json({{"total", JsonValue::make_number(elapsed)},
                                          {"cl", JsonValue::make_number(cl_seconds)}}));
            write_item_depfile(item, result.log);
            cache_store_item(item);
            cleanup_item(item);
            append_record(state_file_, record);
            return;
        }
        std::string reason = result.timed_out ? "cl_timeout" : "cl_failed";
        if (result.rc == 0 && !cc.ok) reason = "cl_bad_object";
        record.set("route", JsonValue::make_string("failed"));
        record.set("status", JsonValue::make_string("COMPILE_FAIL"));
        record.set("reason", JsonValue::make_string(reason));
        record.set("seconds",
                   make_seconds_json({{"total", JsonValue::make_number(elapsed)},
                                      {"cl", JsonValue::make_number(cl_seconds)}}));
        cleanup_item(item);
        append_record(state_file_, record);
        lock_print("gpu2exe-driver: " + item->tu_display + ": CPU_O2 compile failed (" + reason +
                   ")");
        set_failure(result.rc ? result.rc : 1);
    }

    void run_cpu_c_front_worker(std::shared_ptr<Item> item, const std::string& fallback_reason,
                                const std::string& fallback_log) {
        const std::string& pre_path = item->pre;
        const std::string& c_path = item->c;
        if (!tools_.front.has_value()) {
            run_fallback_and_finalize(item, fallback_reason,
                                      fallback_log.empty() ? "front.cpu.exe not found"
                                                           : fallback_log,
                                      item->gpu2exe_seconds);
            return;
        }
        std::vector<std::string> cmd = front_c_command(*tools_.front, false, pre_path, c_path, "");
        double pre_mb = 4.0;
        if (file_exists(pre_path)) {
            long long sz = file_size(pre_path);
            if (sz >= 0) pre_mb = std::max(0.1, static_cast<double>(sz) / (1024.0 * 1024.0));
        }
        long long reserve = std::max(300LL, static_cast<long long>(pre_mb * 110.0));
        RunResult result;
        {
            MemorySlot slot(*this, reserve);
            result = run_front_cpu_tool(*tools_.front, cmd, *opts_.front_timeout, "front");
        }
        item->front_seconds += result.seconds;
        bool c_ok = file_exists(c_path) && file_size(c_path) > 0;
        if (result.timed_out || result.rc != 0 || !c_ok) {
            run_fallback_and_finalize(item, classify_front_failure(result, c_path, false),
                                      result.log, item->gpu2exe_seconds);
            return;
        }
        if (opts_.max_gpu_c_bytes > 0 && file_size(c_path) > opts_.max_gpu_c_bytes) {
            run_fallback_and_finalize(item, "front_c_too_large", "", item->gpu2exe_seconds);
            return;
        }
        if (!tools_.gpu2exe.has_value()) {
            run_fallback_and_finalize(item, "gpu2exe_missing",
                                      toolchain_exe_name() + " not found", item->gpu2exe_seconds);
            return;
        }
        item->mode = "cpp";
        item->gpu_src = c_path;
        item->extra_flags.clear();
        item->route_hint = "gpu_cpp";
        long long c_size = file_size(c_path);
        if (c_size < 0) c_size = 0;
        item->batchable = c_size <= 65536;
        submit_gpu(item);
    }

    void requeue_gpu_after_steal(std::shared_ptr<Item> item) {
        item->steal_retry = true;
        item->stealable = false;
        item->direct_ir_steal = false;
        std::lock_guard<std::mutex> lock(cond_mu_);
        gpu_ += 1;
        gpu_queue_.push_back(item);
        cond_cv_.notify_all();
    }

    void compile_steal_task(std::shared_ptr<Item> item) {
        JsonValue& record = item->record;
        const std::string& obj_abs = item->obj_abs;
        const std::string& source = item->source;
        double started = item->started;
        double pre_s = item->preprocess_seconds;
        double front_s = item->front_seconds;
        double gpu_s = item->gpu2exe_seconds;
        double gpu_total = round3(pre_s + front_s + gpu_s);
        if (!tools_.cl.has_value()) {
            if (tools_.gpu2exe.has_value() && !item->steal_retry) {
                requeue_gpu_after_steal(item);
                return;
            }
            std::string message =
                "gpu2exe-driver: cl.exe not found for stolen TU " + item->tu_display;
            lock_print(message);
            record.set("route", JsonValue::make_string("failed"));
            record.set("status", JsonValue::make_string("COMPILE_FAIL"));
            record.set("reason", JsonValue::make_string("cl_missing"));
            record.set("seconds",
                       make_seconds_json({{"total", JsonValue::make_number(
                                                       round3(perf_counter() - started))},
                                          {"cl", JsonValue::make_number(0.0)}}));
            append_record(state_file_, record);
            set_failure(1);
            cleanup_item(item);
            return;
        }
        prepare_obj(obj_abs);
        std::vector<std::string> cmd = tool_command(*tools_.cl);
        cmd.push_back("/nologo");
        cmd.push_back("/c");
        cmd.insert(cmd.end(), normalized_flags_.begin(), normalized_flags_.end());
        if (show_includes_ || item_has_depfile(item)) cmd.push_back("/showIncludes");
        cmd.push_back("/Fo" + obj_abs);
        cmd.push_back(source);
        RunResult result;
        {
            MemorySlot slot(*this, 500);
            result = run_tool(cmd, *opts_.cl_timeout);
        }
        lock_forward_output(result, show_includes_);
        CoffCheck cc = coff_check(obj_abs);
        double elapsed = round3(perf_counter() - started);
        double cl_seconds = round3(result.seconds);
        if (result.rc == 0 && cc.ok) {
            const bool direct_ir_fallback = opts_.direct_ir && item->kind == "cpp";
            record.set("route", JsonValue::make_string(direct_ir_fallback
                                                           ? "cpu_steal_directir_fallback"
                                                           : "cpu_steal"));
            record.set("status", JsonValue::make_string("CPU_STEAL"));
            record.set("reason", JsonValue::make_string("work_steal"));
            if (direct_ir_fallback) {
                record.set("fallback_from", JsonValue::make_string("direct_ir"));
            }
            record.set("tu_bytes", JsonValue::make_int(item->tu_bytes));
            record.set("seconds",
                       make_seconds_json({{"total", JsonValue::make_number(elapsed)},
                                          {"gpu", JsonValue::make_number(gpu_total)},
                                          {"preprocess", JsonValue::make_number(round3(pre_s))},
                                          {"front", JsonValue::make_number(round3(front_s))},
                                          {"gpu2exe", JsonValue::make_number(round3(gpu_s))},
                                          {"cl", JsonValue::make_number(cl_seconds)}}));
            write_item_depfile(item, result.log);
            cache_store_item(item);
            append_record(state_file_, record);
            cleanup_item(item);
            return;
        }
        std::string cl_reason = result.timed_out ? "cl_timeout" : "cl_failed";
        if (result.rc == 0 && !cc.ok) cl_reason = "cl_bad_object";
        if (tools_.gpu2exe.has_value() && !item->steal_retry) {
            requeue_gpu_after_steal(item);
            return;
        }
        record.set("route", JsonValue::make_string("failed"));
        record.set("status", JsonValue::make_string("COMPILE_FAIL"));
        record.set("reason", JsonValue::make_string(cl_reason));
        record.set("tu_bytes", JsonValue::make_int(item->tu_bytes));
        record.set("cl_reason", JsonValue::make_string(cl_reason));
        record.set("seconds",
                   make_seconds_json({{"total", JsonValue::make_number(elapsed)},
                                      {"gpu", JsonValue::make_number(gpu_total)},
                                      {"preprocess", JsonValue::make_number(round3(pre_s))},
                                      {"front", JsonValue::make_number(round3(front_s))},
                                      {"gpu2exe", JsonValue::make_number(round3(gpu_s))},
                                      {"cl", JsonValue::make_number(cl_seconds)}}));
        append_record(state_file_, record);
        lock_print("gpu2exe-driver: " + item->tu_display + ": work-steal CPU compile failed (" +
                   cl_reason + ")");
        set_failure(result.rc ? result.rc : 1);
        cleanup_item(item);
    }

    void preprocess_front_task(std::shared_ptr<Item> item) {
        const std::string& kind = item->kind;
        const std::string& source = item->source;
        JsonValue& record = item->record;
        double started = item->started;
        std::string cached_reason = item->route_cache_reason;
        if (!cached_reason.empty()) {
            item->route_cache_hit = true;
            run_fallback_and_finalize(item, cached_reason, "", 0.0);
            return;
        }
        ensure_item_paths(item);
        item->started = started;
        std::string gpu_fail_reason;
        std::string gpu_fail_log;
        bool need_preprocess =
            kind == "cpp" ||
            (kind == "c" && (show_includes_ || cache_enabled_ || item_has_depfile(item)));
        if (item->preprocess_done) {
            gpu_fail_reason = item->pre_fail_reason;
            gpu_fail_log = item->pre_fail_log;
        } else if (need_preprocess) {
            if (!tools_.cl.has_value()) {
                gpu_fail_reason = "preprocess_cl_missing";
                gpu_fail_log = "cl.exe not found for preprocessing";
            } else {
                std::vector<std::string> cmd = tool_command(*tools_.cl);
                cmd.push_back("/nologo");
                cmd.push_back("/P");
                cmd.push_back("/Fi" + item->pre);
                cmd.insert(cmd.end(), normalized_flags_.begin(), normalized_flags_.end());
                if (show_includes_ || item_has_depfile(item)) cmd.push_back("/showIncludes");
                cmd.push_back(source);
                RunResult result;
                {
                    MemorySlot slot(*this, 300);
                    result = run_tool(cmd, *opts_.preprocess_timeout);
                }
                item->preprocess_seconds = result.seconds;
                bool pre_exists = file_exists(item->pre) && file_size(item->pre) > 0;
                if (result.timed_out) {
                    gpu_fail_reason = "preprocess_timeout";
                    gpu_fail_log = result.log;
                } else if (result.rc != 0 || !pre_exists) {
                    gpu_fail_reason = "preprocess_fail";
                    gpu_fail_log = result.log;
                } else {
                    item->pre_summary = result.log;
                }
            }
        }
        if (gpu_fail_reason.empty() && kind == "cpp" &&
            opts_.max_gpu_preprocessed_bytes > 0) {
            long long pre_bytes = file_size(item->pre);
            if (pre_bytes < 0) pre_bytes = 0;
            if (pre_bytes > opts_.max_gpu_preprocessed_bytes) {
                gpu_fail_reason = "preprocessed_too_large";
            }
        }
        if (gpu_fail_reason.empty() && kind == "c") {
            item->mode = "c";
            item->gpu_src = source;
            item->extra_flags = translate_gpu_c_flags(base_flags_);
            if (!tools_.gpu2exe.has_value()) {
                run_fallback_and_finalize(item, "gpu2exe_missing",
                                          toolchain_exe_name() + " not found",
                                          round3(item->preprocess_seconds));
                return;
            }
            submit_gpu(item);
            return;
        }
        if (gpu_fail_reason.empty() && kind == "cpp") {
            bool use_gpu_front = opts_.gpu_front && tools_.front_gpu.has_value();
            double pre_mb = 4.0;
            if (file_exists(item->pre)) {
                long long sz = file_size(item->pre);
                if (sz >= 0) pre_mb = std::max(0.1, static_cast<double>(sz) / (1024.0 * 1024.0));
            }
            long long reserve = std::max(300LL, static_cast<long long>(pre_mb * 110.0));
            if (!use_gpu_front && !tools_.front.has_value()) {
                gpu_fail_reason = "front_missing";
                gpu_fail_log = "front.cpu.exe not found";
            } else if (opts_.direct_ir) {
                const std::string& ir_front = use_gpu_front ? *tools_.front_gpu : *tools_.front;
                std::string pch_path = use_gpu_front ? std::string() : item->pch_path;
                bool used_pch = !pch_path.empty();
                std::vector<std::string> cmd =
                    front_ir_command(ir_front, use_gpu_front, item->bundle, item->pre, pch_path);
                RunResult result;
                {
                    MemorySlot slot(*this, reserve);
                    result = run_front_tool(ir_front, use_gpu_front, cmd, *opts_.front_timeout);
                }
                item->front_seconds += result.seconds;
                bool bundle_ok = file_exists(item->bundle) && file_size(item->bundle) > 0;
                if (!pch_path.empty() && (result.timed_out || result.rc != 0 || !bundle_ok)) {
                    used_pch = false;
                    std::string pch_reason =
                        classify_front_failure(result, item->bundle, true);
                    record.set("pch_fallback", JsonValue::make_string(pch_reason));
                    remove_file(item->bundle);
                    if (is_memory_pressure_reason(pch_reason)) {
                        wait_for_memory_headroom(reserve, "pch_retry");
                    }
                    cmd = front_ir_command(ir_front, use_gpu_front, item->bundle, item->pre, "");
                    {
                        MemorySlot slot(*this, reserve);
                        result = run_front_tool(ir_front, use_gpu_front, cmd, *opts_.front_timeout);
                    }
                    item->front_seconds += result.seconds;
                    bundle_ok = file_exists(item->bundle) && file_size(item->bundle) > 0;
                }
                if (used_pch && !(result.timed_out || result.rc != 0 || !bundle_ok)) {
                    item->has_pch_used_key = true;
                    item->pch_used = true;
                }
                if (result.timed_out || result.rc != 0 || !bundle_ok) {
                    std::string reason = classify_front_failure(result, item->bundle, true);
                    if (use_gpu_front) {
                        record.set("front_fallback", JsonValue::make_string(reason));
                        run_cpu_c_front_worker(item, reason, result.log);
                        return;
                    }
                    gpu_fail_reason = reason;
                    gpu_fail_log = result.log;
                } else if (!tools_.gpu2exe.has_value()) {
                    gpu_fail_reason = "gpu2exe_missing";
                    gpu_fail_log = toolchain_exe_name() + " not found";
                } else {
                    item->mode = "from_ir";
                    item->gpu_src = source;
                    item->extra_flags.clear();
                    item->batchable = false;
                    item->used_gpu_front = use_gpu_front;
                    if (use_gpu_front) item->route_hint = "gpu_direct_ir";
                    submit_gpu(item);
                    return;
                }
            } else if (use_gpu_front) {
                std::vector<std::string> cmd =
                    front_c_command(*tools_.front_gpu, true, item->pre, item->c, "");
                RunResult result;
                {
                    MemorySlot slot(*this, reserve);
                    result = run_gpu_tool(*tools_.front_gpu, cmd, *opts_.front_timeout,
                                          opts_.guard, root_);
                }
                item->front_seconds = result.seconds;
                bool c_ok = file_exists(item->c) && file_size(item->c) > 0;
                if (result.timed_out || result.rc != 0 || !c_ok) {
                    std::string reason = classify_front_failure(result, item->c, false);
                    record.set("front_fallback", JsonValue::make_string(reason));
                    run_cpu_c_front_worker(item, reason, result.log);
                    return;
                }
                if (opts_.max_gpu_c_bytes > 0 && file_size(item->c) > opts_.max_gpu_c_bytes) {
                    gpu_fail_reason = "front_c_too_large";
                } else if (!tools_.gpu2exe.has_value()) {
                    gpu_fail_reason = "gpu2exe_missing";
                    gpu_fail_log = toolchain_exe_name() + " not found";
                } else {
                    item->mode = "cpp";
                    item->gpu_src = item->c;
                    item->extra_flags.clear();
                    item->route_hint = "gpu_cpp";
                    item->used_gpu_front = true;
                    long long c_size = file_size(item->c);
                    if (c_size < 0) c_size = 0;
                    item->batchable = c_size <= 65536;
                    submit_gpu(item);
                    return;
                }
            } else {
                std::string pch_path = item->pch_path;
                bool used_pch = !pch_path.empty();
                std::vector<std::string> cmd =
                    front_c_command(*tools_.front, false, item->pre, item->c, pch_path);
                RunResult result;
                {
                    MemorySlot slot(*this, reserve);
                    result = run_front_cpu_tool(*tools_.front, cmd, *opts_.front_timeout, "front");
                }
                item->front_seconds += result.seconds;
                bool c_ok = file_exists(item->c) && file_size(item->c) > 0;
                if (!pch_path.empty() && (result.timed_out || result.rc != 0 || !c_ok)) {
                    used_pch = false;
                    std::string pch_reason =
                        classify_front_failure(result, item->c, false);
                    record.set("pch_fallback", JsonValue::make_string(pch_reason));
                    remove_file(item->c);
                    if (is_memory_pressure_reason(pch_reason)) {
                        wait_for_memory_headroom(reserve, "pch_retry");
                    }
                    cmd = front_c_command(*tools_.front, false, item->pre, item->c, "");
                    {
                        MemorySlot slot(*this, reserve);
                        result = run_front_cpu_tool(*tools_.front, cmd, *opts_.front_timeout, "front");
                    }
                    item->front_seconds += result.seconds;
                    c_ok = file_exists(item->c) && file_size(item->c) > 0;
                }
                if (used_pch && !(result.timed_out || result.rc != 0 || !c_ok)) {
                    item->has_pch_used_key = true;
                    item->pch_used = true;
                }
                if (result.timed_out || result.rc != 0 || !c_ok) {
                    gpu_fail_reason = classify_front_failure(result, item->c, false);
                    gpu_fail_log = result.log;
                } else if (opts_.max_gpu_c_bytes > 0 &&
                           file_size(item->c) > opts_.max_gpu_c_bytes) {
                    gpu_fail_reason = "front_c_too_large";
                } else if (!tools_.gpu2exe.has_value()) {
                    gpu_fail_reason = "gpu2exe_missing";
                    gpu_fail_log = toolchain_exe_name() + " not found";
                } else {
                    item->mode = "cpp";
                    item->gpu_src = item->c;
                    item->extra_flags.clear();
                    long long c_size = file_size(item->c);
                    if (c_size < 0) c_size = 0;
                    item->batchable = c_size <= 65536;
                    submit_gpu(item);
                    return;
                }
            }
        }
        run_fallback_and_finalize(item, gpu_fail_reason, gpu_fail_log, 0.0);
    }

    std::set<size_t> match_failed_items(const std::vector<std::shared_ptr<Item>>& items,
                                        const std::string& log) {
        std::set<size_t> matched;
        const char* prefixes[] = {"gpu2exe: error: ", "gpu2exe: error:", "gpu2exe: "};
        for (const std::string& raw_line : split_lines(log)) {
            std::string ln = lower_ascii(replace_all(raw_line, "\\", "/"));
            std::string rest;
            for (const char* prefix : prefixes) {
                size_t pos = ln.find(prefix);
                if (pos != std::string::npos) {
                    rest = lstrip_chars(ln.substr(pos + std::string(prefix).size()),
                                        " \t\r\n\f\v");
                    break;
                }
            }
            if (rest.empty()) continue;
            if (!rest.empty() && rest[0] == '"') rest = rest.substr(1);
            for (size_t i = 0; i < items.size(); ++i) {
                std::string norm_cand = lower_ascii(replace_all(items[i]->gpu_src, "\\", "/"));
                std::string abs_cand =
                    lower_ascii(replace_all(absolute_path(items[i]->gpu_src), "\\", "/"));
                bool hit = false;
                for (const std::string& cand : {norm_cand, abs_cand}) {
                    if (cand.empty()) continue;
                    for (const char* delim : {":", "(", "\""}) {
                        if (starts_with(rest, cand + delim)) {
                            hit = true;
                            break;
                        }
                    }
                    if (hit) break;
                }
                if (hit) {
                    matched.insert(i);
                    break;
                }
            }
        }
        return matched;
    }

    struct BatchCallResult {
        std::string dir;
        std::vector<std::string> outpaths;
        RunResult result;
    };

    BatchCallResult run_batch_call(const std::vector<std::shared_ptr<Item>>& items) {
        BatchCallResult out;
        int seq = seq_;
        seq_ += 1;
        char bdir[32];
        std::snprintf(bdir, sizeof(bdir), "b%04d", seq);
        out.dir = join_path(ensure_batch_root(), bdir);
        create_dirs(out.dir);
        batch_dirs_.push_back(out.dir);
        std::map<std::string, int> counts;
        for (const auto& it : items) counts[driver_gpu_stem(it->gpu_src)] += 1;
        for (size_t i = 0; i < items.size(); ++i) {
            std::string stem = driver_gpu_stem(items[i]->gpu_src);
            std::string fname;
            if (counts[stem] > 1) {
                char pref[32];
                std::snprintf(pref, sizeof(pref), "%04zu_", i);
                fname = std::string(pref) + stem + ".o";
            } else {
                fname = stem + ".o";
            }
            out.outpaths.push_back(join_path(out.dir, fname));
        }
        std::vector<std::string> cmd = tool_command(*tools_.gpu2exe);
        cmd.push_back("-c");
        cmd.push_back("--outdir");
        cmd.push_back(out.dir);
        for (const auto& it : items) cmd.push_back(it->gpu_src);
        for (const std::string& flag : items[0]->extra_flags) cmd.push_back(flag);
        double batch_start = perf_counter();
        {
            MemorySlot slot(*this, kGpuWorkReserveMb);
            out.result = run_gpu_tool(*tools_.gpu2exe, cmd, *opts_.gpu_timeout, opts_.guard,
                                      root_);
        }
        profile_log("gpu_batch items=" + std::to_string(items.size()) +
                    " seconds=" + fmt_seconds(perf_counter() - batch_start) +
                    " rc=" + std::to_string(out.result.rc));
        return out;
    }

    void fail_gpu_item_submit(std::shared_ptr<Item> item, const std::string& reason,
                              const std::string& log, double gpu2exe_seconds) {
        submit_cpu([this, item, reason, log, gpu2exe_seconds]() {
            run_fallback_and_finalize(item, reason, log, gpu2exe_seconds);
        });
        finish_gpu_only(item);
    }

    void success_gpu_item(std::shared_ptr<Item> item, const std::string& out_path,
                          double gpu2exe_seconds) {
        finalize_gpu_success(item, out_path, gpu2exe_seconds);
        finish_gpu_only(item);
    }

    void process_batch_group(std::vector<std::shared_ptr<Item>> items) {
        if (items.size() > 1) {
            std::vector<std::shared_ptr<Item>> batchable;
            std::vector<std::shared_ptr<Item>> single;
            for (const auto& it : items) {
                if (it->batchable) batchable.push_back(it);
                else single.push_back(it);
            }
            if (!single.empty()) {
                for (const auto& it : single) process_batch_group({it});
                if (!batchable.empty()) process_batch_group(batchable);
                return;
            }
        }
        std::vector<std::shared_ptr<Item>> remaining = items;
        while (!remaining.empty()) {
            if (remaining.size() > static_cast<size_t>(batch_limit_)) {
                for (size_t start = 0; start < remaining.size();
                     start += static_cast<size_t>(batch_limit_)) {
                    size_t end = std::min(remaining.size(),
                                          start + static_cast<size_t>(batch_limit_));
                    process_batch_group(std::vector<std::shared_ptr<Item>>(
                        remaining.begin() + static_cast<std::ptrdiff_t>(start),
                        remaining.begin() + static_cast<std::ptrdiff_t>(end)));
                }
                return;
            }
            BatchCallResult call = run_batch_call(remaining);
            double gpu_s = round3(call.result.seconds);
            if (call.result.rc == 0 && !call.result.timed_out) {
                for (size_t i = 0; i < remaining.size(); ++i) {
                    auto& it = remaining[i];
                    if (it->gpu_done) continue;
                    CoffCheck cc = coff_check(call.outpaths[i]);
                    if (cc.ok) {
                        success_gpu_item(it, call.outpaths[i], gpu_s);
                    } else {
                        fail_gpu_item_submit(it, cc.reason.empty() ? "gpu2exe_failed" : cc.reason,
                                             call.result.log, gpu_s);
                    }
                }
                remove_tree(call.dir);
                return;
            }
            if (call.result.timed_out) {
                for (const auto& it : remaining) {
                    fail_gpu_item_submit(it, "gpu2exe_timeout", call.result.log, gpu_s);
                }
                remove_tree(call.dir);
                return;
            }
            std::set<size_t> matched = match_failed_items(remaining, call.result.log);
            auto verdict = classify_gpu_failure(call.result, "");
            std::string batch_reason = verdict.first.empty() ? "gpu2exe_failed" : verdict.first;
            std::string batch_log = verdict.second.empty() ? call.result.log : verdict.second;
            if (!matched.empty()) {
                for (size_t i : matched) {
                    fail_gpu_item_submit(remaining[i], batch_reason, batch_log, gpu_s);
                }
                std::vector<std::shared_ptr<Item>> kept;
                for (size_t i = 0; i < remaining.size(); ++i) {
                    if (matched.find(i) == matched.end()) kept.push_back(remaining[i]);
                }
                remove_tree(call.dir);
                remaining = std::move(kept);
                continue;
            }
            if (remaining.size() == 1) {
                fail_gpu_item_submit(remaining[0], batch_reason, batch_log, gpu_s);
                remove_tree(call.dir);
                return;
            }
            remove_tree(call.dir);
            size_t mid = remaining.size() / 2;
            process_batch_group(std::vector<std::shared_ptr<Item>>(
                remaining.begin(), remaining.begin() + static_cast<std::ptrdiff_t>(mid)));
            process_batch_group(std::vector<std::shared_ptr<Item>>(
                remaining.begin() + static_cast<std::ptrdiff_t>(mid), remaining.end()));
            return;
        }
    }

    void fail_from_ir_batch_item(std::shared_ptr<Item> item, const std::string& reason_in,
                                 const std::string& log, double gpu_s) {
        std::string reason = reason_in.empty() ? "gpu2exe_failed" : reason_in;
        if (item->used_gpu_front && !item->cpu_c_tried) {
            item->cpu_c_tried = true;
            item->record.set("front_fallback", JsonValue::make_string(reason));
            item->gpu2exe_seconds += gpu_s;
            submit_cpu([this, item, reason, log]() {
                run_cpu_c_front_worker(item, reason, log);
            });
            finish_gpu_only(item);
        } else {
            fail_gpu_item_submit(item, reason, log, gpu_s);
        }
    }

    void process_from_ir_batch(std::vector<std::shared_ptr<Item>> items) {
        if (items.empty()) return;
        if (items.size() < 2 || from_ir_batch_max_ <= 1 ||
            !from_ir_batch_paths_safe_local(items)) {
            for (const auto& it : items) {
                if (!it->gpu_done) process_from_ir_item(it);
            }
            return;
        }
        char idir[32];
        std::snprintf(idir, sizeof(idir), "ir%04d", seq_);
        seq_ += 1;
        std::string dir = join_path(ensure_batch_root(), idir);
        create_dirs(dir);
        std::string manifest = join_path(dir, "from_ir_list.tsv");
        std::string status_path = join_path(dir, "from_ir_status.tsv");
        std::string manifest_text = "GXIRLIST1\n";
        for (size_t i = 0; i < items.size(); ++i) {
            manifest_text += std::to_string(i);
            manifest_text.push_back('\t');
            manifest_text += items[i]->gpu_obj;
            manifest_text.push_back('\t');
            manifest_text += items[i]->bundle;
            manifest_text.push_back('\n');
        }
        if (!write_file_bytes(manifest, manifest_text)) {
            remove_tree(dir);
            for (const auto& it : items) {
                if (!it->gpu_done) process_from_ir_item(it);
            }
            return;
        }
        std::vector<std::string> cmd = tool_command(*tools_.gpu2exe);
        cmd.push_back("-c");
        cmd.push_back("--from-ir-list");
        cmd.push_back(manifest);
        cmd.push_back("--from-ir-status");
        cmd.push_back(status_path);
        RunResult result;
        {
            MemorySlot slot(*this, kGpuWorkReserveMb);
            result = run_gpu_tool(*tools_.gpu2exe, cmd, *opts_.gpu_timeout, opts_.guard,
                                  root_);
        }
        double whole_s = round3(result.seconds);
        std::map<size_t, FromIrStatusEntry> statuses =
            parse_from_ir_status_file(status_path, items.size());
        if (statuses.empty() && !result.timed_out && result.rc != 0) {
            remove_tree(dir);
            for (const auto& it : items) {
                if (!it->gpu_done) process_from_ir_item(it);
            }
            return;
        }
        try {
            for (size_t i = 0; i < items.size(); ++i) {
                auto& it = items[i];
                if (it->gpu_done) continue;
                auto found = statuses.find(i);
                if (found != statuses.end()) {
                    const FromIrStatusEntry& st = found->second;
                    double gpu_s = st.has_elapsed
                                       ? round3(static_cast<double>(st.elapsed_ms) / 1000.0)
                                       : whole_s;
                    if (st.kind == "ok") {
                        CoffCheck cc = coff_check(it->gpu_obj);
                        if (cc.ok) {
                            success_gpu_item(it, it->gpu_obj, gpu_s);
                        } else {
                            fail_from_ir_batch_item(
                                it, cc.reason.empty() ? "gpu2exe_failed" : cc.reason,
                                result.log, gpu_s);
                        }
                    } else {
                        std::string message = unescape_from_ir_status_local(st.payload);
                        RunResult fake;
                        fake.rc = 1;
                        fake.log = message;
                        auto verdict = classify_gpu_failure(fake, it->gpu_obj);
                        std::string reason =
                            verdict.first.empty() ? "gpu2exe_failed" : verdict.first;
                        std::string log =
                            verdict.second.empty() ? message : verdict.second;
                        fail_from_ir_batch_item(it, reason, log, gpu_s);
                    }
                } else {
                    if (result.timed_out) {
                        fail_from_ir_batch_item(it, "gpu2exe_timeout", result.log,
                                                whole_s);
                    } else if (result.rc != 0) {
                        auto verdict = classify_gpu_failure(result, it->gpu_obj);
                        std::string reason =
                            verdict.first.empty() ? "gpu2exe_failed" : verdict.first;
                        fail_from_ir_batch_item(it, reason, verdict.second, whole_s);
                    } else {
                        fail_from_ir_batch_item(it, "gpu2exe_failed", result.log, whole_s);
                    }
                }
            }
        } catch (...) {
            remove_tree(dir);
            throw;
        }
        remove_tree(dir);
    }

    void process_from_ir_item(std::shared_ptr<Item> item) {
        std::vector<std::string> cmd = tool_command(*tools_.gpu2exe);
        cmd.push_back("-c");
        cmd.push_back("--from-ir");
        cmd.push_back(item->bundle);
        cmd.push_back("-o");
        cmd.push_back(item->gpu_obj);
        RunResult result;
        {
            MemorySlot slot(*this, kGpuWorkReserveMb);
            result = run_gpu_tool(*tools_.gpu2exe, cmd, *opts_.gpu_timeout, opts_.guard,
                                  root_);
        }
        double gpu_s = round3(result.seconds);
        auto verdict = classify_gpu_failure(result, item->gpu_obj);
        if (!verdict.first.empty()) {
            if (item->used_gpu_front && !item->cpu_c_tried) {
                item->cpu_c_tried = true;
                item->record.set("front_fallback", JsonValue::make_string(verdict.first));
                item->gpu2exe_seconds += gpu_s;
                std::string reason = verdict.first;
                std::string log = verdict.second;
                submit_cpu([this, item, reason, log]() {
                    run_cpu_c_front_worker(item, reason, log);
                });
                finish_gpu_only(item);
            } else {
                fail_gpu_item_submit(item, verdict.first, verdict.second, gpu_s);
            }
        } else {
            success_gpu_item(item, item->gpu_obj, gpu_s);
        }
    }

    void dispatch_gpu_items(std::vector<std::shared_ptr<Item>> items) {
        std::vector<std::shared_ptr<Item>> from_ir_items;
        std::vector<std::pair<std::vector<std::string>, std::vector<std::shared_ptr<Item>>>>
            batch_groups;
        for (const auto& it : items) {
            if (it->mode == "from_ir") {
                from_ir_items.push_back(it);
            } else {
                const std::vector<std::string>& key = it->extra_flags;
                bool found = false;
                for (auto& group : batch_groups) {
                    if (group.first == key) {
                        group.second.push_back(it);
                        found = true;
                        break;
                    }
                }
                if (!found) {
                    batch_groups.push_back({key, {it}});
                }
            }
        }
        std::vector<std::vector<std::shared_ptr<Item>>> from_ir_chunks;
        if (!from_ir_items.empty()) {
            if (from_ir_items.size() >= 2 && from_ir_batch_max_ > 1) {
                size_t max_batch = static_cast<size_t>(from_ir_batch_max_);
                for (size_t start = 0; start < from_ir_items.size(); start += max_batch) {
                    size_t end = std::min(from_ir_items.size(), start + max_batch);
                    from_ir_chunks.emplace_back(
                        from_ir_items.begin() + static_cast<std::ptrdiff_t>(start),
                        from_ir_items.begin() + static_cast<std::ptrdiff_t>(end));
                }
            } else {
                for (const auto& it : from_ir_items) {
                    from_ir_chunks.push_back({it});
                }
            }
        }
        for (auto& chunk : from_ir_chunks) {
            try {
                if (chunk.size() >= 2) {
                    process_from_ir_batch(chunk);
                } else {
                    process_from_ir_item(chunk[0]);
                }
            } catch (const std::exception& exc) {
                lock_print(std::string("gpu2exe-driver: internal error: ") + exc.what());
                for (const auto& it : chunk) {
                    if (!it->gpu_done) fail_gpu_item_submit(it, "gpu2exe_failed", "", 0.0);
                }
            } catch (...) {
                lock_print("gpu2exe-driver: internal error: unknown exception");
                for (const auto& it : chunk) {
                    if (!it->gpu_done) fail_gpu_item_submit(it, "gpu2exe_failed", "", 0.0);
                }
            }
        }
        for (auto& group : batch_groups) {
            try {
                process_batch_group(group.second);
            } catch (const std::exception& exc) {
                lock_print(std::string("gpu2exe-driver: internal error: ") + exc.what());
                for (const auto& it : group.second) {
                    if (!it->gpu_done) fail_gpu_item_submit(it, "gpu2exe_failed", "", 0.0);
                }
            } catch (...) {
                lock_print("gpu2exe-driver: internal error: unknown exception");
                for (const auto& it : group.second) {
                    if (!it->gpu_done) fail_gpu_item_submit(it, "gpu2exe_failed", "", 0.0);
                }
            }
        }
    }

    void wait_for_from_ir_batch_locked(std::unique_lock<std::mutex>& lock) {
        if (from_ir_batch_wait_ms_ <= 0 || from_ir_batch_max_ <= 1) return;
        auto deadline = std::chrono::steady_clock::now() +
                        std::chrono::milliseconds(from_ir_batch_wait_ms_);
        while (!stop_) {
            size_t ir_count = 0;
            for (const auto& it : gpu_queue_) {
                if (it->mode == "from_ir") ++ir_count;
            }
            if (ir_count == 0 || ir_count >= static_cast<size_t>(from_ir_batch_max_)) return;
            if (cpu_ <= 0) return;
            auto now = std::chrono::steady_clock::now();
            if (now >= deadline) return;
            cond_cv_.wait_for(lock, deadline - now);
        }
    }

    void gpu_worker_loop() {
        while (true) {
            std::vector<std::shared_ptr<Item>> items;
            {
                std::unique_lock<std::mutex> lock(cond_mu_);
                while (gpu_queue_.empty() && !stop_) cond_cv_.wait(lock);
                if (gpu_queue_.empty() && stop_) return;
                wait_for_from_ir_batch_locked(lock);
                items.assign(gpu_queue_.begin(), gpu_queue_.end());
                gpu_queue_.clear();
            }
            dispatch_gpu_items(items);
        }
    }

    std::vector<std::shared_ptr<Item>> claim_gpu_chunk(bool prefer_nonsteal) {
        std::vector<std::shared_ptr<Item>> chunk;
        if (gpu_queue_.empty()) return chunk;
        std::vector<std::shared_ptr<Item>> eligible;
        if (prefer_nonsteal) {
            for (const auto& it : gpu_queue_) {
                if (!it->stealable) eligible.push_back(it);
            }
        }
        if (eligible.empty()) eligible.assign(gpu_queue_.begin(), gpu_queue_.end());
        const auto& seed = eligible[0];
        if (seed->mode == "from_ir") {
            chunk.push_back(seed);
            if (from_ir_batch_max_ > 1) {
                for (const auto& it : eligible) {
                    if (it.get() == seed.get() || it->mode != "from_ir") continue;
                    chunk.push_back(it);
                    if (static_cast<int>(chunk.size()) >= from_ir_batch_max_) break;
                }
            }
        } else if (!seed->batchable) {
            chunk.push_back(seed);
        } else {
            const std::vector<std::string>& flags = seed->extra_flags;
            for (const auto& it : eligible) {
                if (it->mode == "from_ir" || !it->batchable) continue;
                if (it->extra_flags != flags) continue;
                chunk.push_back(it);
                if (static_cast<int>(chunk.size()) >= batch_limit_) break;
            }
        }
        std::set<Item*> chunk_ids;
        for (const auto& it : chunk) chunk_ids.insert(it.get());
        std::deque<std::shared_ptr<Item>> kept;
        for (const auto& it : gpu_queue_) {
            if (chunk_ids.find(it.get()) == chunk_ids.end()) kept.push_back(it);
        }
        gpu_queue_ = std::move(kept);
        return chunk;
    }

    void gpu_worker_loop_steal() {
        while (true) {
            std::vector<std::shared_ptr<Item>> chunk;
            {
                std::unique_lock<std::mutex> lock(cond_mu_);
                while (gpu_queue_.empty() && !stop_) cond_cv_.wait(lock);
                if (gpu_queue_.empty() && stop_) return;
                bool all_stealable = true;
                for (const auto& it : gpu_queue_) {
                    if (!is_steal_ready(it->stealable, it->direct_ir_steal, front_cpu_)) {
                        all_stealable = false;
                        break;
                    }
                }
                if (tools_.cl.has_value() && steal_thread_running_ && all_stealable) {
                    double deadline = perf_counter() + 0.5;
                    while (!gpu_queue_.empty() && !stop_ && cpu_ < jobs_ &&
                           perf_counter() < deadline) {
                        bool still_all = true;
                        for (const auto& it : gpu_queue_) {
                            if (!is_steal_ready(it->stealable, it->direct_ir_steal, front_cpu_)) {
                                still_all = false;
                                break;
                            }
                        }
                        if (!still_all) break;
                        cond_cv_.wait_for(lock, std::chrono::milliseconds(50));
                    }
                }
                if (gpu_queue_.empty()) {
                    if (stop_) return;
                    continue;
                }
                wait_for_from_ir_batch_locked(lock);
                chunk = claim_gpu_chunk(true);
            }
            if (chunk.empty()) continue;
            dispatch_gpu_items(chunk);
        }
    }

    void steal_worker_loop() {
        while (true) {
            std::shared_ptr<Item> item;
            {
                std::unique_lock<std::mutex> lock(cond_mu_);
                while (true) {
                    if (stop_) return;
                    if (cpu_ < jobs_ && !gpu_queue_.empty()) {
                        int best_idx = -1;
                        long long best_bytes = 0;
                        for (size_t i = 0; i < gpu_queue_.size(); ++i) {
                            if (!is_steal_ready(gpu_queue_[i]->stealable,
                                                gpu_queue_[i]->direct_ir_steal, front_cpu_)) {
                                continue;
                            }
                            long long bytes = gpu_queue_[i]->tu_bytes;
                            if (best_idx < 0 || bytes > best_bytes) {
                                best_idx = static_cast<int>(i);
                                best_bytes = bytes;
                            }
                        }
                        if (best_idx >= 0) {
                            item = gpu_queue_[static_cast<size_t>(best_idx)];
                            gpu_queue_.erase(gpu_queue_.begin() + best_idx);
                            gpu_ -= 1;
                            cpu_ += 1;
                            cond_cv_.notify_all();
                            break;
                        }
                    }
                    cond_cv_.wait_for(lock, std::chrono::milliseconds(50));
                }
            }
            auto wrapped = make_cpu_wrapper([this, item]() { compile_steal_task(item); }, false);
            try {
                pool_->submit(wrapped);
            } catch (...) {
                lock_print("gpu2exe-driver: internal error: cannot submit work-steal task");
                {
                    std::lock_guard<std::mutex> lock(cond_mu_);
                    cpu_ -= 1;
                    gpu_ += 1;
                    item->stealable = false;
                    item->direct_ir_steal = false;
                    gpu_queue_.push_back(item);
                    cond_cv_.notify_all();
                }
            }
        }
    }

    std::string format_skip_list(const std::vector<std::pair<size_t, uint64_t>>& matches) {
        std::string out = "[";
        for (size_t i = 0; i < matches.size(); ++i) {
            if (i > 0) out += ", ";
            out += std::to_string(matches[i].second);
        }
        out += "]";
        return out;
    }

    void log_pch_skip(const std::string& reason) {
        if (pch_verbose_) {
            std::fprintf(stderr, "gpu2exe-driver: PCH skipped: %s\n", reason.c_str());
            std::fflush(stderr);
        }
    }

    void setup_pch() {
        if (!opts_.pch) return;
        if (opts_.gpu_front) {
            log_pch_skip("--gpu-front does not support PCH (prefix=0 bytes)");
            return;
        }
        if (!tools_.front.has_value()) {
            log_pch_skip("frontend path unavailable (prefix=0 bytes)");
            return;
        }
        std::vector<std::shared_ptr<Item>> candidates;
        for (const auto& it : items_) {
            if (!it->cached_hit && it->kind == "cpp" && !is_cpu_o2(it->source, opts_.cpu_o2)) {
                candidates.push_back(it);
            }
        }
        if (candidates.size() < 2) {
            log_pch_skip("fewer than 2 eligible C++ TUs (" + std::to_string(candidates.size()) +
                         ") (prefix=0 bytes)");
            return;
        }
        auto pch_preprocess_task = [this](std::shared_ptr<Item> item) {
            ensure_item_paths(item);
            item->preprocess_done = true;
            item->pre_fail_reason = "";
            item->pre_fail_log = "";
            if (!tools_.cl.has_value()) {
                item->pre_fail_reason = "preprocess_cl_missing";
                item->pre_fail_log = "cl.exe not found for preprocessing";
                return;
            }
            std::vector<std::string> cmd = tool_command(*tools_.cl);
            cmd.push_back("/nologo");
            cmd.push_back("/P");
            cmd.push_back("/Fi" + item->pre);
            cmd.insert(cmd.end(), normalized_flags_.begin(), normalized_flags_.end());
            if (show_includes_ || item_has_depfile(item)) cmd.push_back("/showIncludes");
            cmd.push_back(item->source);
            RunResult result;
            {
                MemorySlot slot(*this, 300);
                result = run_tool(cmd, *opts_.preprocess_timeout);
            }
            item->preprocess_seconds = result.seconds;
            bool pre_exists = file_exists(item->pre) && file_size(item->pre) > 0;
            if (result.timed_out) {
                item->pre_fail_reason = "preprocess_timeout";
                item->pre_fail_log = result.log;
            } else if (result.rc != 0 || !pre_exists) {
                item->pre_fail_reason = "preprocess_fail";
                item->pre_fail_log = result.log;
            } else {
                item->pre_summary = result.log;
            }
        };
        profile_log("pch_prepass_start candidates=" + std::to_string(candidates.size()));
        std::vector<std::future<void>> futs;
        for (const auto& it : candidates) {
            futs.push_back(pool_->submit([this, it, &pch_preprocess_task]() {
                pch_preprocess_task(it);
            }));
        }
        for (auto& fut : futs) {
            try {
                fut.get();
            } catch (...) {
            }
        }
        std::vector<std::shared_ptr<Item>> good;
        for (const auto& it : candidates) {
            if (it->pre_fail_reason.empty() && safe_file_size(it->pre) > 0) good.push_back(it);
        }
        if (opts_.max_gpu_preprocessed_bytes > 0) {
            std::vector<std::shared_ptr<Item>> filtered;
            for (const auto& it : good) {
                if (safe_file_size(it->pre) <= opts_.max_gpu_preprocessed_bytes) {
                    filtered.push_back(it);
                }
            }
            good = std::move(filtered);
        }
        profile_log("pch_prepass_done good=" + std::to_string(good.size()));
        if (good.size() < 2) {
            log_pch_skip("only " + std::to_string(good.size()) + " of " +
                         std::to_string(candidates.size()) +
                         " preprocessed candidate(s) remain eligible (prefix=0 bytes)");
            return;
        }
        std::vector<std::string> good_paths;
        for (const auto& it : good) good_paths.push_back(it->pre);
        std::vector<PchPlan> plans = pch_plan_groups(good_paths);
        if (plans.empty()) {
            log_pch_skip("preprocessed TUs share no meaningful prefix (prefix=0 bytes)");
            return;
        }

        auto pch_group_eligible = [&](const PchPlan& plan) {
            std::vector<std::pair<size_t, uint64_t>> out;
            for (size_t k = 0; k < plan.idxs.size() && k < plan.offsets.size(); ++k) {
                size_t idx = plan.idxs[k];
                uint64_t skip = plan.offsets[k];
                auto data = read_prefix_bytes(good[idx]->pre, plan.prefix.size(), skip);
                if (!data || *data != plan.prefix) continue;
                if (!pch_prelude_is_inert(good[idx]->pre, skip)) continue;
                out.emplace_back(idx, skip);
            }
            return out;
        };

        struct PchAttempt {
            std::string path;
            PchMeta meta;
            std::vector<std::string> messages;
        };
        struct PchRequest {
            size_t plan_idx = 0;
            long long reserve_mb = 0;
        };

        // Stage up to PCH_MAX_GROUPS plans optimistically in deterministic order.
        std::set<size_t> optimistic;
        for (size_t i = 0; i < good.size(); ++i) optimistic.insert(i);
        std::map<size_t, std::vector<std::pair<size_t, uint64_t>>> eligible_by_plan;
        std::vector<PchRequest> requests;
        for (size_t plan_idx = 0; plan_idx < plans.size(); ++plan_idx) {
            if (optimistic.size() < 2 || requests.size() >= kPchMaxGroups) break;
            const PchPlan& plan = plans[plan_idx];
            auto eligible = pch_group_eligible(plan);
            std::vector<std::pair<size_t, uint64_t>> matches;
            for (const auto& m : eligible) {
                if (optimistic.find(m.first) != optimistic.end()) matches.push_back(m);
            }
            if (matches.size() < 2) continue;
            eligible_by_plan[plan_idx] = eligible;
            requests.push_back({plan_idx, pch_emit_reserve_mb(plan.prefix)});
            for (const auto& m : matches) optimistic.erase(m.first);
        }

        profile_log("pch_stage_done plans=" + std::to_string(plans.size()) +
                    " requests=" + std::to_string(requests.size()));
        // Emit staged snapshots concurrently with a local worker pool (bounded by jobs,
        // 4 workers, and the memory budget); replay below stays deterministic.
        std::map<size_t, PchAttempt> attempts;
        std::optional<std::string> front_fp;
        if (!requests.empty()) {
            pch_tmp_root_ = make_temp_dir("gpu2exe_pch_", tmp_root_);
            if (pch_tmp_root_.empty()) log_pch_skip("cannot create temporary PCH directory");
        }
        if (!requests.empty() && !pch_tmp_root_.empty()) {
            front_fp = pch_front_fingerprint(*tools_.front);
            int emit_workers = static_cast<int>(
                std::min({static_cast<size_t>(jobs_), kPchEmitMaxParallel, requests.size()}));
            long long emit_cap_mem = -1;
            long long headroom_cap = -1;
            if (mem_budget_ >= 0) {
                long long cap = std::max(1LL, mem_budget_ / kPchEmitMemUnitMb);
                long long safe_cap =
                    std::max(1LL, (mem_budget_ - kMemBudgetCushionMb) / 1024);
                emit_cap_mem = std::min(cap, safe_cap);
                emit_workers = static_cast<int>(
                    std::min<long long>(emit_workers, emit_cap_mem));
                long long headroom_mb =
                    mem_override_mb_ > 0 ? mem_override_mb_ : avail_start_mb_;
                if (headroom_mb >= 0 && headroom_mb < kPchEmitLowHeadroomMb) {
                    emit_workers = std::min(emit_workers, kPchEmitLowHeadroomLimit);
                    headroom_cap = kPchEmitLowHeadroomLimit;
                }
            }
            emit_workers = std::max(1, emit_workers);
            profile_log("pch_emit_start workers=" + std::to_string(emit_workers) +
                        " requests=" + std::to_string(requests.size()) +
                        " mem_budget_mb=" + std::to_string(mem_budget_) +
                        " avail_mb=" + std::to_string(avail_start_mb_) +
                        " cap_mem=" + std::to_string(emit_cap_mem) +
                        " headroom_cap=" + std::to_string(headroom_cap));
            auto emit_one = [&](const PchRequest& request) {
                PchAttempt attempt;
                double emit_start = perf_counter();
                try {
                    MemorySlot slot(*this, request.reserve_mb);
                    PchBuildOutcome outcome = pch_emitter_->emit(
                        plans[request.plan_idx].prefix, *tools_.front, opts_, pch_tmp_root_,
                        pch_verbose_, attempt.meta, *front_fp, attempt.messages);
                    if (outcome.ok) attempt.path = outcome.path;
                } catch (...) {
                    attempt.path.clear();
                }
                profile_log("pch_emit plan=" + std::to_string(request.plan_idx) +
                            " seconds=" + fmt_seconds(perf_counter() - emit_start) +
                            " ok=" + (attempt.path.empty() ? "0" : "1"));
                return attempt;
            };
            try {
                if (emit_workers <= 1) {
                    for (const auto& request : requests) {
                        attempts[request.plan_idx] = emit_one(request);
                    }
                } else {
                    ThreadPool emit_pool(emit_workers);
                    std::vector<std::optional<PchAttempt>> results(requests.size());
                    std::vector<bool> submitted(requests.size(), false);
                    std::vector<std::future<void>> futs;
                    for (size_t i = 0; i < requests.size(); ++i) {
                        try {
                            futs.push_back(emit_pool.submit([&emit_one, &requests, &results, i]() {
                                results[i] = emit_one(requests[i]);
                            }));
                            submitted[i] = true;
                        } catch (...) {
                            // Leave this request missing for serial replay below.
                        }
                    }
                    for (auto& fut : futs) {
                        try {
                            fut.get();
                        } catch (...) {
                        }
                    }
                    for (size_t i = 0; i < requests.size(); ++i) {
                        if (!submitted[i]) continue;
                        if (results[i].has_value()) {
                            attempts[requests[i].plan_idx] = *results[i];
                        } else {
                            attempts[requests[i].plan_idx] = PchAttempt();
                        }
                    }
                    emit_pool.shutdown();
                }
            } catch (...) {
                // Executor construction/teardown failure: missing requests replay serially.
            }
        }
        profile_log("pch_emit_phase_done attempts=" + std::to_string(attempts.size()));

        auto log_snapshot_unavailable = [&](const PchPlan& plan) {
            log_pch_skip("snapshot unavailable (common=" + std::to_string(plan.common) +
                         " bytes, prefix=" + std::to_string(plan.prefix.size()) + " bytes)");
        };

        // Deterministic replay in original plan order.
        std::set<size_t> remaining;
        for (size_t i = 0; i < good.size(); ++i) remaining.insert(i);
        size_t groups_used = 0;
        for (size_t plan_idx = 0; plan_idx < plans.size(); ++plan_idx) {
            if (remaining.size() < 2 || groups_used >= kPchMaxGroups) break;
            const PchPlan& plan = plans[plan_idx];
            auto eligible_it = eligible_by_plan.find(plan_idx);
            if (eligible_it == eligible_by_plan.end()) {
                eligible_it = eligible_by_plan.emplace(plan_idx, pch_group_eligible(plan)).first;
            }
            std::vector<std::pair<size_t, uint64_t>> matches;
            for (const auto& m : eligible_it->second) {
                if (remaining.find(m.first) != remaining.end()) matches.push_back(m);
            }
            if (matches.size() < 2) continue;
            auto attempt_it = attempts.find(plan_idx);
            if (attempt_it == attempts.end()) {
                if (pch_tmp_root_.empty()) {
                    log_snapshot_unavailable(plan);
                    continue;
                }
                if (!front_fp.has_value()) front_fp = pch_front_fingerprint(*tools_.front);
                PchAttempt attempt;
                try {
                    MemorySlot slot(*this, pch_emit_reserve_mb(plan.prefix));
                    PchBuildOutcome outcome = pch_emitter_->emit(
                        plan.prefix, *tools_.front, opts_, pch_tmp_root_, pch_verbose_,
                        attempt.meta, *front_fp, attempt.messages);
                    if (outcome.ok) attempt.path = outcome.path;
                } catch (...) {
                    attempt.path.clear();
                }
                attempt_it = attempts.emplace(plan_idx, std::move(attempt)).first;
            }
            const PchAttempt& result = attempt_it->second;
            for (const std::string& message : result.messages) {
                std::fprintf(stderr, "%s\n", message.c_str());
                std::fflush(stderr);
            }
            if (result.path.empty()) {
                log_snapshot_unavailable(plan);
                continue;
            }
            const PchMeta& meta = result.meta;
            if (plan.anchor.has_value() && !plan.anchor->empty() && pch_verbose_) {
                std::fprintf(stderr, "gpu2exe-driver: PCH anchor %s (skip offsets %s)\n",
                             plan.anchor->c_str(), format_skip_list(matches).c_str());
            }
            for (const auto& match : matches) {
                auto& it = good[match.first];
                it->pch_path = result.path;
                it->has_pch_path = true;
                it->pch_prefix_len = static_cast<long long>(plan.prefix.size());
                it->pch_cache_hit = meta.cache_hit;
                it->pch_digest = meta.digest;
                it->pch_anchor = plan.anchor;
                it->pch_skip_len = static_cast<long long>(match.second);
                remaining.erase(match.first);
            }
            groups_used += 1;
            if (pch_verbose_) {
                std::fprintf(stderr,
                             "gpu2exe-driver: PCH ready %s for %zu/%zu TUs (group %zu, common=%llu bytes, prefix=%zu bytes)\n",
                             result.path.c_str(), matches.size(), good.size(), groups_used,
                             static_cast<unsigned long long>(plan.common), plan.prefix.size());
            }
        }
        profile_log("pch_replay_done groups=" + std::to_string(groups_used));
        if (groups_used == 0) {
            log_pch_skip("no PCH snapshot could be built (prefix=0 bytes)");
        }
    }

    void cleanup() {
        {
            std::lock_guard<std::mutex> lock(cond_mu_);
            stop_ = true;
            cond_cv_.notify_all();
        }
        if (gpu_thread_.joinable()) gpu_thread_.join();
        if (steal_thread_.joinable()) steal_thread_.join();
        steal_thread_running_ = false;
        if (pool_) {
            pool_->shutdown();
            pool_.reset();
        }
        for (const std::string& d : batch_dirs_) remove_tree(d);
        batch_dirs_.clear();
        if (!batch_root_.empty()) remove_tree(batch_root_);
        if (!pch_tmp_root_.empty()) remove_tree(pch_tmp_root_);
    }

    std::vector<BatchTarget> targets_;
    ClInfo cl_info_;
    Options opts_;
    Tools tools_;
    std::string root_;
    ObjCacheHook* cache_ = nullptr;
    std::unique_ptr<NegativeRouteCache> route_cache_;
    CachedPchEmitter default_pch_emitter_;
    PchEmitter* pch_emitter_ = nullptr;

    int jobs_ = 1;
    int batch_limit_ = 64;
    int from_ir_batch_max_ = 8;
    int from_ir_batch_wait_ms_ = 0;
    std::string state_file_;
    std::string tmp_root_;
    std::string batch_root_;
    std::vector<std::string> normalized_flags_;
    std::vector<std::string> base_flags_;
    bool show_includes_ = false;
    bool cache_enabled_ = false;

    std::mutex cond_mu_;
    std::condition_variable cond_cv_;
    int cpu_ = 0;
    int front_cpu_ = 0;
    int gpu_ = 0;
    bool stop_ = false;
    std::deque<std::shared_ptr<Item>> gpu_queue_;
    std::mutex print_mu_;
    std::atomic<int> overall_rc_{0};
    int seq_ = 0;
    std::vector<std::string> batch_dirs_;
    std::mutex mem_mu_;
    std::condition_variable mem_cv_;
    long long mem_reserved_ = 0;
    long long mem_budget_ = -1;
    long long mem_override_mb_ = -1;
    long long avail_start_mb_ = -1;
    long long mem_peak_reserved_ = 0;
    long long mem_acquires_ = 0;
    long long mem_waits_ = 0;
    long long mem_timeouts_ = 0;
    long long mem_backoffs_ = 0;
    long long mem_backoff_timeouts_ = 0;

    std::unique_ptr<ThreadPool> pool_;
    std::thread gpu_thread_;
    std::thread steal_thread_;
    std::atomic<bool> steal_thread_running_{false};
    std::vector<std::shared_ptr<Item>> items_;
    std::string pch_tmp_root_;
    bool pch_verbose_ = false;
    bool profile_enabled_ = false;
    double profile_start_ = 0.0;
};

}  // namespace

int compile_many_parallel(const std::vector<std::string>& sources, const ClInfo& cl_info,
                          const Options& opts, const Tools& tools, const std::string& root,
                          ObjCacheHook* cache, PchEmitter* pch_emitter) {
    std::vector<BatchTarget> targets;
    targets.reserve(sources.size());
    for (const std::string& source : sources) {
        targets.push_back(BatchTarget{
            source, output_path_for(source, cl_info.out_spec, sources.size())});
    }
    return compile_many_targets(targets, cl_info, opts, tools, root, cache, pch_emitter);
}

int compile_many_targets(const std::vector<BatchTarget>& targets, const ClInfo& cl_info,
                         const Options& opts, const Tools& tools, const std::string& root,
                         ObjCacheHook* cache, PchEmitter* pch_emitter) {
    ParallelCompiler compiler(targets, cl_info, opts, tools, root, cache, pch_emitter);
    return compiler.run();
}

}  // namespace drv
