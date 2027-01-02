#include "daemon.h"

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <aclapi.h>
#include <sddl.h>

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cwchar>
#include <map>
#include <optional>
#include <set>
#include <string>
#include <utility>
#include <vector>

#include "depfile.h"
#include "obj_cache.h"
#include "options.h"
#include "process.h"
#include "state.h"
#include "tool_env.h"
#include "util.h"

#pragma comment(lib, "advapi32.lib")

namespace drv {
namespace {

constexpr uint32_t kDaemonProtocolVersion = 1;
constexpr DWORD kDaemonTransferTimeoutMs = 10000;
constexpr DWORD kDaemonIdleMs = 120000;
constexpr DWORD kDaemonStartWaitMs = 3000;
constexpr size_t kDaemonMaxMessage = 16u << 20;

bool wide_starts_with_ci(const wchar_t* text, const wchar_t* prefix) {
    while (*prefix) {
        wchar_t a = *text++;
        wchar_t b = *prefix++;
        if (a >= L'A' && a <= L'Z') a = static_cast<wchar_t>(a + (L'a' - L'A'));
        if (b >= L'A' && b <= L'Z') b = static_cast<wchar_t>(b + (L'a' - L'A'));
        if (a != b) return false;
    }
    return true;
}

std::map<std::string, std::optional<std::string>> snapshot_managed_env() {
    std::map<std::string, std::optional<std::string>> out;
    for (const std::string& name : tool_env::managed_env_names()) {
        out[name] = getenv_opt(name.c_str());
    }
    const std::wstring prefix = wide_from_utf8(tool_env::env_prefix());
    LPWCH block = GetEnvironmentStringsW();
    if (!block) return out;
    for (LPWCH p = block; *p;) {
        size_t len = std::wcslen(p);
        std::wstring entry(p, len);
        p += len + 1;
        if (entry.empty() || entry[0] == L'=') continue;
        if (!wide_starts_with_ci(entry.c_str(), prefix.c_str())) continue;
        size_t eq = entry.find(L'=');
        if (eq == std::wstring::npos) continue;
        std::string name = utf8_from_wide(entry.substr(0, eq));
        if (!name.empty()) out[name] = utf8_from_wide(entry.substr(eq + 1));
    }
    FreeEnvironmentStringsW(block);
    return out;
}

bool set_managed_env(const std::string& name, const std::optional<std::string>& value) {
    std::wstring wname = wide_from_utf8(name);
    std::wstring wvalue;
    if (value.has_value()) wvalue = wide_from_utf8(*value);
    const wchar_t* wvalue_ptr = value.has_value() ? wvalue.c_str() : nullptr;
    const wchar_t* wcrt_value = value.has_value() ? wvalue.c_str() : L"";
    BOOL win_ok = SetEnvironmentVariableW(wname.c_str(), wvalue_ptr);
    errno_t crt_ok = _wputenv_s(wname.c_str(), wcrt_value);
    return win_ok != FALSE && crt_ok == 0;
}

std::wstring current_user_sid() {
    HANDLE token = nullptr;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) return std::wstring();
    alignas(TOKEN_USER) unsigned char buf[512] = {};
    DWORD needed = 0;
    std::wstring out;
    if (GetTokenInformation(token, TokenUser, buf, sizeof(buf), &needed)) {
        TOKEN_USER* user = reinterpret_cast<TOKEN_USER*>(buf);
        LPWSTR sid = nullptr;
        if (ConvertSidToStringSidW(user->User.Sid, &sid)) {
            out = sid;
            LocalFree(sid);
        }
    }
    CloseHandle(token);
    return out;
}

std::wstring exe_path_w() {
    wchar_t buf[32768];
    DWORD n = GetModuleFileNameW(nullptr, buf, 32768);
    if (n == 0 || n >= 32768) return std::wstring();
    return std::wstring(buf, n);
}

const std::wstring& daemon_instance_name() {
    static const std::wstring name = []() -> std::wstring {
        std::wstring exe = exe_path_w();
        WIN32_FILE_ATTRIBUTE_DATA attr{};
        GetFileAttributesExW(exe.c_str(), GetFileExInfoStandard, &attr);
        DWORD session = 0;
        ProcessIdToSessionId(GetCurrentProcessId(), &session);
        unsigned long long size = (static_cast<unsigned long long>(attr.nFileSizeHigh) << 32) |
                                  static_cast<unsigned long long>(attr.nFileSizeLow);
        unsigned long long stamp =
            (static_cast<unsigned long long>(attr.ftLastWriteTime.dwHighDateTime) << 32) |
            static_cast<unsigned long long>(attr.ftLastWriteTime.dwLowDateTime);
        std::string exe_sha = sha256_file_hex(utf8_from_wide(exe));
        std::wstring key = current_user_sid() + L"|" + std::to_wstring(session) + L"|" +
                           wide_from_utf8(tool_env::tool_name()) + L"|" + exe +
                           L"|" + std::to_wstring(size) + L"|" + std::to_wstring(stamp) + L"|" +
                           wide_from_utf8(exe_sha) + L"|" + std::to_wstring(kDaemonProtocolVersion);
        std::string utf8 = utf8_from_wide(key);
        unsigned long long h = 14695981039346656037ull;
        for (unsigned char c : utf8) h = (h ^ c) * 1099511628211ull;
        char hex[32];
        std::snprintf(hex, sizeof(hex), "%016llx", h);
        return std::wstring(L"driver-warm-") + wide_from_utf8(hex);
    }();
    return name;
}

const std::wstring& daemon_pipe_name() {
    static const std::wstring name = L"\\\\.\\pipe\\" + daemon_instance_name();
    return name;
}

const std::wstring& daemon_mutex_name() {
    static const std::wstring name = L"Local\\" + daemon_instance_name() + L"-mutex";
    return name;
}

struct OwnerOnly {
    SECURITY_ATTRIBUTES sa{sizeof(SECURITY_ATTRIBUTES), nullptr, FALSE};
    bool ok = false;

