#include "process.h"

#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0600
#endif
#include <windows.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <thread>
#include <vector>

#include "state.h"
#include "tool_env.h"
#include "util.h"

namespace drv {

static std::string rstrip_ws(const std::string& s) {
    size_t b = s.size();
    while (b > 0) {
        char c = s[b - 1];
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v') --b;
        else break;
    }
    return s.substr(0, b);
}

std::string exe_path_utf8() {
    wchar_t buf[32768];
    DWORD n = GetModuleFileNameW(nullptr, buf, 32768);
    if (n == 0 || n >= 32768) return std::string();
    return utf8_from_wide(std::wstring(buf, n));
}

std::string exe_directory() {
    std::string exe = exe_path_utf8();
    if (exe.empty()) return current_dir();
    return dirname(exe);
}

std::string repo_root_from_exe() {
    std::string env_root = tool_env::get_string(tool_env::EnvVar::ROOT);
    if (!env_root.empty()) return absolute_path(env_root);
    std::string exe = exe_path_utf8();
    if (exe.empty()) return current_dir();
    std::string dir = dirname(exe);
    std::string parent = dirname(dir);
    if (lower_ascii(basename(dir)) == "build" && !parent.empty()) return parent;
    return dir;
}

static bool safe_role_name(const std::string& value) {
    if (value.empty()) return false;
    if (is_abs_path(value) || value.find(':') != std::string::npos) return false;
    std::string norm = replace_all(value, "\\", "/");
    size_t pos = 0;
    while (pos <= norm.size()) {
        size_t end = norm.find('/', pos);
        if (end == std::string::npos) end = norm.size();
        std::string part = norm.substr(pos, end - pos);
        if (part == "..") return false;
        if (end == norm.size()) break;
        pos = end + 1;
    }
    return true;
}

LayoutNames layout_names_from_exe(const std::string& exe_dir) {
    static std::mutex cache_mutex;
    static std::map<std::string, LayoutNames> cache;
    const std::string manifest_path = join_path(exe_dir, "build-manifest.json");
    FileStat mst = stat_file(manifest_path);
    std::string cache_key = exe_dir + "|" + tool_env::tool_name() + "|" +
                            (mst.ok ? std::to_string(mst.size) + "|" + std::to_string(mst.mtime_ns)
                                    : std::string("none"));
    {
        std::lock_guard<std::mutex> lock(cache_mutex);
        auto it = cache.find(cache_key);
        if (it != cache.end()) return it->second;
    }
    LayoutNames layout;
    // Derive fallback roles from own executable name and tool stem.
    std::string own_exe = basename(exe_path_utf8());
    std::string own_stem = stem(own_exe);
    std::string base = own_stem;
    if (ends_with(lower_ascii(base), "_driver")) {
        base = base.substr(0, base.size() - 7);
    }
    if (base.empty()) base = toolchain_tool_name();
    layout.stem = base;
    layout.tool = base + ".exe";
    layout.driver = own_exe.empty() ? (base + "_driver.exe") : own_exe;
    layout.rt_lib = base + "_rt.lib";
    if (lower_ascii(base) == lower_ascii(tool_env::default_tool_name())) {
        layout.front = "front.exe";
        layout.front_cpu = "front.cpu.exe";
    } else {
        layout.front = base + "_front.exe";
        layout.front_cpu = base + "_front_cpu.exe";
    }
    // Merge manifest roles when build-manifest.json sits beside the executable.
    auto manifest_data = read_file_bytes(manifest_path);
    if (manifest_data) {
        auto parsed = JsonValue::parse(*manifest_data);
        if (parsed && parsed->is_object()) {
            const JsonValue* stem_field = parsed->get("tool_stem");
            if (stem_field && stem_field->is_string() && !stem_field->s.empty()) {
                layout.stem = stem_field->s;
            }
            const JsonValue* roles = parsed->get("roles");
            if (roles && roles->is_object()) {
                auto role_value = [&](const char* key) -> std::string {
                    const JsonValue* v = roles->get(key);
                    if (!v || !v->is_string() || !safe_role_name(v->s)) return std::string();
                    return v->s;
                };
                std::string tool = role_value("tool");
                if (tool.empty()) tool = role_value("compiler");
                if (!tool.empty()) layout.tool = tool;
                std::string driver = role_value("driver");
                if (!driver.empty()) layout.driver = driver;
                std::string front = role_value("front");
                if (!front.empty()) layout.front = front;
                std::string front_cpu = role_value("front_cpu");
                if (!front_cpu.empty()) layout.front_cpu = front_cpu;
                std::string rt_lib = role_value("rt_lib");
                if (!rt_lib.empty()) layout.rt_lib = rt_lib;
            }
        }
    }
    {
        std::lock_guard<std::mutex> lock(cache_mutex);
        cache[cache_key] = layout;
    }
    return layout;
}

std::string python_interpreter() {
    std::string value = tool_env::get_string(tool_env::EnvVar::PYTHON);
    if (!value.empty()) return value;
    return "python";
}

std::string toolchain_tool_name() {
    return trim_copy(tool_env::tool_name());
}

std::string toolchain_exe_name() {
    std::string value = trim_copy(tool_env::get_string(tool_env::EnvVar::EXE_NAME));
    if (!value.empty()) return value;
    return toolchain_tool_name() + ".exe";
}

std::optional<std::string> resolve_explicit(const std::string& value) {
    if (value.empty()) return std::nullopt;
    std::string expanded = expand_vars_user(value);
    if (file_exists(expanded)) return absolute_path(expanded);
    return resolve_which(expanded);
}

std::optional<std::string> resolve_tool(const std::optional<std::string>& explicit_value,
                                        const std::vector<std::string>& env_names,
                                        const std::vector<std::string>& relative_candidates,
                                        const std::vector<std::string>& path_names,
                                        const std::string& root) {
    if (explicit_value.has_value() && !explicit_value->empty()) {
        auto candidate = resolve_explicit(*explicit_value);
        if (candidate) return candidate;
        return std::nullopt;
    }
    for (const std::string& env_name : env_names) {
        std::string env_value = getenv_str(env_name.c_str());
        if (!env_value.empty()) {
            auto candidate = resolve_explicit(env_value);
            if (candidate) return candidate;
        }
    }
    for (const std::string& rel : relative_candidates) {
        std::string normalized_rel = replace_all(rel, "/", "\\");
        std::string candidate = is_abs_path(normalized_rel) ? normalized_rel
                                                            : join_path(root, normalized_rel);
        if (file_exists(candidate)) return candidate;
    }
    for (const std::string& name : path_names) {
        auto found = resolve_which(name);
        if (found) return found;
    }
    return std::nullopt;
}

static std::vector<std::string> env_names_for(
    std::initializer_list<tool_env::EnvVar> vars) {
    std::vector<std::string> out;
    for (tool_env::EnvVar var : vars) {
        for (const std::string& name : tool_env::env_names(var)) {
            if (std::find(out.begin(), out.end(), name) == out.end()) out.push_back(name);
        }
    }
    return out;
}

Tools build_tools(const Options& opts, const std::string& root) {
    std::string exe_dir = exe_directory();
    LayoutNames layout = layout_names_from_exe(exe_dir);
    Tools tools;
    // Discovery order for each role: CLI option, environment override from the
    // env contract, sibling artifact next to this driver (name from
    // build-manifest.json roles, or names derived from the driver executable's own
    // stem), repository build folder, then PATH.
    std::vector<std::string> gpu_candidates = {
        join_path(exe_dir, layout.tool),
        join_path(join_path(root, "build"), layout.tool),
        join_path(root, layout.tool),
    };
    std::string tool_stem_name = stem(layout.tool);
    tools.gpu2exe = resolve_tool(
        opts.gpu2exe, env_names_for({tool_env::EnvVar::EXE}), gpu_candidates,
        {layout.tool, tool_stem_name}, root);
    std::vector<std::string> front_candidates = {
        join_path(exe_dir, layout.front_cpu),
        join_path(join_path(root, "build"), layout.front_cpu),
        join_path(root, layout.front_cpu),
    };
    std::string front_stem_name = stem(layout.front_cpu);
    tools.front = resolve_tool(
        opts.front,
        env_names_for({tool_env::EnvVar::FRONT_CPU, tool_env::EnvVar::FRONT,
                       tool_env::EnvVar::FRONT_EXE}),
        front_candidates, {layout.front_cpu, front_stem_name}, root);
    std::vector<std::string> front_gpu_candidates = {
        join_path(exe_dir, layout.front),
        join_path(join_path(root, "build"), layout.front),
        join_path(root, layout.front),
    };
    std::string front_gpu_stem = stem(layout.front);
    tools.front_gpu = resolve_tool(
        opts.front_gpu,
        env_names_for({tool_env::EnvVar::FRONT_GPU, tool_env::EnvVar::GPU_FRONT_EXE,
                       tool_env::EnvVar::GPU_FRONT}),
        front_gpu_candidates, {layout.front, front_gpu_stem}, root);
    tools.cl = resolve_tool(opts.cl,
                            env_names_for({tool_env::EnvVar::CL, tool_env::EnvVar::CL_EXE}),
                            {}, {"cl.exe", "cl"}, root);
    return tools;
}

std::vector<std::string> tool_command(const std::string& path) {
    if (ends_with(lower_ascii(path), ".py")) {
        return {python_interpreter(), path};
    }
    return {path};
}

static bool has_forbidden_cmdline_char(const std::string& arg) {
    for (char c : arg) {
        if (c == '\0' || c == '\r' || c == '\n' || c == '\v') return true;
    }
    return false;
}

std::optional<std::string> quote_arg_windows(const std::string& arg) {
    if (has_forbidden_cmdline_char(arg)) return std::nullopt;
    if (arg.empty()) return std::string("\"\"");
    const bool need_quote = arg.find_first_of(" \t\"") != std::string::npos;
    if (!need_quote) return arg;
    std::string result = "\"";
    size_t backslashes = 0;
    for (char c : arg) {
        if (c == '\\') {
            ++backslashes;
        } else if (c == '"') {
            result.append(backslashes * 2, '\\');
            backslashes = 0;
            result += "\\\"";
        } else {
            result.append(backslashes, '\\');
            backslashes = 0;
            result.push_back(c);
        }
    }
    result.append(backslashes * 2, '\\');
    result.push_back('"');
    return result;
}

static bool build_command_line(const std::vector<std::string>& cmd, std::string& out) {
    out.clear();
    for (size_t i = 0; i < cmd.size(); ++i) {
        auto quoted = quote_arg_windows(cmd[i]);
        if (!quoted.has_value()) {
            out.clear();
            return false;
        }
        if (i > 0) out.push_back(' ');
        out += *quoted;
    }
    return true;
}

static DWORD timeout_to_ms(double timeout) {
    if (timeout < 0.0) return 0;
    double ms = timeout * 1000.0;
    if (ms >= 4294967295.0) return INFINITE - 1;
    return static_cast<DWORD>(ms);
}

static std::string format_win_error(DWORD error) {
    wchar_t* msg = nullptr;
    DWORD n = FormatMessageW(FORMAT_MESSAGE_ALLOCATE_BUFFER | FORMAT_MESSAGE_FROM_SYSTEM |
                                 FORMAT_MESSAGE_IGNORE_INSERTS,
                             nullptr, error, 0, reinterpret_cast<LPWSTR>(&msg), 0, nullptr);
    std::string text;
    if (n > 0 && msg) {
        std::wstring w(msg, n);
        while (!w.empty() && (w.back() == L'\r' || w.back() == L'\n')) w.pop_back();
        text = utf8_from_wide(w);
    }
    if (msg) LocalFree(msg);
    return "[WinError " + std::to_string(error) + "] " + text;
}

static void forward_front_profile_lines(std::string& err) {
    static const char kPrefix[] = "[front-profile]";
    const size_t prefix_len = sizeof(kPrefix) - 1;
    if (err.find(kPrefix) == std::string::npos) return;
    std::string kept, moved;
    size_t pos = 0;
    while (pos < err.size()) {
        size_t end = err.find('\n', pos);
        const size_t line_end = end == std::string::npos ? err.size() : end;
        const bool is_profile = line_end - pos >= prefix_len &&
                                err.compare(pos, prefix_len, kPrefix) == 0;
        if (is_profile) {
            moved.append(err, pos, line_end - pos);
            moved.push_back('\n');
        } else {
            kept.append(err, pos, line_end - pos);
            if (end != std::string::npos) kept.push_back('\n');
        }
        if (end == std::string::npos) break;
        pos = end + 1;
    }
    err = std::move(kept);
    static std::mutex profile_mu;
    std::lock_guard<std::mutex> lock(profile_mu);
    std::fwrite(moved.data(), 1, moved.size(), stderr);
    std::fflush(stderr);
}

static std::string normalize_newlines(const std::string& bytes) {
    // Python subprocess text=True reads through TextIOWrapper with universal newlines.
    std::string out;
    out.reserve(bytes.size());
    for (size_t i = 0; i < bytes.size(); ++i) {
        if (bytes[i] == '\r') {
            if (i + 1 < bytes.size() && bytes[i + 1] == '\n') ++i;
            out.push_back('\n');
        } else {
            out.push_back(bytes[i]);
        }
    }
    return out;
}

RunResult run_tool(const std::vector<std::string>& cmd, double timeout,
                   const char* profile_label) {
    RunResult result;
    result.cmd = cmd;
    double start = perf_counter();
    const bool prof =
        profile_label && profile_label[0] &&
        tool_env::get_bool(tool_env::EnvVar::FRONT_PROFILE);
    std::string command_line;
    if (!build_command_line(cmd, command_line)) {
        result.rc = 127;
        result.err = "invalid control character in command argument";
        result.log = result.err;
        result.seconds = perf_counter() - start;
        return result;
    }
    SECURITY_ATTRIBUTES sa;
    sa.nLength = sizeof(sa);
    sa.lpSecurityDescriptor = nullptr;
    sa.bInheritHandle = TRUE;
    HANDLE out_read = nullptr, out_write = nullptr, err_read = nullptr, err_write = nullptr;
    if (!CreatePipe(&out_read, &out_write, &sa, 0)) {
        DWORD e = GetLastError();
        result.rc = 127;
        result.err = format_win_error(e);
        result.log = result.err;
        result.seconds = perf_counter() - start;
        return result;
    }
    if (!CreatePipe(&err_read, &err_write, &sa, 0)) {
        DWORD e = GetLastError();
        CloseHandle(out_read);
        CloseHandle(out_write);
        result.rc = 127;
        result.err = format_win_error(e);
        result.log = result.err;
        result.seconds = perf_counter() - start;
        return result;
    }
    SetHandleInformation(out_read, HANDLE_FLAG_INHERIT, 0);
    SetHandleInformation(err_read, HANDLE_FLAG_INHERIT, 0);

    std::wstring cmdline_w = wide_from_utf8(command_line);
    std::vector<wchar_t> cmdline_buf(cmdline_w.begin(), cmdline_w.end());
    cmdline_buf.push_back(L'\0');
    std::wstring application_w;
    LPCWSTR application_name = nullptr;
    if (!cmd.empty() && is_abs_path(cmd[0]) && file_exists(cmd[0])) {
        application_w = wide_from_utf8(cmd[0]);
        application_name = application_w.c_str();
    }

    STARTUPINFOW si;
    ZeroMemory(&si, sizeof(si));
    si.cb = sizeof(si);
    si.dwFlags = STARTF_USESTDHANDLES;
    HANDLE std_in = GetStdHandle(STD_INPUT_HANDLE);
    if (std_in == INVALID_HANDLE_VALUE) std_in = nullptr;
    HANDLE child_std_in = std_in;
    HANDLE inherited_std_in = nullptr;
    bool close_child_std_in = false;
    if (std_in != nullptr) {
        DWORD inherit_flags = 0;
        if (GetHandleInformation(std_in, &inherit_flags) &&
            (inherit_flags & HANDLE_FLAG_INHERIT)) {
            inherited_std_in = std_in;
        } else {
            HANDLE duplicate = nullptr;
            if (DuplicateHandle(GetCurrentProcess(), std_in, GetCurrentProcess(), &duplicate,
                                0, TRUE, DUPLICATE_SAME_ACCESS)) {
                inherited_std_in = duplicate;
                child_std_in = duplicate;
                close_child_std_in = true;
            }
        }
    }
    si.hStdInput = child_std_in;
    si.hStdOutput = out_write;
    si.hStdError = err_write;

    HANDLE inherited_handles[3];
    DWORD inherited_count = 0;
    inherited_handles[inherited_count++] = out_write;
    inherited_handles[inherited_count++] = err_write;
    if (inherited_std_in != nullptr) inherited_handles[inherited_count++] = inherited_std_in;

    SIZE_T attr_size = 0;
    InitializeProcThreadAttributeList(nullptr, 1, 0, &attr_size);
    std::vector<unsigned char> attr_storage;
    LPPROC_THREAD_ATTRIBUTE_LIST attr_list = nullptr;
    if (attr_size > 0) {
        attr_storage.resize(attr_size);
        attr_list = reinterpret_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(attr_storage.data());
        if (InitializeProcThreadAttributeList(attr_list, 1, 0, &attr_size)) {
            if (!UpdateProcThreadAttribute(attr_list, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
                                           inherited_handles,
                                           inherited_count * sizeof(HANDLE), nullptr, nullptr)) {
                DeleteProcThreadAttributeList(attr_list);
                attr_list = nullptr;
            }
        } else {
            attr_list = nullptr;
        }
    }

    PROCESS_INFORMATION pi;
    ZeroMemory(&pi, sizeof(pi));
    const double launch_start = prof ? perf_counter() : 0.0;
    BOOL ok = FALSE;
    if (attr_list != nullptr) {
        STARTUPINFOEXW siex;
        ZeroMemory(&siex, sizeof(siex));
        siex.StartupInfo = si;
        siex.StartupInfo.cb = sizeof(siex);
        siex.lpAttributeList = attr_list;
        ok = CreateProcessW(application_name, cmdline_buf.data(), nullptr, nullptr, TRUE,
                            EXTENDED_STARTUPINFO_PRESENT, nullptr, nullptr,
                            &siex.StartupInfo, &pi);
        DeleteProcThreadAttributeList(attr_list);
    } else {
        // Fallback: preserve the prior behavior when attribute list setup fails.
        ok = CreateProcessW(application_name, cmdline_buf.data(), nullptr, nullptr, TRUE, 0,
                            nullptr, nullptr, &si, &pi);
    }
    if (prof) result.launch_ms = (perf_counter() - launch_start) * 1000.0;
    if (close_child_std_in) CloseHandle(child_std_in);
    if (!ok) {
        DWORD e = GetLastError();
        CloseHandle(out_read);
        CloseHandle(out_write);
        CloseHandle(err_read);
        CloseHandle(err_write);
        result.rc = 127;
        result.err = format_win_error(e);
        result.log = result.err;
        result.seconds = perf_counter() - start;
        return result;
    }
    CloseHandle(out_write);
    CloseHandle(err_write);

    HANDLE job = CreateJobObjectW(nullptr, nullptr);
    if (job) {
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION info;
        ZeroMemory(&info, sizeof(info));
        // Allow gpu2exe to break away its auto-started resident server from this
        // per-tool job; otherwise closing the job kills the server after each call.
        info.BasicLimitInformation.LimitFlags =
            JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | JOB_OBJECT_LIMIT_BREAKAWAY_OK;
        if (!SetInformationJobObject(job, JobObjectExtendedLimitInformation, &info, sizeof(info)) ||
            !AssignProcessToJobObject(job, pi.hProcess)) {
            CloseHandle(job);
            job = nullptr;
        }
    }

    std::string out_bytes;
    std::string err_bytes;
    std::atomic<long long> first_output_us{-1};
    auto mark_first_output = [&]() {
        if (!prof) return;
        const long long now_us = static_cast<long long>((perf_counter() - start) * 1e6);
        long long expected = -1;
        first_output_us.compare_exchange_strong(expected, now_us);
    };
    std::thread out_reader([&]() {
        char buf[8192];
        DWORD got = 0;
        while (ReadFile(out_read, buf, sizeof(buf), &got, nullptr) && got > 0) {
            if (prof) mark_first_output();
            out_bytes.append(buf, got);
        }
    });
    std::thread err_reader([&]() {
        char buf[8192];
        DWORD got = 0;
        while (ReadFile(err_read, buf, sizeof(buf), &got, nullptr) && got > 0) {
            if (prof) mark_first_output();
            err_bytes.append(buf, got);
        }
    });

    const double wait_start = prof ? perf_counter() : 0.0;
    DWORD wait = WaitForSingleObject(pi.hProcess, timeout_to_ms(timeout));
    if (prof) result.wait_ms = (perf_counter() - wait_start) * 1000.0;
    bool timed_out = false;
    if (wait == WAIT_TIMEOUT) {
        timed_out = true;
        if (job) TerminateJobObject(job, 1);
        else TerminateProcess(pi.hProcess, 1);
        WaitForSingleObject(pi.hProcess, INFINITE);
    }
    const double drain_start = prof ? perf_counter() : 0.0;
    DWORD exit_code = 0;
    GetExitCodeProcess(pi.hProcess, &exit_code);
    out_reader.join();
    err_reader.join();
    CloseHandle(out_read);
    CloseHandle(err_read);
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    if (job) CloseHandle(job);
    if (prof) result.drain_ms = (perf_counter() - drain_start) * 1000.0;

    result.timed_out = timed_out;
    result.rc = timed_out ? -1 : static_cast<int>(static_cast<unsigned int>(exit_code));
    result.out = normalize_newlines(out_bytes);
    result.err = normalize_newlines(err_bytes);
    result.seconds = perf_counter() - start;
    if (prof) {
        const long long first_us = first_output_us.load();
        result.first_output_ms = first_us >= 0 ? static_cast<double>(first_us) / 1000.0 : -1.0;
        forward_front_profile_lines(result.err);
        static std::mutex profile_mu;
        std::lock_guard<std::mutex> lock(profile_mu);
        std::fprintf(stderr,
                     "gpu2exe-front-profile: role=%s rc=%d timed_out=%d launch_ms=%.3f "
                     "first_output_ms=%.3f wait_ms=%.3f drain_ms=%.3f total_ms=%.3f\n",
                     profile_label, result.rc, result.timed_out ? 1 : 0, result.launch_ms,
                     result.first_output_ms, result.wait_ms, result.drain_ms,
                     result.seconds * 1000.0);
        std::fflush(stderr);
    }
    result.log = result.out + result.err;
    return result;
}

class GpuGuard {
public:
    GpuGuard(const std::string& tool_path, bool enabled, const std::string& root) {
        if (!enabled) return;
        if (tool_env::get_bool(tool_env::EnvVar::GUARD_HELD)) return;
        if (tool_path.empty() || ends_with(lower_ascii(tool_path), ".py")) return;
        if (!file_exists(join_path(join_path(root, "scripts"), "gpu_guard.py"))) return;
        std::string tool = toolchain_tool_name();
        std::string workspace = absolute_path(current_dir());
        while (!workspace.empty() &&
               (workspace.back() == '\\' || workspace.back() == '/')) {
            workspace.pop_back();
        }
        workspace = lower_ascii(workspace);
        std::string digest = sha256_hex(workspace);
        std::string ws_name = tool + "_ws_" + digest.substr(0, 16);
        std::string gpu_name = tool + "_gpu_global";
        acquire(ws_name);
        acquire(gpu_name);
    }
    ~GpuGuard() {
        for (auto it = held_.rbegin(); it != held_.rend(); ++it) {
            if (*it) {
                ReleaseMutex(*it);
                CloseHandle(*it);
            }
        }
    }

private:
    void acquire(const std::string& name) {
        HANDLE handle = nullptr;
        for (int i = 0; i < 2; ++i) {
            std::wstring full = wide_from_utf8(i == 0 ? ("Global\\" + name) : name);
            handle = CreateMutexW(nullptr, FALSE, full.c_str());
            if (handle) break;
            if (GetLastError() != ERROR_ACCESS_DENIED) break;
        }
        if (!handle) return;
        DWORD status = WaitForSingleObject(handle, INFINITE);
        if (status == WAIT_OBJECT_0 || status == WAIT_ABANDONED) {
            held_.push_back(handle);
        } else {
            CloseHandle(handle);
        }
    }

