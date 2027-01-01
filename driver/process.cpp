#include "process.h"

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <thread>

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

std::string repo_root_from_exe() {
    std::string env_root = getenv_str("GPU2EXE_ROOT");
    if (!env_root.empty()) return absolute_path(env_root);
    wchar_t buf[32768];
    DWORD n = GetModuleFileNameW(nullptr, buf, 32768);
    if (n == 0 || n >= 32768) return current_dir();
    std::string exe = utf8_from_wide(std::wstring(buf, n));
    std::string dir = dirname(exe);
    std::string parent = dirname(dir);
    if (lower_ascii(basename(dir)) == "build" && !parent.empty()) return parent;
    return dir;
}

std::string python_interpreter() {
    std::string value = getenv_str("GPU2EXE_PYTHON");
    if (!value.empty()) return value;
    return "python";
}

std::string toolchain_tool_name() {
    std::string value = trim_copy(getenv_str("GPU2EXE_TOOL_NAME"));
    return value.empty() ? "gpu2exe" : value;
}

std::string toolchain_exe_name() {
    std::string value = trim_copy(getenv_str("GPU2EXE_EXE_NAME"));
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
        std::string candidate = join_path(root, normalized_rel);
        if (file_exists(candidate)) return candidate;
    }
    for (const std::string& name : path_names) {
        auto found = resolve_which(name);
        if (found) return found;
    }
    return std::nullopt;
}

Tools build_tools(const Options& opts, const std::string& root) {
    std::string exe_name = toolchain_exe_name();
    std::string exe_stem = stem(exe_name);
    Tools tools;
    tools.gpu2exe = resolve_tool(opts.gpu2exe, {"GPU2EXE", "GPU2EXE_EXE"},
                                 {"build/" + exe_name, exe_name}, {exe_name, exe_stem}, root);
    tools.front = resolve_tool(opts.front, {"GPU2EXE_FRONT", "GPU2EXE_FRONT_EXE"},
                               {"build/front.cpu.exe", "front.cpu.exe"},
                               {"front.cpu.exe", "front.cpu"}, root);
    tools.front_gpu = resolve_tool(
        opts.front_gpu,
        {"GPU2EXE_FRONT_GPU", "GPU2EXE_GPU_FRONT_EXE", "GPU2EXE_GPU_FRONT"},
        {"build/front.exe", "front.exe"}, {"front.exe", "front"}, root);
    tools.cl = resolve_tool(opts.cl, {"GPU2EXE_CL", "GPU2EXE_CL_EXE"}, {}, {"cl.exe", "cl"}, root);
    return tools;
}

std::vector<std::string> tool_command(const std::string& path) {
    if (ends_with(lower_ascii(path), ".py")) {
        return {python_interpreter(), path};
    }
    return {path};
}

static std::string quote_arg_windows(const std::string& arg) {
    if (arg.empty()) return "\"\"";
    bool need_quote = arg.find(' ') != std::string::npos || arg.find('\t') != std::string::npos;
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

static std::string build_command_line(const std::vector<std::string>& cmd) {
    std::string out;
    for (size_t i = 0; i < cmd.size(); ++i) {
        if (i > 0) out.push_back(' ');
        out += quote_arg_windows(cmd[i]);
    }
    return out;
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

RunResult run_tool(const std::vector<std::string>& cmd, double timeout) {
    RunResult result;
    result.cmd = cmd;
    double start = perf_counter();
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

    std::wstring cmdline_w = wide_from_utf8(build_command_line(cmd));
    std::vector<wchar_t> cmdline_buf(cmdline_w.begin(), cmdline_w.end());
    cmdline_buf.push_back(L'\0');

    STARTUPINFOW si;
    ZeroMemory(&si, sizeof(si));
    si.cb = sizeof(si);
    si.dwFlags = STARTF_USESTDHANDLES;
    HANDLE std_in = GetStdHandle(STD_INPUT_HANDLE);
    si.hStdInput = (std_in == nullptr || std_in == INVALID_HANDLE_VALUE) ? nullptr : std_in;
    si.hStdOutput = out_write;
    si.hStdError = err_write;
    PROCESS_INFORMATION pi;
    ZeroMemory(&pi, sizeof(pi));
    BOOL ok = CreateProcessW(nullptr, cmdline_buf.data(), nullptr, nullptr, TRUE, 0, nullptr,
                             nullptr, &si, &pi);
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
        info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if (!SetInformationJobObject(job, JobObjectExtendedLimitInformation, &info, sizeof(info)) ||
            !AssignProcessToJobObject(job, pi.hProcess)) {
            CloseHandle(job);
            job = nullptr;
        }
    }

    std::string out_bytes;
    std::string err_bytes;
    std::thread out_reader([&]() {
        char buf[8192];
        DWORD got = 0;
        while (ReadFile(out_read, buf, sizeof(buf), &got, nullptr) && got > 0) {
            out_bytes.append(buf, got);
        }
    });
    std::thread err_reader([&]() {
        char buf[8192];
        DWORD got = 0;
        while (ReadFile(err_read, buf, sizeof(buf), &got, nullptr) && got > 0) {
            err_bytes.append(buf, got);
        }
    });

    DWORD wait = WaitForSingleObject(pi.hProcess, timeout_to_ms(timeout));
    bool timed_out = false;
    if (wait == WAIT_TIMEOUT) {
        timed_out = true;
        if (job) TerminateJobObject(job, 1);
        else TerminateProcess(pi.hProcess, 1);
        WaitForSingleObject(pi.hProcess, INFINITE);
    }
    DWORD exit_code = 0;
    GetExitCodeProcess(pi.hProcess, &exit_code);
    out_reader.join();
    err_reader.join();
    CloseHandle(out_read);
    CloseHandle(err_read);
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    if (job) CloseHandle(job);

    result.timed_out = timed_out;
    result.rc = timed_out ? -1 : static_cast<int>(static_cast<unsigned int>(exit_code));
    // Python subprocess text=True reads through TextIOWrapper with universal newlines.
    auto normalize_newlines = [](std::string s) {
        std::string out;
        out.reserve(s.size());
        for (size_t i = 0; i < s.size(); ++i) {
            if (s[i] == '\r') {
                if (i + 1 < s.size() && s[i + 1] == '\n') ++i;
                out.push_back('\n');
            } else {
                out.push_back(s[i]);
            }
        }
        return out;
    };
    result.out = normalize_newlines(out_bytes);
    result.err = normalize_newlines(err_bytes);
    result.log = result.out + result.err;
    result.seconds = perf_counter() - start;
    return result;
}

class GpuGuard {
public:
    GpuGuard(const std::string& tool_path, bool enabled, const std::string& root) {
        if (!enabled) return;
        if (getenv_str("GPU2EXE_GUARD_HELD") == "1") return;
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

void forward_cl_output(const RunResult& result) {
    if (!result.out.empty()) {
        std::fwrite(result.out.data(), 1, result.out.size(), stdout);
        std::fflush(stdout);
    }
    if (!result.err.empty()) {
        std::fwrite(result.err.data(), 1, result.err.size(), stderr);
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
