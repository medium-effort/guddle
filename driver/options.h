#pragma once

#include <optional>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

namespace drv {

class DriverError : public std::runtime_error {
public:
    explicit DriverError(const std::string& message) : std::runtime_error(message) {}
};

struct BatchTarget {
    std::string source;
    std::string obj;
    std::optional<std::string> depfile;
};

struct Options {
    bool fallback = true;
    bool direct_ir = false;
    bool gpu_front = false;
    std::vector<std::string> cpu_o2;
    bool cpu_o2_no_default = false;
    std::optional<std::string> front;
    std::optional<std::string> front_gpu;
    std::optional<std::string> gpu2exe;
    std::optional<std::string> cl;
    std::optional<std::string> state_file;
    std::optional<std::string> batch_manifest;
    std::optional<std::string> depfile;
    std::optional<std::string> work_dir;
    std::optional<std::string> obj_cache_dir;
    std::optional<double> timeout;
    std::optional<double> preprocess_timeout;
    std::optional<double> front_timeout;
    std::optional<double> gpu_timeout;
    std::optional<double> cl_timeout;
    bool keep_temp = false;
    bool verbose = false;
    bool normalize_abi = true;
    bool summary = false;
    bool reset_summary = false;
    bool help = false;
    bool guard = true;
    int jobs = 1;
    int gpu_batch_size = 64;
    int from_ir_batch_max = 8;
    int from_ir_batch_wait_ms = 0;
    long long max_gpu_c_bytes = 0;
    long long max_gpu_preprocessed_bytes = 0;
    bool work_steal = false;
    long long steal_min_bytes = 65536;
    bool pch = false;
    // Warm per-TU object cache (Agent 03 perf/warm-tu-cache). Parsed here; wired
    // through ObjCacheHook after rebase.
    bool obj_cache = true;
    std::optional<double> obj_cache_limit_mb;
    std::optional<double> obj_cache_limit_bytes;
    std::vector<std::string> clear_env_prefixes;
    std::vector<std::pair<std::string, std::string>> set_env;
};

struct ClInfo {
    std::vector<std::string> sources;
    std::vector<std::string> flags;
    std::optional<std::string> out_spec;
    bool show_includes = false;
    bool is_compile = false;
    bool force_cpp = false;
    bool force_c = false;
};

std::vector<std::string> parse_name_list(const std::string& value);
std::pair<std::string, std::string> parse_env_assignment(const std::string& raw);
void apply_env_overrides(const std::vector<std::string>& clear_prefixes,
                         const std::vector<std::pair<std::string, std::string>>& set_env);
void collect_env_override_args(const std::vector<std::string>& argv,
                               std::vector<std::string>& clear_prefixes,
                               std::vector<std::pair<std::string, std::string>>& set_env);
std::vector<std::string> expand_response_files(const std::vector<std::string>& args);
std::vector<BatchTarget> load_batch_manifest(const std::string& path);
std::pair<Options, std::vector<std::string>> parse_driver_args(
    const std::vector<std::string>& argv);
ClInfo parse_cl_args(const std::vector<std::string>& args);
std::vector<std::string> normalize_cl_flags(const std::vector<std::string>& flags,
                                            bool normalize_abi);
std::vector<std::string> force_o2(const std::vector<std::string>& flags);
std::vector<std::string> translate_gpu_c_flags(const std::vector<std::string>& flags);

std::string source_kind(const std::string& source, const ClInfo& cl_info);
std::string output_path_for(const std::string& source, const std::optional<std::string>& out_spec,
                            size_t source_count);
bool is_cpu_o2(const std::string& source, const std::vector<std::string>& entries);
std::string display_tu(const std::string& source);
std::string resolve_state_file(const Options& opts);

std::string python_repr_string(const std::string& value);

}  // namespace drv