    std::vector<HANDLE> held_;
};

RunResult run_gpu_tool(const std::string& tool_path, const std::vector<std::string>& cmd,
                       double timeout, bool guard_enabled, const std::string& root) {
    GpuGuard guard(tool_path, guard_enabled, root);
    return run_tool(cmd, timeout);
}

namespace {

const char kFrontReqMagic[4] = { 'F', 'W', 'K', '1' };
const char kFrontRespMagic[4] = { 'F', 'W', 'R', '1' };
const size_t kFrontMaxRequestBytes = 16u * 1024u * 1024u;
const size_t kFrontMaxResponseBytes = 64u * 1024u * 1024u;

struct FrontServerConfig {
    size_t workers = 3;
    unsigned long long idle_ms = 30000;
    size_t mem_mb = 2048;
    size_t cache_mb = 0; // per-worker share of the total snapshot cache budget
    unsigned long long max_requests = 256;
    std::string key() const {
        return std::to_string(workers) + "|" + std::to_string(idle_ms) + "|" +
               std::to_string(mem_mb) + "|" + std::to_string(cache_mb) + "|" +
               std::to_string(max_requests);
    }
};

FrontServerConfig front_server_config() {
    FrontServerConfig cfg;
    long long workers = tool_env::get_int(tool_env::EnvVar::FRONT_SERVER_WORKERS);
    if (workers < 1) workers = 1;
    if (workers > 64) workers = 64;
    cfg.workers = static_cast<size_t>(workers);
    long long idle = tool_env::get_int(tool_env::EnvVar::FRONT_SERVER_IDLE_MS);
    if (idle < 100) idle = 100;
    if (idle > 86400000LL) idle = 86400000LL;
    cfg.idle_ms = static_cast<unsigned long long>(idle);
    long long mem = tool_env::get_int(tool_env::EnvVar::FRONT_SERVER_MEM_MB);
    if (mem < 1) mem = 64;
    if (mem > 65536) mem = 65536;
    cfg.mem_mb = static_cast<size_t>(mem);
    // The snapshot cache budget is shared across the pool instead of giving
    // every worker its own mem_mb/4 share.
    const long long total_cache_mb = std::max<long long>(16, mem / 4);
    cfg.cache_mb = static_cast<size_t>(
        std::max<long long>(1, total_cache_mb / static_cast<long long>(cfg.workers)));
    long long max_req = tool_env::get_int(tool_env::EnvVar::FRONT_SERVER_MAX_REQUESTS);
    if (max_req < 1) max_req = 1;
    if (max_req > 1000000) max_req = 1000000;
    cfg.max_requests = static_cast<unsigned long long>(max_req);
    return cfg;
}

void append_u32_le(std::string& out, uint32_t v) {
    char b[4];
    b[0] = static_cast<char>(v & 0xFFu);
    b[1] = static_cast<char>((v >> 8) & 0xFFu);
    b[2] = static_cast<char>((v >> 16) & 0xFFu);
    b[3] = static_cast<char>((v >> 24) & 0xFFu);
    out.append(b, 4);
}

uint32_t load_u32_le(const unsigned char* p) {
    return static_cast<uint32_t>(p[0]) | (static_cast<uint32_t>(p[1]) << 8) |
           (static_cast<uint32_t>(p[2]) << 16) | (static_cast<uint32_t>(p[3]) << 24);
}

struct FrontWorkerProcess {
    HANDLE process = nullptr;
    HANDLE in_write = nullptr;
    HANDLE out_read = nullptr;
    bool busy = false;
};

void destroy_front_worker(FrontWorkerProcess& w) {
    if (w.process) {
        TerminateProcess(w.process, 1);
        WaitForSingleObject(w.process, 5000);
        CloseHandle(w.process);
        w.process = nullptr;
    }
    if (w.in_write) {
        CloseHandle(w.in_write);
        w.in_write = nullptr;
    }
    if (w.out_read) {
        CloseHandle(w.out_read);
        w.out_read = nullptr;
    }
}

bool front_write_all(HANDLE h, const void* data, size_t n) {
    const unsigned char* p = static_cast<const unsigned char*>(data);
    size_t done = 0;
    while (done < n) {
        DWORD chunk = static_cast<DWORD>(std::min<size_t>(n - done, 1024u * 1024u));
        DWORD wrote = 0;
        if (!WriteFile(h, p + done, chunk, &wrote, nullptr) || wrote == 0) return false;
        done += wrote;
    }
    return true;
}

bool front_read_exact_until(HANDLE h, void* data, size_t n,
                            std::chrono::steady_clock::time_point deadline) {
    unsigned char* p = static_cast<unsigned char*>(data);
    size_t have = 0;
    while (have < n) {
        DWORD avail = 0;
        if (!PeekNamedPipe(h, nullptr, 0, nullptr, &avail, nullptr)) return false;
        if (avail == 0) {
            if (std::chrono::steady_clock::now() >= deadline) return false;
            Sleep(1);
            continue;
        }
        const DWORD want = static_cast<DWORD>(std::min<size_t>(static_cast<size_t>(avail), n - have));
        DWORD got = 0;
        if (!ReadFile(h, p + have, want, &got, nullptr) || got == 0) return false;
        have += got;
    }
    return true;
}

bool front_read_u32_until(HANDLE h, uint32_t& v,
                          std::chrono::steady_clock::time_point deadline) {
    unsigned char b[4] = {};
    if (!front_read_exact_until(h, b, 4, deadline)) return false;
    v = load_u32_le(b);
    return true;
}

struct FrontWorkerResponse {
    int rc = 0;
    uint32_t status = 0;
    std::string out;
    std::string err;
};

bool build_front_request(const std::vector<std::string>& cmd, std::string& out) {
    if (cmd.size() < 2 || cmd.size() - 1 > 1024) return false;
    const std::string cwd = current_dir();
    size_t total = 4 + 4 + cwd.size() + 4;
    if (total > kFrontMaxRequestBytes) return false;
    for (size_t i = 1; i < cmd.size(); ++i) {
        if (cmd[i].find('\0') != std::string::npos) return false;
        if (cmd[i].size() > kFrontMaxRequestBytes ||
            total > kFrontMaxRequestBytes - 4 - cmd[i].size()) {
            return false;
        }
        total += 4 + cmd[i].size();
    }
    out.clear();
    out.reserve(total);
    out.append(kFrontReqMagic, 4);
    append_u32_le(out, static_cast<uint32_t>(cwd.size()));
    out.append(cwd);
    append_u32_le(out, static_cast<uint32_t>(cmd.size() - 1));
    for (size_t i = 1; i < cmd.size(); ++i) {
        append_u32_le(out, static_cast<uint32_t>(cmd[i].size()));
        out.append(cmd[i]);
    }
    return true;
}

bool read_front_response(HANDLE h, std::chrono::steady_clock::time_point deadline,
                         FrontWorkerResponse& resp) {
    unsigned char head[20] = {};
    if (!front_read_exact_until(h, head, sizeof(head), deadline)) return false;
    if (memcmp(head, kFrontRespMagic, 4) != 0) return false;
    resp.rc = static_cast<int>(load_u32_le(head + 4));
    resp.status = load_u32_le(head + 8);
    const uint32_t out_len = load_u32_le(head + 12);
    const uint32_t err_len = load_u32_le(head + 16);
    if (out_len > kFrontMaxResponseBytes || err_len > kFrontMaxResponseBytes ||
        static_cast<size_t>(out_len) + static_cast<size_t>(err_len) > 2 * kFrontMaxResponseBytes) {
        return false;
    }
    resp.out.assign(out_len, '\0');
    if (out_len && !front_read_exact_until(h, resp.out.data(), out_len, deadline)) return false;
    resp.err.assign(err_len, '\0');
    if (err_len && !front_read_exact_until(h, resp.err.data(), err_len, deadline)) return false;
    return true;
}

class FrontWorkerPool {
public:
    FrontWorkerPool(std::string front_path_in, FrontServerConfig cfg_in)
        : front_path(std::move(front_path_in)), cfg(cfg_in) {
        job = CreateJobObjectW(nullptr, nullptr);
        if (job) {
            JOBOBJECT_EXTENDED_LIMIT_INFORMATION info;
            ZeroMemory(&info, sizeof(info));
            info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            if (!SetInformationJobObject(job, JobObjectExtendedLimitInformation, &info,
                                         sizeof(info))) {
                CloseHandle(job);
                job = nullptr;
            }
        }
    }