    OwnerOnly() {
        std::wstring sid = current_user_sid();
        if (sid.empty()) return;
        std::wstring sddl = L"O:" + sid + L"D:P(A;;GA;;;" + sid + L")";
        ok = ConvertStringSecurityDescriptorToSecurityDescriptorW(
                 sddl.c_str(), SDDL_REVISION_1, &sa.lpSecurityDescriptor, nullptr) != FALSE;
    }
    ~OwnerOnly() {
        if (sa.lpSecurityDescriptor) LocalFree(sa.lpSecurityDescriptor);
    }
};

bool owned_by_us(HANDLE h) {
    PSID owner = nullptr;
    PSECURITY_DESCRIPTOR sd = nullptr;
    if (GetSecurityInfo(h, SE_KERNEL_OBJECT, OWNER_SECURITY_INFORMATION, &owner, nullptr, nullptr,
                        nullptr, &sd) != ERROR_SUCCESS) {
        return false;
    }
    LPWSTR sid = nullptr;
    bool same = false;
    if (ConvertSidToStringSidW(owner, &sid)) {
        same = current_user_sid() == sid;
        LocalFree(sid);
    }
    if (sd) LocalFree(sd);
    return same;
}

bool transfer(HANDLE h, void* data, size_t n, bool write, DWORD timeout) {
    HANDLE ev = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (!ev) return false;
    char* p = static_cast<char*>(data);
    bool ok = true;
    while (n > 0 && ok) {
        OVERLAPPED ov{};
        ov.hEvent = ev;
        DWORD part = static_cast<DWORD>(n < (1u << 20) ? n : (1u << 20));
        DWORD done = 0;
        BOOL now = write ? WriteFile(h, p, part, nullptr, &ov)
                         : ReadFile(h, p, part, nullptr, &ov);
        if (!now && GetLastError() != ERROR_IO_PENDING) {
            ok = false;
            break;
        }
        if (WaitForSingleObject(ev, timeout) != WAIT_OBJECT_0) CancelIoEx(h, &ov);
        ok = GetOverlappedResult(h, &ov, &done, TRUE) && done > 0;
        p += done;
        n -= done;
    }
    CloseHandle(ev);
    return ok;
}

bool write_frame(HANDLE h, const std::string& s, DWORD timeout) {
    if (s.size() > kDaemonMaxMessage) return false;
    uint32_t n = static_cast<uint32_t>(s.size());
    return transfer(h, &n, sizeof(n), true, timeout) &&
           (n == 0 || transfer(h, const_cast<char*>(s.data()), n, true, timeout));
}

bool read_frame(HANDLE h, std::string& s, DWORD timeout) {
    uint32_t n = 0;
    if (!transfer(h, &n, sizeof(n), false, timeout) || n > kDaemonMaxMessage) return false;
    s.resize(n);
    return n == 0 || transfer(h, &s[0], n, false, timeout);
}

bool spawn_daemon() {
    std::wstring exe = exe_path_w();
    if (exe.empty()) return false;
    std::wstring cmdline = L"\"" + exe + L"\" --internal-daemon";
    std::vector<wchar_t> cmd(cmdline.begin(), cmdline.end());
    cmd.push_back(L'\0');
    std::wstring cwd = wide_from_utf8(temp_dir());
    STARTUPINFOW si{};
    si.cb = sizeof(si);
    PROCESS_INFORMATION pi{};
    const DWORD flags = CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP;
    BOOL ok = CreateProcessW(exe.c_str(), cmd.data(), nullptr, nullptr, FALSE,
                             flags | CREATE_BREAKAWAY_FROM_JOB, nullptr, cwd.c_str(), &si, &pi);
    if (!ok) {
        ok = CreateProcessW(exe.c_str(), cmd.data(), nullptr, nullptr, FALSE, flags, nullptr,
                            cwd.c_str(), &si, &pi);
    }
    if (!ok) return false;
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    return true;
}

HANDLE connect_pipe(bool wait_for_start, DWORD wait_ms) {
    ULONGLONG deadline = GetTickCount64() + wait_ms;
    while (true) {
        HANDLE h = CreateFileW(daemon_pipe_name().c_str(), GENERIC_READ | GENERIC_WRITE, 0,
                               nullptr, OPEN_EXISTING,
                               FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT |
                                   SECURITY_IDENTIFICATION,
                               nullptr);
        if (h != INVALID_HANDLE_VALUE) {
            if (owned_by_us(h)) return h;
            CloseHandle(h);
            return INVALID_HANDLE_VALUE;
        }
        DWORD err = GetLastError();
        ULONGLONG now = GetTickCount64();
        if (err == ERROR_PIPE_BUSY) {
            if (now >= deadline) return INVALID_HANDLE_VALUE;
            DWORD remain = static_cast<DWORD>(std::min<ULONGLONG>(deadline - now, 1000));
            if (!WaitNamedPipeW(daemon_pipe_name().c_str(), remain)) {
                if (GetLastError() != ERROR_SEM_TIMEOUT) return INVALID_HANDLE_VALUE;
            }
            continue;
        }
        if (wait_for_start && (err == ERROR_FILE_NOT_FOUND || err == ERROR_PIPE_NOT_CONNECTED) &&
            now < deadline) {
            Sleep(20);
            continue;
        }
        return INVALID_HANDLE_VALUE;
    }
}

enum class DaemonCallStatus { PreSendFailure, PostSendFailure, Response };

DaemonCallStatus call_daemon(const JsonValue& request, JsonValue& response, bool allow_start,
                             std::string* detail = nullptr) {
    auto post_fail = [&](const char* why) {
        if (detail) *detail = why;
        return DaemonCallStatus::PostSendFailure;
    };
    HANDLE h = connect_pipe(false, 0);
    if (h == INVALID_HANDLE_VALUE) {
        if (!allow_start || !spawn_daemon()) return DaemonCallStatus::PreSendFailure;
        h = connect_pipe(true, kDaemonStartWaitMs);
        if (h == INVALID_HANDLE_VALUE) return DaemonCallStatus::PreSendFailure;
    }
    const std::string payload = request.dump(true);
    if (payload.size() > kDaemonMaxMessage) {
        CloseHandle(h);
        return DaemonCallStatus::PreSendFailure;
    }
    if (!write_frame(h, payload, kDaemonTransferTimeoutMs)) {
        CloseHandle(h);
        return post_fail("write timeout or error");
    }
    std::string text;
    if (!read_frame(h, text, kDaemonTransferTimeoutMs)) {
        CloseHandle(h);
        return post_fail("response timeout or pipe error");
    }
    char ack = 1;
    transfer(h, &ack, 1, true, 2000); // best effort: the daemon has already committed its work
    CloseHandle(h);
    auto parsed = JsonValue::parse(text);
    if (!parsed || !parsed->is_object()) return post_fail("malformed response");
    response = std::move(*parsed);
    return DaemonCallStatus::Response;
}

bool json_int(const JsonValue& obj, const char* key, int& out) {
    const JsonValue* v = obj.get(key);
    if (!v) return false;
    if (v->is_int()) {
        out = static_cast<int>(v->i);
        return true;
    }
    if (v->type == JsonValue::Type::Double) {
        out = static_cast<int>(v->d);
        return true;
    }
    return false;
}

bool parse_request_env(const JsonValue& value,
                       std::map<std::string, std::optional<std::string>>& env) {
    if (!value.is_object()) return false;
    for (const auto& kv : value.obj) {
        if (kv.second.is_null()) {
            env[kv.first] = std::nullopt;
        } else if (kv.second.is_string()) {
            env[kv.first] = kv.second.s;
        } else {
            return false;
        }
    }
    return true;
}

struct DaemonBaseline {
    std::string cwd;
    std::map<std::string, std::optional<std::string>> env;
};

class EnvCwdGuard {
public:
    explicit EnvCwdGuard(const DaemonBaseline& baseline) : baseline_(baseline) {}
    ~EnvCwdGuard() { restore(); }

