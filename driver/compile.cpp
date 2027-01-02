#include "compile.h"

#include <algorithm>
#include <cctype>
#include <cstdio>
#include <filesystem>
#include <optional>
#include <system_error>

#include "coff.h"
#include "depfile.h"
#include "route_cache.h"
#include "util.h"

namespace drv {

namespace fs = std::filesystem;

static bool contains_any(const std::string& low,
                         std::initializer_list<const char*> needles) {
    for (const char* needle : needles) {
        if (low.find(needle) != std::string::npos) return true;
    }
    return false;
}

static bool has_source_line_reference(const std::string& log) {
    static const char* exts[] = {".i", ".h", ".hpp", ".cuh", ".cpp", ".xutility",
                                 ".memory", ".type_traits"};
    for (const char* ext : exts) {
        std::string needle = std::string(ext) + ":";
        size_t pos = 0;
        while ((pos = log.find(needle, pos)) != std::string::npos) {
            size_t after = pos + needle.size();
            if (after < log.size() && std::isdigit(static_cast<unsigned char>(log[after]))) {
                return true;
            }
            pos = after;
        }
    }
    return false;
}

std::string classify_front_failure(const RunResult& result, const std::string& output_path,
                                   bool direct_ir) {
    (void)output_path;
    const std::string& log = result.log;
    std::string low = lower_ascii(log);
    if (result.timed_out) return "front_timeout";
    if (low.find("pch:") != std::string::npos) return "front_pch_error";
    if (result.rc == 9 && low.find("out of memory") != std::string::npos) return "front_oom";
    if (result.rc == static_cast<int>(0xC0000409u) ||
        result.rc == static_cast<int>(0xC0000005u)) {
        return "front_crash";
    }
    if (result.rc == 0) {
        if (direct_ir) {
            return low.find("ir-bundle:") != std::string::npos ? "front_ir_gap"
                                                               : "empty_c_output";
        }
        return "empty_c_output";
    }
    if (direct_ir || low.find("ir-bundle:") != std::string::npos) return "front_ir_gap";
    if (contains_any(low, {"unsupported", "not supported", "not understood"})) {
        return "front_unsupported";
    }
    if (has_source_line_reference(log) || contains_any(low, {"expected", "error", "near `",
                                                              "this is not", "is not a",
                                                              "no function fits", "no matching"})) {
        return "front_parse_error";
    }
    return "front_error_other";
}

static bool gpu_vram_budget_error(const std::string& low) {
    return contains_any(low, {"vram budget", "vram limit", "out of vram", "vram exhausted",
                              "vram is exhausted", "vram exceeded", "exceeds vram",
                              "insufficient vram", "not enough vram", "vram allocation",
                              "gpu memory budget", "gpu memory limit", "out of gpu memory"});
}

static bool gpu_limit_error(const std::string& low) {
    if (contains_any(low, {"nested too deeply", "function too large", "too many ",
                           "table full", "table is full", "out of memory for generated code",
                           "not enough room", "source too large after preprocessing"})) {
        return true;
    }
    return low.find("table ") != std::string::npos &&
           low.find(" is full") != std::string::npos;
}

static bool gpu_oom_error(const std::string& low) {
    return contains_any(low, {"out of memory", "not enough memory", "cudaerrormemoryallocation",
                              "memory allocation failed"});
}

std::pair<std::string, std::string> classify_gpu_failure(const RunResult& result,
                                                         const std::string& object_path) {
    if (result.timed_out) return {"gpu2exe_timeout", ""};
    if (result.rc != 0) {
        const std::string& log = result.log;
        std::string low = lower_ascii(log);
        if (low.find("does not support sse/avx") != std::string::npos ||
            low.find("sse/avx") != std::string::npos) {
            return {"gpu2exe_unsupported_simd", log};
        }
        if (low.find("assembler messages") != std::string::npos) {
            return {"gpu2exe_assembler_error", log};
        }
        if (gpu_vram_budget_error(low)) return {"gpu2exe_vram_budget", log};
        if (gpu_limit_error(low)) return {"gpu2exe_limit", log};
        if (gpu_oom_error(low)) return {"gpu2exe_oom", log};
        if (low.find("unresolved external symbol") != std::string::npos) {
            return {"gpu2exe_unresolved_symbol", log};
        }
        if (contains_any(low, {"not supported", "unsupported", "not understood"})) {
            return {"gpu2exe_unsupported", log};
        }
        return {"gpu2exe_failed", log};
    }
    CoffCheck cc = coff_check(object_path);
    if (cc.ok) return {"", ""};
    return {cc.reason, result.log};
}

static JsonValue make_seconds(std::initializer_list<std::pair<const char*, JsonValue>> items) {
    JsonValue seconds = JsonValue::make_object();
    for (const auto& kv : items) seconds.set(kv.first, kv.second);
    return seconds;
}

static void append_show_includes_lines(const std::vector<std::string>& notes) {
    for (const std::string& line : notes) {
        std::fwrite(line.data(), 1, line.size(), stdout);
        std::fputc('\n', stdout);
        std::fflush(stdout);
    }
}

struct TempDirCleanup {
    std::string dir;
    bool keep = false;
    ~TempDirCleanup() {
        if (dir.empty()) return;
        if (keep) {
            std::string message = "gpu2exe-driver: kept temp dir " + dir + "\n";
            std::fwrite(message.data(), 1, message.size(), stderr);
            std::fflush(stderr);
        } else {
            remove_tree(dir);
        }
    }
};

CompileOutcome compile_tu(const std::string& source, const std::string& obj,
                          const std::string& kind, const ClInfo& cl_info, const Options& opts,
                          const Tools& tools, const std::string& root,
                          ObjCacheHook* cache) {
    double total_start = perf_counter();
    std::string tu_display = display_tu(source);
    std::string obj_abs = absolute_path(obj);
    std::string obj_display = display_tu(obj);
    std::string key = normcase_path(obj_abs);
    std::vector<std::string> base_flags = cl_info.flags;
    bool show_includes = cl_info.show_includes;
    const auto& cl_path = tools.cl;
    const auto& gpu_path = tools.gpu2exe;
    const auto& front_path = tools.front;
    const auto& front_gpu_path = tools.front_gpu;
    std::vector<std::string> normalized_flags =
        normalize_cl_flags(base_flags, opts.normalize_abi);
    std::string state_file = resolve_state_file(opts);
    bool cache_enabled = cache != nullptr && cache->enabled();
    bool depfile_requested = opts.depfile.has_value() && !opts.depfile->empty();
    auto write_depfile_from_source = [&](const std::vector<std::string>& explicit_deps,
                                         bool have_explicit_deps,
                                         const std::string& pre_candidate,
                                         const std::string& extra_log) -> bool {
        if (!depfile_requested) return true;
        std::vector<std::string> deps;
        if (have_explicit_deps) {
            deps = explicit_deps;
        } else {
            std::string pre = (!pre_candidate.empty() && file_exists(pre_candidate))
                                  ? pre_candidate
                                  : std::string();
            deps = collect_dep_paths(pre, source, extra_log, normalized_flags);
        }
        if (!write_depfile(*opts.depfile, obj, source, deps)) {
            std::fprintf(stderr, "gpu2exe-driver: cannot write depfile %s for %s\n",
                         opts.depfile->c_str(), tu_display.c_str());
            std::fflush(stderr);
            return false;
        }
        return true;
    };

    std::string obj_parent = dirname(obj_abs);
    if (!obj_parent.empty()) create_dirs(obj_parent);
    remove_file(obj_abs);

    JsonValue record = JsonValue::make_object();
    record.set("key", JsonValue::make_string(key));
    record.set("tu", JsonValue::make_string(tu_display));
    record.set("kind", JsonValue::make_string(kind));
    record.set("obj", JsonValue::make_string(obj_display));
    record.set("cache_hit", JsonValue::make_bool(false));
    record.set("ts", JsonValue::make_number(round3(unix_time())));

    if (cache_enabled) {
        ObjCacheHit hit =
            cache->lookup_restore(source, kind, obj_abs, normalized_flags, show_includes);
        if (hit.hit) {
            double elapsed = round3(perf_counter() - total_start);
            record.set("route", JsonValue::make_string("cached_obj"));
            record.set("status", JsonValue::make_string("CACHE_HIT"));
            record.set("reason", JsonValue::make_string("object_cache"));
            record.set("cache_hit", JsonValue::make_bool(true));
            record.set("seconds",
                       make_seconds({{"total", JsonValue::make_number(elapsed)},
                                     {"gpu", JsonValue::make_number(0.0)},
                                     {"preprocess", JsonValue::make_number(0.0)},
                                     {"front", JsonValue::make_number(0.0)},
                                     {"gpu2exe", JsonValue::make_number(0.0)},
                                     {"cl", JsonValue::make_number(0.0)}}));
            if (show_includes) append_show_includes_lines(hit.include_notes);
            if (!write_depfile_from_source(hit.deps, true, "", "")) {
                remove_file(obj_abs);
                return {false, "gpu2exe-driver: cannot write depfile", 1};
            }
            append_record(state_file, record);
            return {true, "", 0};
        }
    }

    std::optional<NegativeRouteCache> route_cache;
    auto ensure_route_cache = [&]() -> NegativeRouteCache& {
        if (!route_cache) {
            route_cache.emplace(opts, tools, normalized_flags, show_includes,
                                cache != nullptr ? cache->binary_hash_cache() : nullptr);
        }
        return *route_cache;
    };

    // CPU_O2_TUS route: straight to cl /O2, skipping the GPU path.
    if (is_cpu_o2(source, opts.cpu_o2)) {
        if (!cl_path.has_value()) {
            std::string message =
                "gpu2exe-driver: cl.exe not found for CPU_O2_TUS " + tu_display;
            std::fprintf(stderr, "%s\n", message.c_str());
            record.set("route", JsonValue::make_string("failed"));
            record.set("status", JsonValue::make_string("COMPILE_FAIL"));
            record.set("reason", JsonValue::make_string("cl_missing"));
            record.set("seconds",
                       make_seconds({{"total", JsonValue::make_number(
                                                   round3(perf_counter() - total_start))}}));
            append_record(state_file, record);
            return {false, message, 1};
        }
        std::vector<std::string> flags = force_o2(normalized_flags);
        std::vector<std::string> cmd = tool_command(*cl_path);
        cmd.push_back("/nologo");
        cmd.push_back("/c");
        cmd.insert(cmd.end(), flags.begin(), flags.end());
        if (show_includes || depfile_requested) cmd.push_back("/showIncludes");
        cmd.push_back("/Fo" + obj_abs);
        cmd.push_back(source);

        std::string o2_tmp_dir;
        std::string o2_pre_path;
        std::string o2_pre_summary;
        if (cache_enabled || depfile_requested) {
            std::string tmp_root = opts.work_dir.has_value() ? *opts.work_dir : temp_dir();
            create_dirs(tmp_root);
            o2_tmp_dir = make_temp_dir("gpu2exe_driver_", tmp_root);
            if (!o2_tmp_dir.empty()) {
                o2_pre_path = join_path(o2_tmp_dir, "tu.i");
                std::vector<std::string> pre_cmd = tool_command(*cl_path);
                pre_cmd.push_back("/nologo");
                pre_cmd.push_back("/P");
                pre_cmd.push_back("/Fi" + o2_pre_path);
                pre_cmd.insert(pre_cmd.end(), normalized_flags.begin(), normalized_flags.end());
                if (show_includes || depfile_requested) pre_cmd.push_back("/showIncludes");
                pre_cmd.push_back(source);
                RunResult pre = run_tool(pre_cmd, *opts.preprocess_timeout);
                if (pre.rc == 0 && file_exists(o2_pre_path) && file_size(o2_pre_path) > 0) {
                    o2_pre_summary = pre.log;
                }
            }
        }

        RunResult result = run_tool(cmd, *opts.cl_timeout);
        forward_cl_output(result, show_includes);
        CoffCheck cc = coff_check(obj_abs);
        double elapsed = round3(perf_counter() - total_start);
        double cl_seconds = round3(result.seconds);
        if (result.rc == 0 && cc.ok) {
            record.set("route", JsonValue::make_string("cpu_o2"));
            record.set("status", JsonValue::make_string("CPU_O2"));
            record.set("reason", JsonValue::make_string("cpu_o2_list"));
            record.set("seconds",
                       make_seconds({{"total", JsonValue::make_number(elapsed)},
                                     {"cl", JsonValue::make_number(cl_seconds)}}));
            if (!write_depfile_from_source({}, false, o2_pre_path,
                                           o2_pre_summary + "\n" + result.log)) {
                if (!o2_tmp_dir.empty()) remove_tree(o2_tmp_dir);
                remove_file(obj_abs);
                return {false, "gpu2exe-driver: cannot write depfile", 1};
            }
            if (cache_enabled && !o2_tmp_dir.empty()) {
                cache->store(source, kind, obj_abs, o2_pre_path, o2_pre_summary, "",
                             normalized_flags, show_includes);
            }
            if (!o2_tmp_dir.empty()) remove_tree(o2_tmp_dir);
            append_record(state_file, record);
            return {true, "", 0};
        }
        std::string reason = result.timed_out ? "cl_timeout" : "cl_failed";
        if (result.rc == 0 && !cc.ok) reason = "cl_bad_object";
        record.set("route", JsonValue::make_string("failed"));
        record.set("status", JsonValue::make_string("COMPILE_FAIL"));
        record.set("reason", JsonValue::make_string(reason));
        record.set("seconds",
                   make_seconds({{"total", JsonValue::make_number(elapsed)},
                                 {"cl", JsonValue::make_number(cl_seconds)}}));
        if (!o2_tmp_dir.empty()) remove_tree(o2_tmp_dir);
        append_record(state_file, record);
        std::string message = "gpu2exe-driver: " + tu_display +
                              ": CPU_O2 compile failed (" + reason + ")";
        std::fprintf(stderr, "%s\n", message.c_str());
        int rc = result.rc ? result.rc : 1;
        return {false, message, rc};
    }

    // GPU path.
    std::string tmp_root = opts.work_dir.has_value() ? *opts.work_dir : temp_dir();
    std::string tmp_dir = make_temp_dir("gpu2exe_driver_", tmp_root);
    TempDirCleanup tmp_cleanup{tmp_dir, opts.keep_temp};
    std::string pre_path = join_path(tmp_dir, "tu.i");
    std::string c_path = join_path(tmp_dir, "tu.c");
    std::string bundle_path = join_path(tmp_dir, "tu.gxir");
    std::string gpu_obj = join_path(tmp_dir, "tu.gpu.obj");

    std::string gpu_fail_reason;
    std::string gpu_fail_log;
    double preprocess_seconds = 0.0;
    double front_seconds = 0.0;
    double gpu2exe_seconds = 0.0;
    std::string pre_summary;
    if (opts.fallback && cl_path.has_value()) {
        std::string cached_reason = ensure_route_cache().lookup(source, kind);
        if (!cached_reason.empty()) {
            gpu_fail_reason = cached_reason;
            record.set("route_cache_hit", JsonValue::make_bool(true));
        }
    }

    bool need_preprocess =
        kind == "cpp" ||
        (kind == "c" && (show_includes || cache_enabled || depfile_requested));
    if (gpu_fail_reason.empty() && need_preprocess) {
        if (!cl_path.has_value()) {
            gpu_fail_reason = "preprocess_cl_missing";
            gpu_fail_log = "cl.exe not found for preprocessing";
        } else {
            std::vector<std::string> cmd = tool_command(*cl_path);
            cmd.push_back("/nologo");
            cmd.push_back("/P");
            cmd.push_back("/Fi" + pre_path);
            cmd.insert(cmd.end(), normalized_flags.begin(), normalized_flags.end());
            if (show_includes || depfile_requested) cmd.push_back("/showIncludes");
            cmd.push_back(source);
            RunResult result = run_tool(cmd, *opts.preprocess_timeout);
            preprocess_seconds = result.seconds;
            bool pre_exists = file_exists(pre_path) && file_size(pre_path) > 0;
            if (result.timed_out) {
                gpu_fail_reason = "preprocess_timeout";
                gpu_fail_log = result.log;
            } else if (result.rc != 0 || !pre_exists) {
                gpu_fail_reason = "preprocess_fail";
                gpu_fail_log = result.log;
            } else {
                pre_summary = result.log;
            }
        }
    }

    if (gpu_fail_reason.empty() && kind == "cpp" &&
        opts.max_gpu_preprocessed_bytes > 0) {
        long long pre_bytes = file_size(pre_path);
        if (pre_bytes < 0) pre_bytes = 0;
        if (pre_bytes > opts.max_gpu_preprocessed_bytes) {
            gpu_fail_reason = "preprocessed_too_large";
        }
    }

    std::string route_override;

    if (gpu_fail_reason.empty() && kind == "c") {
        if (!gpu_path.has_value()) {
            gpu_fail_reason = "gpu2exe_missing";
            gpu_fail_log = toolchain_exe_name() + " not found";
        } else {
            std::vector<std::string> cmd = tool_command(*gpu_path);
            cmd.push_back("-c");
            cmd.push_back(source);
            cmd.push_back("-o");
            cmd.push_back(gpu_obj);
            auto extra = translate_gpu_c_flags(base_flags);
            cmd.insert(cmd.end(), extra.begin(), extra.end());
            RunResult result = run_gpu_tool(*gpu_path, cmd, *opts.gpu_timeout, opts.guard, root);
            gpu2exe_seconds = result.seconds;
            auto verdict = classify_gpu_failure(result, gpu_obj);
            if (!verdict.first.empty()) {
                gpu_fail_reason = verdict.first;
                gpu_fail_log = verdict.second;
            }
        }
    } else if (gpu_fail_reason.empty() && kind == "cpp") {
        bool use_gpu_front = opts.gpu_front && front_gpu_path.has_value();

        auto run_cpu_c_front = [&](const std::string& fallback_reason,
                                   const std::string& fallback_log) -> bool {
            if (!front_path.has_value()) {
                gpu_fail_reason = fallback_reason;
                gpu_fail_log = fallback_log.empty() ? "front.cpu.exe not found" : fallback_log;
                return false;
            }
            std::vector<std::string> cmd = tool_command(*front_path);
            cmd.push_back("--cpu");
            cmd.push_back("--all");
            cmd.push_back("--export-all");
            cmd.push_back(pre_path);
            cmd.push_back(c_path);
            RunResult r = run_front_cpu_tool(*front_path, cmd, *opts.front_timeout, "front");
            front_seconds += r.seconds;
            bool c_ok = file_exists(c_path) && file_size(c_path) > 0;
            if (r.timed_out || r.rc != 0 || !c_ok) {
                gpu_fail_reason = classify_front_failure(r, c_path, false);
                gpu_fail_log = r.log;
                return false;
            }
            if (opts.max_gpu_c_bytes && file_size(c_path) > opts.max_gpu_c_bytes) {
                gpu_fail_reason = "front_c_too_large";
                gpu_fail_log = "";
                return false;
            }
            if (!gpu_path.has_value()) {
                gpu_fail_reason = "gpu2exe_missing";
                gpu_fail_log = toolchain_exe_name() + " not found";
                return false;
            }
            std::vector<std::string> gcmd = tool_command(*gpu_path);
            gcmd.push_back("-c");
            gcmd.push_back(c_path);
            gcmd.push_back("-o");
            gcmd.push_back(gpu_obj);
            RunResult g = run_gpu_tool(*gpu_path, gcmd, *opts.gpu_timeout, opts.guard, root);
            gpu2exe_seconds += g.seconds;
            auto verdict = classify_gpu_failure(g, gpu_obj);
            if (!verdict.first.empty()) {
                gpu_fail_reason = verdict.first;
                gpu_fail_log = verdict.second;
                return false;
            }
            gpu_fail_reason.clear();
            gpu_fail_log.clear();
            route_override = "gpu_cpp";
            return true;
        };

        if (!use_gpu_front && !front_path.has_value()) {
            gpu_fail_reason = "front_missing";
            gpu_fail_log = "front.cpu.exe not found";
        } else if (opts.direct_ir) {
            const std::string& ir_front = use_gpu_front ? *front_gpu_path : *front_path;
            std::vector<std::string> cmd = tool_command(ir_front);
            if (!use_gpu_front) cmd.push_back("--cpu");
            cmd.push_back("--export-all");
            cmd.push_back("--ir-bundle");
            cmd.push_back(bundle_path);
            cmd.push_back(pre_path);
            RunResult result =
                use_gpu_front ? run_gpu_tool(ir_front, cmd, *opts.front_timeout, opts.guard, root)
                              : run_front_cpu_tool(ir_front, cmd, *opts.front_timeout, "front");
            front_seconds += result.seconds;
            bool bundle_ok = file_exists(bundle_path) && file_size(bundle_path) > 0;
            if (result.timed_out || result.rc != 0 || !bundle_ok) {
                std::string reason = classify_front_failure(result, bundle_path, true);
                if (use_gpu_front) {
                    record.set("front_fallback", JsonValue::make_string(reason));
                    run_cpu_c_front(reason, result.log);
                } else {
                    gpu_fail_reason = reason;
                    gpu_fail_log = result.log;
                }
            } else if (!gpu_path.has_value()) {
                gpu_fail_reason = "gpu2exe_missing";
                gpu_fail_log = toolchain_exe_name() + " not found";
            } else {
                std::vector<std::string> gcmd = tool_command(*gpu_path);
                gcmd.push_back("-c");
                gcmd.push_back("--from-ir");
                gcmd.push_back(bundle_path);
                gcmd.push_back("-o");
                gcmd.push_back(gpu_obj);
                RunResult g =
                    run_gpu_tool(*gpu_path, gcmd, *opts.gpu_timeout, opts.guard, root);
                gpu2exe_seconds += g.seconds;
                auto verdict = classify_gpu_failure(g, gpu_obj);
                if (!verdict.first.empty()) {
                    if (use_gpu_front) {
                        record.set("front_fallback", JsonValue::make_string(verdict.first));
                        run_cpu_c_front(verdict.first, verdict.second);
                    } else {
                        gpu_fail_reason = verdict.first;
                        gpu_fail_log = verdict.second;
                    }
                } else {
                    CoffCheck cc = coff_check(gpu_obj);
                    if (!cc.ok) {
                        std::string empty_reason = cc.reason.empty() ? "empty_object" : cc.reason;
                        if (use_gpu_front) {
                            record.set("front_fallback", JsonValue::make_string(empty_reason));
                            run_cpu_c_front(empty_reason, "");
                        } else {
                            gpu_fail_reason = empty_reason;
                        }
                    } else {
                        route_override = "gpu_direct_ir";
                    }
                }
            }
        } else if (use_gpu_front) {
            std::vector<std::string> cmd = tool_command(*front_gpu_path);
            cmd.push_back("--all");
            cmd.push_back("--export-all");
            cmd.push_back(pre_path);
            cmd.push_back(c_path);
            RunResult result =
                run_gpu_tool(*front_gpu_path, cmd, *opts.front_timeout, opts.guard, root);
            front_seconds += result.seconds;
            bool c_ok = file_exists(c_path) && file_size(c_path) > 0;
            if (result.timed_out || result.rc != 0 || !c_ok) {
                std::string reason = classify_front_failure(result, c_path, false);
                record.set("front_fallback", JsonValue::make_string(reason));
                run_cpu_c_front(reason, result.log);
            } else if (opts.max_gpu_c_bytes && file_size(c_path) > opts.max_gpu_c_bytes) {
                gpu_fail_reason = "front_c_too_large";
                gpu_fail_log = "";
            } else if (!gpu_path.has_value()) {
                gpu_fail_reason = "gpu2exe_missing";
                gpu_fail_log = toolchain_exe_name() + " not found";
            } else {
                std::vector<std::string> gcmd = tool_command(*gpu_path);
                gcmd.push_back("-c");
                gcmd.push_back(c_path);
                gcmd.push_back("-o");
                gcmd.push_back(gpu_obj);
                RunResult g =
                    run_gpu_tool(*gpu_path, gcmd, *opts.gpu_timeout, opts.guard, root);
                gpu2exe_seconds += g.seconds;
                auto verdict = classify_gpu_failure(g, gpu_obj);
                if (!verdict.first.empty()) {
                    record.set("front_fallback", JsonValue::make_string(verdict.first));
                    run_cpu_c_front(verdict.first, verdict.second);
                }
            }
        } else {
            std::vector<std::string> cmd = tool_command(*front_path);
            cmd.push_back("--cpu");
            cmd.push_back("--all");
            cmd.push_back("--export-all");
            cmd.push_back(pre_path);
            cmd.push_back(c_path);
            RunResult result = run_front_cpu_tool(*front_path, cmd, *opts.front_timeout, "front");
            front_seconds += result.seconds;
            bool c_ok = file_exists(c_path) && file_size(c_path) > 0;
            if (result.timed_out || result.rc != 0 || !c_ok) {
                gpu_fail_reason = classify_front_failure(result, c_path, false);
                gpu_fail_log = result.log;
            } else if (opts.max_gpu_c_bytes && file_size(c_path) > opts.max_gpu_c_bytes) {
                gpu_fail_reason = "front_c_too_large";
            } else if (!gpu_path.has_value()) {
                gpu_fail_reason = "gpu2exe_missing";
                gpu_fail_log = toolchain_exe_name() + " not found";
            } else {
                std::vector<std::string> gcmd = tool_command(*gpu_path);
                gcmd.push_back("-c");
                gcmd.push_back(c_path);
                gcmd.push_back("-o");
                gcmd.push_back(gpu_obj);
                RunResult g =
                    run_gpu_tool(*gpu_path, gcmd, *opts.gpu_timeout, opts.guard, root);
                gpu2exe_seconds += g.seconds;
                auto verdict = classify_gpu_failure(g, gpu_obj);
                if (!verdict.first.empty()) {
                    gpu_fail_reason = verdict.first;
                    gpu_fail_log = verdict.second;
                }
            }
        }
    }

    if (gpu_fail_reason.empty()) {
        CoffCheck cc = coff_check(gpu_obj);
        if (cc.ok) {
            std::error_code ec;
            fs::rename(upath(gpu_obj), upath(obj_abs), ec);
            if (ec) {
                std::error_code copy_ec;
                fs::copy_file(upath(gpu_obj), upath(obj_abs),
                              fs::copy_options::overwrite_existing, copy_ec);
            }
            if (show_includes) emit_show_includes(pre_summary);
            std::string route;
            if (kind == "c") route = "gpu_c";
            else if (!route_override.empty()) route = route_override;
            else if (opts.direct_ir) route = "gpu_direct_ir";
            else route = "gpu_cpp";
            double elapsed = round3(perf_counter() - total_start);
            double gpu_total =
                round3(preprocess_seconds + front_seconds + gpu2exe_seconds);
            record.set("route", JsonValue::make_string(route));
            record.set("status", JsonValue::make_string("GPU_PASS"));
            record.set("reason", JsonValue::make_string("pass"));
            record.set("seconds",
                       make_seconds({{"total", JsonValue::make_number(elapsed)},
                                     {"gpu", JsonValue::make_number(gpu_total)},
                                     {"preprocess", JsonValue::make_number(round3(preprocess_seconds))},
                                     {"front", JsonValue::make_number(round3(front_seconds))},
                                     {"gpu2exe", JsonValue::make_number(round3(gpu2exe_seconds))},
                                     {"cl", JsonValue::make_number(0.0)}}));
            if (!write_depfile_from_source({}, false, pre_path, pre_summary)) {
                remove_file(obj_abs);
                return {false, "gpu2exe-driver: cannot write depfile", 1};
            }
            if (cache_enabled) {
                cache->store(source, kind, obj_abs, pre_path, pre_summary, "", normalized_flags,
                             show_includes);
            }
            append_record(state_file, record);
            return {true, "", 0};
        }
        gpu_fail_reason = "empty_object";
    }

    // GPU path failed. Either fail loudly or fall back to cl /c.
    double gpu_total = round3(preprocess_seconds + front_seconds + gpu2exe_seconds);
    if (!gpu_fail_log.empty()) {
        record.set("gpu_fail_log", JsonValue::make_string(gpu_fail_log));
    }
    if (!opts.fallback) {
        if (!gpu_fail_log.empty()) {
            std::fwrite(gpu_fail_log.data(), 1, gpu_fail_log.size(), stderr);
            if (gpu_fail_log.back() != '\n') std::fputc('\n', stderr);
            std::fflush(stderr);
        }
        double elapsed = round3(perf_counter() - total_start);
        std::string reason = gpu_fail_reason.empty() ? "gpu2exe_failed" : gpu_fail_reason;
        record.set("route", JsonValue::make_string("failed"));
        record.set("status", JsonValue::make_string("COMPILE_FAIL"));
        record.set("reason", JsonValue::make_string(reason));
        record.set("seconds",
                   make_seconds({{"total", JsonValue::make_number(elapsed)},
                                 {"gpu", JsonValue::make_number(gpu_total)},
                                 {"preprocess", JsonValue::make_number(round3(preprocess_seconds))},
                                 {"front", JsonValue::make_number(round3(front_seconds))},
                                 {"gpu2exe", JsonValue::make_number(round3(gpu2exe_seconds))},
                                 {"cl", JsonValue::make_number(0.0)}}));
        append_record(state_file, record);
        std::string message = "gpu2exe-driver: " + tu_display + ": GPU compile failed (" +
                              reason + "); fallback disabled";
        std::fprintf(stderr, "%s\n", message.c_str());
        return {false, message, 1};
    }

    std::string fail_reason = gpu_fail_reason.empty() ? "gpu2exe_failed" : gpu_fail_reason;
    if (!cl_path.has_value()) {
        std::string message = "gpu2exe-driver: " + tu_display + ": GPU path failed (" +
                              fail_reason + ") and cl.exe was not found for fallback";
        std::fprintf(stderr, "%s\n", message.c_str());
        double elapsed = round3(perf_counter() - total_start);
        record.set("route", JsonValue::make_string("failed"));
        record.set("status", JsonValue::make_string("COMPILE_FAIL"));
        record.set("reason", JsonValue::make_string(fail_reason));
        record.set("seconds",
                   make_seconds({{"total", JsonValue::make_number(elapsed)},
                                 {"gpu", JsonValue::make_number(gpu_total)},
                                 {"cl", JsonValue::make_number(0.0)}}));
        append_record(state_file, record);
        return {false, message, 1};
    }

    remove_file(obj_abs);
    std::vector<std::string> cmd = tool_command(*cl_path);
    cmd.push_back("/nologo");
    cmd.push_back("/c");
    cmd.insert(cmd.end(), normalized_flags.begin(), normalized_flags.end());
    if (show_includes || depfile_requested) cmd.push_back("/showIncludes");
    cmd.push_back("/Fo" + obj_abs);
    cmd.push_back(source);
    RunResult result = run_tool(cmd, *opts.cl_timeout);
    forward_cl_output(result, show_includes);
    CoffCheck cc = coff_check(obj_abs);
    double elapsed = round3(perf_counter() - total_start);
    double cl_seconds = round3(result.seconds);
    if (result.rc == 0 && cc.ok) {
        record.set("route", JsonValue::make_string("msvc_fallback"));
        record.set("status", JsonValue::make_string("MSVC_FALLBACK"));
        record.set("reason", JsonValue::make_string(fail_reason));
        record.set("seconds",
                   make_seconds({{"total", JsonValue::make_number(elapsed)},
                                 {"gpu", JsonValue::make_number(gpu_total)},
                                 {"preprocess", JsonValue::make_number(round3(preprocess_seconds))},
                                 {"front", JsonValue::make_number(round3(front_seconds))},
                                 {"gpu2exe", JsonValue::make_number(round3(gpu2exe_seconds))},
                                 {"cl", JsonValue::make_number(cl_seconds)}}));
        ensure_route_cache().record(source, kind, fail_reason);
        if (!write_depfile_from_source({}, false, pre_path,
                                       pre_summary + "\n" + result.log)) {
            remove_file(obj_abs);
            return {false, "gpu2exe-driver: cannot write depfile", 1};
        }
        if (cache_enabled) {
            cache->store(source, kind, obj_abs, pre_path, pre_summary, "", normalized_flags,
                         show_includes);
        }
        append_record(state_file, record);
        return {true, "", 0};
    }
    std::string cl_reason = result.timed_out ? "cl_timeout" : "cl_failed";
    if (result.rc == 0 && !cc.ok) cl_reason = "cl_bad_object";
    record.set("route", JsonValue::make_string("failed"));
    record.set("status", JsonValue::make_string("COMPILE_FAIL"));
    record.set("reason", JsonValue::make_string(fail_reason));
    record.set("cl_reason", JsonValue::make_string(cl_reason));
    record.set("seconds",
               make_seconds({{"total", JsonValue::make_number(elapsed)},
                             {"gpu", JsonValue::make_number(gpu_total)},
                             {"preprocess", JsonValue::make_number(round3(preprocess_seconds))},
                             {"front", JsonValue::make_number(round3(front_seconds))},
                             {"gpu2exe", JsonValue::make_number(round3(gpu2exe_seconds))},
                             {"cl", JsonValue::make_number(cl_seconds)}}));
    append_record(state_file, record);
    std::string message = "gpu2exe-driver: " + tu_display +
                          ": compile failed after GPU fallback (" + fail_reason + "; cl " +
                          cl_reason + ")";
    std::fprintf(stderr, "%s\n", message.c_str());
    int rc = result.rc ? result.rc : 1;
    return {false, message, rc};
}

}  // namespace drv