    ~FrontWorkerPool() {
        std::vector<std::unique_ptr<FrontWorkerProcess>> dead;
        {
            std::lock_guard<std::mutex> lock(mu);
            dead.swap(workers);
        }
        for (auto& w : dead) destroy_front_worker(*w);
        if (job) CloseHandle(job);
    }

    bool try_run(const std::vector<std::string>& cmd, double timeout, const char* profile_label,
                 RunResult& result) {
        const double start = perf_counter();
        const double effective = timeout >= 0.0 ? timeout : 60.0;
        const auto deadline = std::chrono::steady_clock::now() +
                              std::chrono::duration_cast<std::chrono::steady_clock::duration>(
                                  std::chrono::duration<double>(effective));
        FrontWorkerProcess* w = acquire(deadline);
        if (!w) return false;
        std::string request;
        FrontWorkerResponse resp;
        bool ok = build_front_request(cmd, request) &&
                  front_write_all(w->in_write, request.data(), request.size()) &&
                  read_front_response(w->out_read, deadline, resp);
        {
            std::lock_guard<std::mutex> lock(mu);
            if (ok && resp.status == 0) {
                w->busy = false;
                cv.notify_one();
            } else {
                ok = false;
            }
        }
        if (!ok) {
            drop_worker(w);
            return false;
        }
        const double elapsed = perf_counter() - start;
        result.cmd = cmd;
        result.rc = resp.rc;
        result.timed_out = false;
        result.out = normalize_newlines(resp.out);
        result.err = normalize_newlines(resp.err);
        result.seconds = elapsed;
        const bool prof = profile_label && profile_label[0] &&
                          tool_env::get_bool(tool_env::EnvVar::FRONT_PROFILE);
        if (prof) {
            forward_front_profile_lines(result.err);
            static std::mutex profile_mu;
            std::lock_guard<std::mutex> lock(profile_mu);
            std::fprintf(stderr,
                         "gpu2exe-front-profile: role=%s rc=%d timed_out=0 launch_ms=0.000 "
                         "first_output_ms=-1.000 wait_ms=%.3f drain_ms=0.000 total_ms=%.3f\n",
                         profile_label, result.rc, elapsed * 1000.0, elapsed * 1000.0);
            std::fflush(stderr);
        }
        result.log = result.out + result.err;
        return true;
    }

private:
    std::unique_ptr<FrontWorkerProcess> spawn_locked() {
        std::vector<std::string> wcmd = {
            front_path,
            "--front-worker",
            "--idle-ms",
            std::to_string(cfg.idle_ms),
            "--mem-mb",
            std::to_string(cfg.mem_mb),
            "--cache-mb",
            std::to_string(cfg.cache_mb),
            "--max-requests",
            std::to_string(cfg.max_requests),
        };
        std::string command_line;
        if (!build_command_line(wcmd, command_line)) return nullptr;
        SECURITY_ATTRIBUTES sa;
        ZeroMemory(&sa, sizeof(sa));
        sa.nLength = sizeof(sa);
        sa.bInheritHandle = TRUE;
        HANDLE in_read = nullptr, in_write = nullptr, out_read = nullptr, out_write = nullptr;
        if (!CreatePipe(&in_read, &in_write, &sa, 0)) return nullptr;
        if (!CreatePipe(&out_read, &out_write, &sa, 0)) {
            CloseHandle(in_read);
            CloseHandle(in_write);
            return nullptr;
        }
        SetHandleInformation(in_write, HANDLE_FLAG_INHERIT, 0);
        SetHandleInformation(out_read, HANDLE_FLAG_INHERIT, 0);
        HANDLE err_nul = CreateFileW(L"NUL", GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE,
                                     &sa, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
        if (err_nul == INVALID_HANDLE_VALUE) {
            CloseHandle(in_read);
            CloseHandle(in_write);
            CloseHandle(out_read);
            CloseHandle(out_write);
            return nullptr;
        }
        std::wstring command_w = wide_from_utf8(command_line);
        std::vector<wchar_t> command_buf(command_w.begin(), command_w.end());
        command_buf.push_back(L'\0');
        std::wstring application_w;
        LPCWSTR application_name = nullptr;
        if (is_abs_path(front_path) && file_exists(front_path)) {
            application_w = wide_from_utf8(front_path);
            application_name = application_w.c_str();
        }
        STARTUPINFOW si;
        ZeroMemory(&si, sizeof(si));
        si.cb = sizeof(si);
        si.dwFlags = STARTF_USESTDHANDLES;
        si.hStdInput = in_read;
        si.hStdOutput = out_write;
        si.hStdError = err_nul;

        HANDLE inherited_handles[3] = { in_read, out_write, err_nul };
        SIZE_T attr_size = 0;
        InitializeProcThreadAttributeList(nullptr, 1, 0, &attr_size);
        std::vector<unsigned char> attr_storage;
        LPPROC_THREAD_ATTRIBUTE_LIST attr_list = nullptr;
        if (attr_size > 0) {
            attr_storage.resize(attr_size);
            attr_list = reinterpret_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(attr_storage.data());
            if (InitializeProcThreadAttributeList(attr_list, 1, 0, &attr_size)) {
                if (!UpdateProcThreadAttribute(attr_list, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
                                               inherited_handles, sizeof(inherited_handles),
                                               nullptr, nullptr)) {
                    DeleteProcThreadAttributeList(attr_list);
                    attr_list = nullptr;
                }
            } else {
                attr_list = nullptr;
            }
        }
        PROCESS_INFORMATION pi;
        ZeroMemory(&pi, sizeof(pi));
        BOOL created = FALSE;
        if (attr_list != nullptr) {
            STARTUPINFOEXW siex;
            ZeroMemory(&siex, sizeof(siex));
            siex.StartupInfo = si;
            siex.StartupInfo.cb = sizeof(siex);
            siex.lpAttributeList = attr_list;
            created = CreateProcessW(application_name, command_buf.data(), nullptr, nullptr, TRUE,
                                     EXTENDED_STARTUPINFO_PRESENT, nullptr, nullptr,
                                     &siex.StartupInfo, &pi);
            DeleteProcThreadAttributeList(attr_list);
        } else {
            created = CreateProcessW(application_name, command_buf.data(), nullptr, nullptr,
                                     TRUE, 0, nullptr, nullptr, &si, &pi);
        }
        CloseHandle(in_read);
        CloseHandle(out_write);
        CloseHandle(err_nul);
        if (!created) {
            CloseHandle(in_write);
            CloseHandle(out_read);
            return nullptr;
        }
        CloseHandle(pi.hThread);
        if (job) AssignProcessToJobObject(job, pi.hProcess);
        auto w = std::make_unique<FrontWorkerProcess>();
        w->process = pi.hProcess;
        w->in_write = in_write;
        w->out_read = out_read;
        return w;
    }

    void reap_dead_locked() {
        for (auto it = workers.begin(); it != workers.end();) {
            if (!(*it)->busy && WaitForSingleObject((*it)->process, 0) == WAIT_OBJECT_0) {
                auto dead = std::move(*it);
                it = workers.erase(it);
                destroy_front_worker(*dead);
            } else {
                ++it;
            }
        }
    }

    FrontWorkerProcess* acquire(std::chrono::steady_clock::time_point deadline) {
        std::unique_lock<std::mutex> lock(mu);
        for (;;) {
            reap_dead_locked();
            for (auto& up : workers) {
                if (!up->busy) {
                    up->busy = true;
                    return up.get();
                }
            }
            if (workers.size() < cfg.workers) {
                auto nw = spawn_locked();
                if (!nw) return nullptr;
                workers.push_back(std::move(nw));
                workers.back()->busy = true;
                return workers.back().get();
            }
            if (std::chrono::steady_clock::now() >= deadline) return nullptr;
            cv.wait_until(lock, deadline);
        }
    }

    void drop_worker(FrontWorkerProcess* target) {
        std::unique_ptr<FrontWorkerProcess> dead;
        {
            std::lock_guard<std::mutex> lock(mu);
            for (auto it = workers.begin(); it != workers.end(); ++it) {
                if (it->get() == target) {
                    dead = std::move(*it);
                    workers.erase(it);
                    break;
                }
            }
            cv.notify_all();
        }
        if (dead) destroy_front_worker(*dead);
    }

    std::string front_path;
    FrontServerConfig cfg;
    HANDLE job = nullptr;
    std::mutex mu;
    std::condition_variable cv;
    std::vector<std::unique_ptr<FrontWorkerProcess>> workers;
};

std::mutex g_front_pool_mu;
std::shared_ptr<FrontWorkerPool> g_front_pool;
std::string g_front_pool_key;

bool front_worker_eligible(const std::string& front_path, const std::vector<std::string>& cmd) {
    if (!tool_env::get_bool(tool_env::EnvVar::FRONT_SERVER)) return false;
    if (front_path.empty() || cmd.empty()) return false;
    if (ends_with(lower_ascii(front_path), ".py")) return false;
    if (!file_exists(front_path)) return false;
    if (lower_ascii(cmd[0]) != lower_ascii(front_path)) return false;
    bool has_cpu = false;
    for (size_t i = 1; i < cmd.size(); ++i) {
        if (cmd[i] == "--cpu") has_cpu = true;
        if (cmd[i] == "--emit-pch" || cmd[i] == "emit-pch") return false;
    }
    return has_cpu;
}

}  // namespace

bool front_server_enabled() {
    return tool_env::get_bool(tool_env::EnvVar::FRONT_SERVER);
}

long long front_server_reserved_mb() {
    if (!front_server_enabled()) return 0;
    const FrontServerConfig cfg = front_server_config();
    const long long total_cache_mb =
        static_cast<long long>(cfg.cache_mb) * static_cast<long long>(cfg.workers);
    const long long scratch_per_worker =
        std::min<long long>(static_cast<long long>(cfg.mem_mb), 256);
    return total_cache_mb +
           scratch_per_worker * static_cast<long long>(cfg.workers);
}

RunResult run_front_cpu_tool(const std::string& front_path, const std::vector<std::string>& cmd,
                             double timeout, const char* profile_label) {
    if (front_worker_eligible(front_path, cmd)) {
        const FrontServerConfig cfg = front_server_config();
        const std::string key = lower_ascii(front_path) + "|" + cfg.key();
        std::shared_ptr<FrontWorkerPool> pool;
        {
            std::lock_guard<std::mutex> lock(g_front_pool_mu);
            if (!g_front_pool || g_front_pool_key != key) {
                g_front_pool = std::make_shared<FrontWorkerPool>(front_path, cfg);
                g_front_pool_key = key;
            }
            pool = g_front_pool;
        }
        if (pool) {
            RunResult result;
            if (pool->try_run(cmd, timeout, profile_label, result)) return result;
        }
    }
    return run_tool(cmd, timeout, profile_label);
}

static std::string strip_show_include_notes(const std::string& text) {
    std::string out;
    size_t start = 0;
    while (start < text.size()) {
        size_t nl = text.find('\n', start);
        size_t end = nl == std::string::npos ? text.size() : nl;
        std::string line = text.substr(start, end - start);
        if (lower_ascii(line).find("including file:") == std::string::npos) {
            size_t copy_end = nl == std::string::npos ? end : nl + 1;
            out.append(text, start, copy_end - start);
        }
        if (nl == std::string::npos) break;
        start = nl + 1;
    }
    return out;
}

void forward_cl_output(const RunResult& result, bool include_show_notes) {
    const std::string out =
        include_show_notes ? result.out : strip_show_include_notes(result.out);
    const std::string err =
        include_show_notes ? result.err : strip_show_include_notes(result.err);
    if (!out.empty()) {
        std::fwrite(out.data(), 1, out.size(), stdout);
        std::fflush(stdout);
    }
    if (!err.empty()) {
        std::fwrite(err.data(), 1, err.size(), stderr);
        std::fflush(stderr);
    }
}

void emit_show_includes(const std::string& log) {
    for (const std::string& line : split_lines(log)) {
        if (lower_ascii(line).find("including file:") != std::string::npos) {
            std::string out = rstrip_ws(line);
            std::fwrite(out.data(), 1, out.size(), stdout);
            std::fputc('\n', stdout);
            std::fflush(stdout);
        }
    }
}

}  // namespace drv