    bool apply(const std::map<std::string, std::optional<std::string>>& req_env,
               const std::string& cwd) {
        touched_.clear();
        for (const auto& kv : baseline_.env) touched_.insert(kv.first);
        for (const std::string& name : tool_env::managed_env_names()) touched_.insert(name);
        for (const auto& kv : req_env) touched_.insert(kv.first);
        active_ = true;
        for (const std::string& name : touched_) {
            auto it = req_env.find(name);
            set_managed_env(name, it == req_env.end() ? std::nullopt : it->second);
        }
        cwd_set_ = SetCurrentDirectoryW(wide_from_utf8(cwd).c_str()) != FALSE;
        return cwd_set_;
    }

    void restore() {
        if (!active_) return;
        if (cwd_set_) SetCurrentDirectoryW(wide_from_utf8(baseline_.cwd).c_str());
        for (const std::string& name : touched_) {
            auto it = baseline_.env.find(name);
            set_managed_env(name, it == baseline_.env.end() ? std::nullopt : it->second);
        }
        active_ = false;
        cwd_set_ = false;
    }

private:
    const DaemonBaseline& baseline_;
    std::set<std::string> touched_;
    bool active_ = false;
    bool cwd_set_ = false;
};

JsonValue make_seconds_obj(double total) {
    JsonValue seconds = JsonValue::make_object();
    seconds.set("total", JsonValue::make_number(total));
    seconds.set("gpu", JsonValue::make_number(0.0));
    seconds.set("preprocess", JsonValue::make_number(0.0));
    seconds.set("front", JsonValue::make_number(0.0));
    seconds.set("gpu2exe", JsonValue::make_number(0.0));
    seconds.set("cl", JsonValue::make_number(0.0));
    return seconds;
}

bool handle_hit_request(const std::vector<std::string>& argv, std::string& out_text) {
    Options opts;
    std::vector<std::string> cl_args;
    try {
        auto parsed = parse_driver_args(argv);
        opts = parsed.first;
        cl_args = std::move(parsed.second);
    } catch (const DriverError&) {
        return false;
    }
    if (opts.help || opts.summary || opts.reset_summary || cl_args.empty()) return false;
    if (opts.depfile.has_value() && opts.batch_manifest.has_value()) return false;
    ClInfo cl_info = parse_cl_args(cl_args);
    if (!cl_info.is_compile || cl_info.sources.empty()) return false;
    if (opts.depfile.has_value() && cl_info.sources.size() != 1) return false;
    std::string root = repo_root_from_exe();
    Tools tools = build_tools(opts, root);
    std::vector<std::string> normalized_flags =
        normalize_cl_flags(cl_info.flags, opts.normalize_abi);
    ObjectCacheHook cache(opts, tools, normalized_flags, cl_info.show_includes);
    if (!cache.enabled()) return false;

    struct Item {
        std::string source;
        std::string kind;
        std::string obj;
        std::string obj_abs;
        std::string obj_display;
        std::string tu_display;
        double started = 0.0;
        double ts = 0.0;
    };
    std::vector<Item> items;
    items.reserve(cl_info.sources.size());
    for (const std::string& source : cl_info.sources) {
        Item item;
        item.started = perf_counter();
        item.ts = round3(unix_time());
        item.source = source;
        item.kind = source_kind(source, cl_info);
        item.obj = output_path_for(source, cl_info.out_spec, cl_info.sources.size());
        item.obj_abs = absolute_path(item.obj);
        item.obj_display = display_tu(item.obj);
        item.tu_display = display_tu(source);
        if (!cache.has_cache_hit(item.source, item.kind)) return false;
        items.push_back(std::move(item));
    }

    for (const Item& item : items) {
        std::string parent = dirname(item.obj_abs);
        if (!parent.empty() && !create_dirs(parent)) return false;
        remove_file(item.obj_abs);
    }
    std::vector<ObjCacheHit> hits;
    hits.reserve(items.size());
    for (const Item& item : items) {
        ObjCacheHit hit =
            cache.lookup_restore(item.source, item.kind, item.obj_abs, normalized_flags,
                                 cl_info.show_includes);
        if (!hit.hit) return false;
        hits.push_back(std::move(hit));
    }
    if (opts.depfile.has_value()) {
        if (!write_depfile(*opts.depfile, items[0].obj, items[0].source, hits[0].deps)) {
            return false;
        }
    }
    std::string state_file = resolve_state_file(opts);
    for (size_t i = 0; i < items.size(); ++i) {
        const Item& item = items[i];
        JsonValue record = JsonValue::make_object();
        record.set("key", JsonValue::make_string(normcase_path(item.obj_abs)));
        record.set("tu", JsonValue::make_string(item.tu_display));
        record.set("kind", JsonValue::make_string(item.kind));
        record.set("obj", JsonValue::make_string(item.obj_display));
        record.set("cache_hit", JsonValue::make_bool(true));
        record.set("ts", JsonValue::make_number(item.ts));
        record.set("route", JsonValue::make_string("cached_obj"));
        record.set("status", JsonValue::make_string("CACHE_HIT"));
        record.set("reason", JsonValue::make_string("object_cache"));
        record.set("seconds",
                   make_seconds_obj(round3(perf_counter() - item.started)));
        append_record(state_file, record);
        if (cl_info.show_includes) {
            for (const std::string& note : hits[i].include_notes) {
                out_text += note;
                out_text.push_back('\n');
            }
        }
    }
    return true;
}

JsonValue base_response(const char* status) {
    JsonValue resp = JsonValue::make_object();
    resp.set("v", JsonValue::make_int(kDaemonProtocolVersion));
    resp.set("status", JsonValue::make_string(status));
    return resp;
}

JsonValue process_request(const std::string& text, const DaemonBaseline& baseline, bool& stop) {
    JsonValue resp = base_response("error");
    stop = false;
    auto parsed = JsonValue::parse(text);
    if (!parsed || !parsed->is_object()) return resp;
    const JsonValue& request = *parsed;
    int version = 0;
    if (!json_int(request, "v", version) || version != kDaemonProtocolVersion) return resp;
    const JsonValue* op_field = request.get("op");
    if (!op_field || !op_field->is_string()) return resp;
    if (op_field->s == "stop") {
        stop = true;
        return base_response("stopped");
    }
    if (op_field->s == "status") return base_response("ok");
    if (op_field->s != "hit") return base_response("miss");

    const JsonValue* cwd_field = request.get("cwd");
    const JsonValue* argv_field = request.get("argv");
    const JsonValue* env_field = request.get("env");
    if (!cwd_field || !cwd_field->is_string() || !argv_field || !argv_field->is_array() ||
        !env_field || !env_field->is_object()) {
        return base_response("miss");
    }
    std::vector<std::string> argv;
    for (const JsonValue& value : argv_field->arr) {
        if (!value.is_string()) return base_response("miss");
        argv.push_back(value.s);
    }
    std::map<std::string, std::optional<std::string>> req_env;
    if (!parse_request_env(*env_field, req_env)) return base_response("miss");
    EnvCwdGuard guard(baseline);
    if (!guard.apply(req_env, cwd_field->s)) return base_response("miss");
    std::string out_text;
    if (!handle_hit_request(argv, out_text)) return base_response("miss");
    JsonValue ok = base_response("hit");
    ok.set("rc", JsonValue::make_int(0));
    ok.set("stdout", JsonValue::make_string(out_text));
    ok.set("stderr", JsonValue::make_string(""));
    return ok;
}

HANDLE g_pipe = INVALID_HANDLE_VALUE;
HANDLE g_listen_event = nullptr;
OVERLAPPED g_listen_ov{};
bool g_listen_io = false;

bool start_listen(OwnerOnly& access, bool first) {
    if (g_pipe != INVALID_HANDLE_VALUE) return true;
    DWORD open_mode = PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED;
    if (first) open_mode |= FILE_FLAG_FIRST_PIPE_INSTANCE;
    g_pipe = CreateNamedPipeW(daemon_pipe_name().c_str(), open_mode,
                              PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT |
                                  PIPE_REJECT_REMOTE_CLIENTS,
                              PIPE_UNLIMITED_INSTANCES, 1 << 16, 1 << 16, 0, &access.sa);
    if (g_pipe == INVALID_HANDLE_VALUE) return false;
    ResetEvent(g_listen_event);
    ZeroMemory(&g_listen_ov, sizeof(g_listen_ov));
    g_listen_ov.hEvent = g_listen_event;
    BOOL ok = ConnectNamedPipe(g_pipe, &g_listen_ov);
    if (ok) {
        g_listen_io = false;
        SetEvent(g_listen_event);
        return true;
    }
    DWORD err = GetLastError();
    if (err == ERROR_IO_PENDING) {
        g_listen_io = true;
        return true;
    }
    if (err == ERROR_PIPE_CONNECTED) {
        g_listen_io = false;
        SetEvent(g_listen_event);
        return true;
    }
    CloseHandle(g_pipe);
    g_pipe = INVALID_HANDLE_VALUE;
    g_listen_io = false;
    return false;
}

int wait_listen(DWORD timeout) {
    if (g_pipe == INVALID_HANDLE_VALUE) return -1;
    DWORD wr = WaitForSingleObject(g_listen_event, timeout);
    if (wr == WAIT_TIMEOUT) return 0;
    if (wr != WAIT_OBJECT_0) return -1;
    if (g_listen_io) {
        DWORD n = 0;
        if (!GetOverlappedResult(g_pipe, &g_listen_ov, &n, FALSE)) {
            if (GetLastError() != ERROR_PIPE_CONNECTED) return -1;
        }
        g_listen_io = false;
    }
    return 1;
}

HANDLE take_connected_client() {
    HANDLE client = g_pipe;
    g_pipe = INVALID_HANDLE_VALUE;
    g_listen_io = false;
    ResetEvent(g_listen_event);
    return client;
}

void answer_pipe(HANDLE pipe, const JsonValue& response) {
    if (pipe == INVALID_HANDLE_VALUE) return;
    if (write_frame(pipe, response.dump(true), kDaemonTransferTimeoutMs)) {
        char ack = 0;
        transfer(pipe, &ack, 1, false, kDaemonTransferTimeoutMs);
    }
    DisconnectNamedPipe(pipe);
    CloseHandle(pipe);
}

DWORD daemon_idle_ms() {
    std::string raw = trim_copy(tool_env::get_string(tool_env::EnvVar::DRIVER_DAEMON_IDLE_MS));
    if (raw.empty()) return kDaemonIdleMs;
    char* end = nullptr;
    double value = std::strtod(raw.c_str(), &end);
    if (end == raw.c_str() || value < 1000.0 || value > 86400000.0) return kDaemonIdleMs;
    return static_cast<DWORD>(value);
}

int run_server_impl() {
    SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX);
    OwnerOnly access;
    if (!access.ok) return 1;
    HANDLE instance_mutex = CreateMutexW(nullptr, FALSE, daemon_mutex_name().c_str());
    if (!instance_mutex) return 1;
    if (GetLastError() == ERROR_ALREADY_EXISTS) {
        CloseHandle(instance_mutex);
        return 0;
    }
    g_listen_event = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (!g_listen_event) {
        CloseHandle(instance_mutex);
        return 1;
    }
    bool first_ok = false;
    for (int tries = 0; tries < 250; ++tries) {
        if (start_listen(access, true)) {
            first_ok = true;
            break;
        }
        Sleep(20);
    }
    if (!first_ok) {
        CloseHandle(g_listen_event);
        CloseHandle(instance_mutex);
        return 1;
    }
    DaemonBaseline baseline;
    baseline.cwd = current_dir();
    baseline.env = snapshot_managed_env();
    const DWORD idle_ms = daemon_idle_ms();
    auto ensure_listen = [&]() -> bool {
        if (g_pipe != INVALID_HANDLE_VALUE) return true;
        for (int tries = 0; tries < 50; ++tries) {
            if (start_listen(access, false)) return true;
            Sleep(10);
        }
        return false;
    };
    int rc = 0;
    while (true) {
        if (g_pipe == INVALID_HANDLE_VALUE && !ensure_listen()) {
            rc = 1;
            break;
        }
        int got = wait_listen(idle_ms);
        if (got == 0) break;
        if (got < 0) {
            if (g_pipe != INVALID_HANDLE_VALUE) CloseHandle(g_pipe);
            g_pipe = INVALID_HANDLE_VALUE;
            g_listen_io = false;
            if (!ensure_listen()) {
                rc = 1;
                break;
            }
            continue;
        }
        HANDLE client = take_connected_client();
        ensure_listen();
        std::string request_text;
        bool stop = false;
        JsonValue response;
        if (read_frame(client, request_text, kDaemonTransferTimeoutMs)) {
            try {
                response = process_request(request_text, baseline, stop);
            } catch (...) {
                response = base_response("error");
            }
        } else {
            response = base_response("error");
        }
        answer_pipe(client, response);
        if (stop) break;
    }
    if (g_pipe != INVALID_HANDLE_VALUE) {
        CloseHandle(g_pipe);
        g_pipe = INVALID_HANDLE_VALUE;
    }
    if (g_listen_event) CloseHandle(g_listen_event);
    g_listen_event = nullptr;
    CloseHandle(instance_mutex);
    return rc;
}

}  // namespace

