#pragma once

#include <optional>
#include <string>
#include <vector>

#include "options.h"

namespace drv {

struct RunResult {
    int rc = 0;
    std::string out;
    std::string err;
    std::string log;
    bool timed_out = false;
    double seconds = 0.0;
    double launch_ms = 0.0;
    double first_output_ms = -1.0;
    double wait_ms = 0.0;
    double drain_ms = 0.0;
    std::vector<std::string> cmd;
};

struct Tools {
    std::optional<std::string> gpu2exe;
    std::optional<std::string> front;
    std::optional<std::string> front_gpu;
    std::optional<std::string> cl;
};

std::string exe_path_utf8();
std::string exe_directory();
std::string repo_root_from_exe();
std::string python_interpreter();

struct LayoutNames {
    std::string stem;
    std::string tool;
    std::string driver;
    std::string front;
    std::string front_cpu;
    std::string rt_lib;
};
// Single layout source at runtime: roles from <exe_dir>/build-manifest.json,
// falling back to names derived from the driver executable's own stem.
LayoutNames layout_names_from_exe(const std::string& exe_dir);
std::string toolchain_tool_name();
std::string toolchain_exe_name();
std::optional<std::string> resolve_explicit(const std::string& value);
std::optional<std::string> resolve_tool(const std::optional<std::string>& explicit_value,
                                        const std::vector<std::string>& env_names,
                                        const std::vector<std::string>& relative_candidates,
                                        const std::vector<std::string>& path_names,
                                        const std::string& root);
Tools build_tools(const Options& opts, const std::string& root);
std::vector<std::string> tool_command(const std::string& path);
// Quote one argument for the Windows CRT command-line parser. Returns nullopt
// for arguments containing NUL, CR, LF, or VT, which cannot be passed safely.
std::optional<std::string> quote_arg_windows(const std::string& arg);
RunResult run_tool(const std::vector<std::string>& cmd, double timeout,
                   const char* profile_label = nullptr);
// Resident CPU front pool (FRONT_SERVER). Falls back to run_tool on any
// transport/startup/limit failure; disabled by default.
bool front_server_enabled();
// Estimated retained memory of the resident front pool (shared cache budget
// plus scratch high-water reserve) for driver admission accounting.
long long front_server_reserved_mb();
RunResult run_front_cpu_tool(const std::string& front_path, const std::vector<std::string>& cmd,
                             double timeout, const char* profile_label = "front");
RunResult run_gpu_tool(const std::string& tool_path, const std::vector<std::string>& cmd,
                       double timeout, bool guard_enabled, const std::string& root);
void forward_cl_output(const RunResult& result, bool include_show_notes = true);
void emit_show_includes(const std::string& log);

}  // namespace drv