bool driver_daemon_disabled() {
    return !tool_env::get_bool(tool_env::EnvVar::DRIVER_DAEMON);
}

int driver_daemon_server_main() {
    if (driver_daemon_disabled()) return -1;
    return run_server_impl();
}

int driver_daemon_try_client(int argc, wchar_t** wargv) {
    if (driver_daemon_disabled()) return -1;
    if (argc < 2) return -1;
    if (tool_env::is_disabled(tool_env::EnvVar::OBJ_CACHE)) return -1;
    bool has_compile = false;
    for (int i = 1; i < argc; ++i) {
        std::string arg = lower_ascii(utf8_from_wide(wargv[i]));
        if (arg == "--no-obj-cache" || arg == "--help" || arg == "-h" || arg == "--summary" ||
            arg == "--reset-summary" || starts_with(arg, "--internal-daemon")) {
            return -1;
        }
        if (arg == "/c" || arg == "-c") has_compile = true;
    }
    if (!has_compile) return -1;
    JsonValue request = JsonValue::make_object();
    request.set("v", JsonValue::make_int(kDaemonProtocolVersion));
    request.set("op", JsonValue::make_string("hit"));
    request.set("cwd", JsonValue::make_string(current_dir()));
    JsonValue argv = JsonValue::make_array();
    for (int i = 1; i < argc; ++i) argv.push(JsonValue::make_string(utf8_from_wide(wargv[i])));
    request.set("argv", std::move(argv));
    std::map<std::string, std::optional<std::string>> env = snapshot_managed_env();
    JsonValue env_json = JsonValue::make_object();
    for (const auto& kv : env) {
        env_json.set(kv.first, kv.second.has_value() ? JsonValue::make_string(*kv.second)
                                                     : JsonValue::make_null());
    }
    request.set("env", std::move(env_json));
    JsonValue response;
    std::string call_detail;
    const DaemonCallStatus call = call_daemon(request, response, true, &call_detail);
    if (call == DaemonCallStatus::PreSendFailure) return -1; // safe fallback to the in-process driver
    if (call == DaemonCallStatus::PostSendFailure) {
        std::fprintf(stderr,
                     "gpu2exe-driver: resident daemon request failed after being sent (%s); "
                     "not retrying in-process to avoid duplicate output/state commits. "
                     "Check --internal-daemon-status or set the configured DRIVER_DAEMON "
                     "variable to 0 and retry.\n",
                     call_detail.empty() ? "unknown error" : call_detail.c_str());
        return 1;
    }
    const JsonValue* status = response.get("status");
    if (!status || !status->is_string()) {
        std::fprintf(stderr,
                     "gpu2exe-driver: invalid resident daemon response after request was sent; "
                     "not retrying in-process\n");
        return 1;
    }
    if (status->s == "miss" || status->s == "error") return -1; // explicit refusal: safe in-process fallback
    if (status->s != "hit") {
        std::fprintf(stderr, "gpu2exe-driver: unexpected resident daemon status '%s'; "
                             "not retrying in-process\n", status->s.c_str());
        return 1;
    }
    int rc = 0;
    json_int(response, "rc", rc);
    const JsonValue* out = response.get("stdout");
    if (out && out->is_string() && !out->s.empty()) {
        std::fwrite(out->s.data(), 1, out->s.size(), stdout);
        std::fflush(stdout);
    }
    const JsonValue* err = response.get("stderr");
    if (err && err->is_string() && !err->s.empty()) {
        std::fwrite(err->s.data(), 1, err->s.size(), stderr);
        std::fflush(stderr);
    }
    return rc;
}

int driver_daemon_stop() {
    JsonValue request = JsonValue::make_object();
    request.set("v", JsonValue::make_int(kDaemonProtocolVersion));
    request.set("op", JsonValue::make_string("stop"));
    JsonValue response;
    if (call_daemon(request, response, false) != DaemonCallStatus::Response) return 0;
    const JsonValue* status = response.get("status");
    return status && status->is_string() && status->s == "stopped" ? 0 : 1;
}

int driver_daemon_status() {
    JsonValue request = JsonValue::make_object();
    request.set("v", JsonValue::make_int(kDaemonProtocolVersion));
    request.set("op", JsonValue::make_string("status"));
    JsonValue response;
    if (call_daemon(request, response, false) != DaemonCallStatus::Response) return 1;
    const JsonValue* status = response.get("status");
    return status && status->is_string() && status->s == "ok" ? 0 : 1;
}

}  // namespace drv
