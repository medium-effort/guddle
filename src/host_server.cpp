#include "host_server.hpp"
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <aclapi.h>
#include <sddl.h>
#include <atomic>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <io.h>
#include <vector>
#include "platform_stat.hpp"
#include "../driver/tool_env.h"

#if __has_include("build_info.h")
#include "build_info.h"
#endif
#ifndef TOOL_BUILD_COMMIT
#define TOOL_BUILD_COMMIT "unknown"
#endif
#ifndef TOOL_BUILD_DIRTY
#define TOOL_BUILD_DIRTY 0
#endif

#pragma comment(lib, "advapi32.lib")

namespace host_server {
namespace {

constexpr unsigned long long IDLE_MS = 15ULL * 60ULL * 1000ULL; // manual --server-start idle stop
constexpr DWORD MESSAGE_MS = 10 * 1000;      // a command must send its request, and read the answer, in this time
constexpr DWORD START_MS = 30 * 1000;
constexpr uint32_t MAX_MESSAGE = 256u << 20;

HANDLE g_pipe = INVALID_HANDLE_VALUE;        // background process only: current listening pipe instance
HANDLE g_listen_event = nullptr;
OVERLAPPED g_listen_ov{};
bool g_listen_io = false;
std::vector<HANDLE> g_active_conns;          // connections the current handler is answering
std::string g_config;                        // startup-scoped config token (inherited by replacements)
unsigned long long g_idle_ms = IDLE_MS;      // this process's idle timeout (inherited by replacements)
int g_microbatch_ms = 0;                     // this process's coalescing window (inherited by replacements)

std::string exe_path() {
    char buf[32768];
    const DWORD n = GetModuleFileNameA(nullptr, buf, sizeof(buf));
    return n < sizeof(buf) ? std::string(buf, n) : std::string();
}

std::string user_sid() {
    HANDLE token = nullptr;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) return {};
    alignas(TOKEN_USER) char buf[512];
    DWORD n = 0;
    std::string r;
    if (GetTokenInformation(token, TokenUser, buf, sizeof(buf), &n)) {
        char* s = nullptr;
        if (ConvertSidToStringSidA(((TOKEN_USER*)buf)->User.Sid, &s)) { r = s; LocalFree(s); }
    }
    CloseHandle(token);
    return r;
}

// A normal program must not be able to use an administrator's process, so those never take part.
bool is_elevated() {
    HANDLE token = nullptr;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) return true;
    TOKEN_ELEVATION e{};
    DWORD n = 0;
    const bool ok = GetTokenInformation(token, TokenElevation, &e, sizeof(e), &n) != 0;
    CloseHandle(token);
    return !ok || e.TokenIsElevated != 0;
}

const std::string& server_tool_name() {
    static const std::string name = drv::tool_env::tool_name();
    return name;
}

std::string hex64(const std::string& key) {
    uint64_t h = 14695981039346656037ull;
    for (unsigned char c : key) h = (h ^ c) * 1099511628211ull;
    char buf[32];
    snprintf(buf, sizeof(buf), "%016llx", (unsigned long long)h);
    return std::string(buf);
}

// The same for all commands of one user, session and build. Build identity covers the tool
// executable and its build manifest so rebuilds and installs never reuse an older server.
const std::string& build_instance_name() {
    static const std::string name = [] {
        const std::string exe = exe_path();
        WIN32_FILE_ATTRIBUTE_DATA a{};
        WIN32_FILE_ATTRIBUTE_DATA m{};
        GetFileAttributesExA(exe.c_str(), GetFileExInfoStandard, &a);
        std::string manifest = exe;
        const size_t slash = manifest.find_last_of("\\/");
        if (slash != std::string::npos) manifest.resize(slash + 1);
        else manifest.clear();
        manifest += "build-manifest.json";
        const bool has_manifest = GetFileAttributesExA(manifest.c_str(), GetFileExInfoStandard, &m) != 0;
        DWORD session = 0;
        ProcessIdToSessionId(GetCurrentProcessId(), &session);
        const std::string manifest_key = has_manifest
            ? std::to_string(m.nFileSizeLow) + "|" + std::to_string(m.ftLastWriteTime.dwHighDateTime) + "|" +
                  std::to_string(m.ftLastWriteTime.dwLowDateTime)
            : std::string("none");
        const std::string& tool = server_tool_name();
        const std::string key = std::string(TOOL_BUILD_COMMIT) + "|" + std::to_string(TOOL_BUILD_DIRTY) + "|" +
                                user_sid() + "|" + std::to_string(session) + "|" + tool + "|" + exe + "|" +
                                std::to_string(a.nFileSizeLow) + "|" + std::to_string(a.ftLastWriteTime.dwHighDateTime) + "|" +
                                std::to_string(a.ftLastWriteTime.dwLowDateTime) + "|" + manifest_key;
        return tool + "-" + hex64(key);
    }();
    return name;
}

// Startup-scoped config is part of the pipe identity. The stop event stays build-scoped so
// --server-stop and replacement stop every configuration of this build.
std::string instance_name(const std::string& config) {
    if (config.empty()) return build_instance_name();
    return server_tool_name() + "-" + hex64(build_instance_name() + "|" + config);
}
std::string pipe_name(const std::string& config) { return "\\\\.\\pipe\\" + instance_name(config); }
std::string stop_event_name() { return "Local\\" + build_instance_name() + "-stop"; }
std::string start_mutex_name() { return "Local\\" + build_instance_name() + "-start"; }

std::string active_config_path() {
    char temp[MAX_PATH + 1] = "";
    GetTempPathA(sizeof(temp), temp);
    return std::string(temp) + build_instance_name() + "-active";
}

std::string read_active_config() {
    std::ifstream in(active_config_path(), std::ios::binary);
    if (!in) return {};
    std::string s;
    std::getline(in, s);
    if (s.empty() || s.size() > 64) return {};
    for (char c : s) {
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F'))) return {};
    }
    return s;
}

void write_active_config(const std::string& config) {
    const std::string path = active_config_path();
    const std::string tmp = path + ".tmp";
    {
        std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
        if (!out) return;
        out.write(config.data(), (std::streamsize)config.size());
        out.close();
        if (!out) return;
    }
    MoveFileExA(tmp.c_str(), path.c_str(), MOVEFILE_REPLACE_EXISTING);
}

void clear_active_config() {
    DeleteFileA(active_config_path().c_str());
}

// Access for the current user only.
struct OwnerOnly {
    SECURITY_ATTRIBUTES sa{sizeof(SECURITY_ATTRIBUTES), nullptr, FALSE};
    bool ok;
    OwnerOnly() {
        const std::string sid = user_sid();
        ok = !sid.empty() && ConvertStringSecurityDescriptorToSecurityDescriptorA(
            ("O:" + sid + "D:P(A;;GA;;;" + sid + ")").c_str(), SDDL_REVISION_1, &sa.lpSecurityDescriptor, nullptr);
    }
    ~OwnerOnly() { if (sa.lpSecurityDescriptor) LocalFree(sa.lpSecurityDescriptor); }
};

bool owned_by_us(HANDLE h) {
    PSID owner = nullptr;
    PSECURITY_DESCRIPTOR sd = nullptr;
    if (GetSecurityInfo(h, SE_KERNEL_OBJECT, OWNER_SECURITY_INFORMATION, &owner, nullptr, nullptr, nullptr, &sd) != ERROR_SUCCESS) return false;
    char* s = nullptr;
    const bool same = ConvertSidToStringSidA(owner, &s) && user_sid() == s;
    if (s) LocalFree(s);
    LocalFree(sd);
    return same;
}

// Reads or writes exactly n bytes; fails after `timeout` ms without progress.
bool transfer(HANDLE h, void* data, size_t n, bool write, DWORD timeout) {
    HANDLE ev = CreateEventA(nullptr, TRUE, FALSE, nullptr);
    if (!ev) return false;
    char* p = (char*)data;
    bool ok = true;
    while (n > 0 && ok) {
        OVERLAPPED ov{};
        ov.hEvent = ev;
        const DWORD part = (DWORD)(n < (1u << 20) ? n : (1u << 20));
        DWORD done = 0;
        const BOOL now = write ? WriteFile(h, p, part, nullptr, &ov) : ReadFile(h, p, part, nullptr, &ov);
        if (!now && GetLastError() != ERROR_IO_PENDING) { ok = false; break; }
        if (WaitForSingleObject(ev, timeout) != WAIT_OBJECT_0) CancelIoEx(h, &ov);
        ok = GetOverlappedResult(h, &ov, &done, TRUE) && done > 0;
        p += done;
        n -= done;
    }
    CloseHandle(ev);
    return ok;
}
bool send(HANDLE h, const std::string& s, DWORD timeout) {
    uint32_t n = (uint32_t)s.size();
    return s.size() <= MAX_MESSAGE && transfer(h, &n, 4, true, timeout) && transfer(h, (void*)s.data(), n, true, timeout);
}
bool receive(HANDLE h, std::string& s, DWORD timeout) {
    uint32_t n = 0;
    if (!transfer(h, &n, 4, false, timeout) || n > MAX_MESSAGE) return false;
    s.resize(n);
    return transfer(h, &s[0], n, false, timeout);
}

bool spawn(DWORD* pid, HANDLE* process, unsigned long long idle_ms, unsigned int microbatch_ms,
           const std::string& config) {
    const std::string exe = exe_path();
    std::string cmd = "\"" + exe + "\" --server-run " + std::to_string(idle_ms) + " " +
                      std::to_string(microbatch_ms) + " " + config;
    char temp[MAX_PATH + 1] = "";
    GetTempPathA(sizeof(temp), temp); // its current folder cannot be deleted, so do not use the user's
    STARTUPINFOA si{};
    si.cb = sizeof(si);
    PROCESS_INFORMATION pi{};
    const DWORD flags = CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP;
    if (!CreateProcessA(exe.c_str(), &cmd[0], nullptr, nullptr, FALSE, flags | CREATE_BREAKAWAY_FROM_JOB, nullptr, temp, &si, &pi) &&
        !CreateProcessA(exe.c_str(), &cmd[0], nullptr, nullptr, FALSE, flags, nullptr, temp, &si, &pi)) return false;
    CloseHandle(pi.hThread);
    if (pid) *pid = pi.dwProcessId;
    if (process) *process = pi.hProcess; else CloseHandle(pi.hProcess);
    return true;
}

void answer_client(HANDLE pipe, const std::string& response) {
    if (pipe == INVALID_HANDLE_VALUE) return;
    if (send(pipe, response, MESSAGE_MS)) { // wait until it has been read, or disconnecting would discard it
        char c;
        transfer(pipe, &c, 1, false, MESSAGE_MS);
    }
    DisconnectNamedPipe(pipe);
    CloseHandle(pipe);
}

HANDLE create_pipe_instance(OwnerOnly& access, bool first) {
    DWORD open_mode = PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED;
    if (first) open_mode |= FILE_FLAG_FIRST_PIPE_INSTANCE;
    return CreateNamedPipeA(pipe_name(g_config).c_str(), open_mode,
                            PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
                            PIPE_UNLIMITED_INSTANCES, 1 << 16, 1 << 16, 0, &access.sa);
}

bool start_listen(OwnerOnly& access, bool first) {
    if (g_pipe != INVALID_HANDLE_VALUE) return true;
    g_pipe = create_pipe_instance(access, first);
    if (g_pipe == INVALID_HANDLE_VALUE) return false;
    ResetEvent(g_listen_event);
    ZeroMemory(&g_listen_ov, sizeof(g_listen_ov));
    g_listen_ov.hEvent = g_listen_event;
    const BOOL ok = ConnectNamedPipe(g_pipe, &g_listen_ov);
    if (ok) {
        g_listen_io = false;
        SetEvent(g_listen_event);
        return true;
    }
    const DWORD err = GetLastError();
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

// 1 connected, 0 timeout, -1 listener error.
int wait_listen(DWORD timeout) {
    if (g_pipe == INVALID_HANDLE_VALUE) return -1;
    const DWORD wr = WaitForSingleObject(g_listen_event, timeout);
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

} // namespace

bool running(const std::string& config) {
    const std::string pipe = pipe_name(config);
    if (!(WaitNamedPipeA(pipe.c_str(), 1) || GetLastError() == ERROR_SEM_TIMEOUT)) return false;
    HANDLE ev = OpenEventA(SYNCHRONIZE, FALSE, stop_event_name().c_str());
    if (!ev) return false; // not ready yet or a stale pipe without a live server loop
    CloseHandle(ev);
    return true;
}

bool call(const std::string& config, bool exact_config, const std::string& request, std::string& response) {
    if (is_elevated()) return false;
    std::string use_config = config;
    if (!exact_config) {
        const std::string active = read_active_config();
        if (!active.empty() && running(active)) use_config = active;
    }
    const std::string pipe = pipe_name(use_config);
    HANDLE h;
    while ((h = CreateFileA(pipe.c_str(), GENERIC_READ | GENERIC_WRITE, 0, nullptr, OPEN_EXISTING,
                            FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION, nullptr)) == INVALID_HANDLE_VALUE) {
        if (GetLastError() != ERROR_PIPE_BUSY) return false;
        if (!WaitNamedPipeA(pipe.c_str(), 60 * 1000) && GetLastError() != ERROR_SEM_TIMEOUT) return false; // another compile is running
    }
    const bool ok = owned_by_us(h) && send(h, request, MESSAGE_MS) && receive(h, response, INFINITE);
    CloseHandle(h);
    return ok;
}

static bool start_impl(bool quiet, const std::string& config, unsigned long long idle_ms,
                       unsigned int microbatch_ms) {
    if (is_elevated()) {
        if (!quiet) fprintf(stderr, "gpu2exe: error: the background process does not run as administrator; use a normal command prompt\n");
        return false;
    }
    if (idle_ms == 0) idle_ms = IDLE_MS;
    if (microbatch_ms > 1000u) microbatch_ms = 1000u;

    // Serialize start/stop choices so concurrent clients do not spawn duplicate servers or
    // replace each other while one is starting.
    HANDLE start_lock = CreateMutexA(nullptr, FALSE, start_mutex_name().c_str());
    bool locked = false;
    if (start_lock) {
        const DWORD wr = WaitForSingleObject(start_lock, START_MS + 15 * 1000);
        if (wr == WAIT_OBJECT_0 || wr == WAIT_ABANDONED) locked = true;
    }
    struct Unlock {
        HANDLE h; bool locked;
        ~Unlock() { if (h) { if (locked) ReleaseMutex(h); CloseHandle(h); } }
    } unlock{start_lock, locked};
    if (start_lock && !locked) {
        if (!quiet) fprintf(stderr, "gpu2exe: error: timed out waiting to start the background process\n");
        return false;
    }
    if (running(config)) {
        write_active_config(config);
        return true;
    }

    // Stop an existing server of this build with another config (or an unhealthy stale state)
    // so startup-scoped settings restart/replace instead of being ignored.
    if (!stop()) {
        if (!quiet) fprintf(stderr, "gpu2exe: error: the old background process did not stop\n");
        return false;
    }

    HANDLE process = nullptr;
    if (!spawn(nullptr, &process, idle_ms, microbatch_ms, config)) {
        if (!quiet) fprintf(stderr, "gpu2exe: error: cannot start the background process\n");
        return false;
    }
    const ULONGLONG t0 = GetTickCount64();
    bool ok = false;
    while (!(ok = running(config)) && GetTickCount64() - t0 < START_MS && WaitForSingleObject(process, 10) == WAIT_TIMEOUT) {}
    if (!ok) {
        TerminateProcess(process, 1);
        if (!quiet) fprintf(stderr, "gpu2exe: error: the background process did not start\n");
    } else {
        write_active_config(config);
    }
    CloseHandle(process);
    return ok;
}

bool start(const std::string& config, unsigned int microbatch_ms) {
    return start_impl(false, config, IDLE_MS, microbatch_ms);
}

bool start_auto(const std::string& config, unsigned long long idle_ms, unsigned int microbatch_ms) {
    return start_impl(true, config, idle_ms, microbatch_ms);
}

bool stop() {
    HANDLE ev = OpenEventA(EVENT_MODIFY_STATE, FALSE, stop_event_name().c_str());
    if (!ev) { clear_active_config(); return true; } // not running
    SetEvent(ev);
    CloseHandle(ev);
    const ULONGLONG t0 = GetTickCount64();
    while (GetTickCount64() - t0 < 10 * 1000) { // the event disappears with the process
        Sleep(20);
        ev = OpenEventA(SYNCHRONIZE, FALSE, stop_event_name().c_str());
        if (!ev) { clear_active_config(); return true; }
        CloseHandle(ev);
    }
    return false;
}

static DWORD WINAPI stop_thread(void* ev) {
    WaitForSingleObject((HANDLE)ev, INFINITE);
    TerminateProcess(GetCurrentProcess(), 0); // nothing to clean up, and a compile may be running
    return 0;
}

int serve(const std::string& config,
          const BatchHandler& handler, const BatchPredicate& coalescable,
          unsigned long long idle_ms, unsigned int microbatch_ms, unsigned int max_batch,
          unsigned int idle_release_ms, const IdleHandler& on_idle) {
    SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX); // no message boxes
    _set_abort_behavior(0, _WRITE_ABORT_MSG | _CALL_REPORTFAULT);
    if (is_elevated()) return 1;
    OwnerOnly access;
    if (!access.ok) return 1;
    if (idle_ms == 0) idle_ms = IDLE_MS;
    if (idle_ms < 1000ULL) idle_ms = 1000ULL;
    if (idle_ms > 24ULL * 60ULL * 60ULL * 1000ULL) idle_ms = 24ULL * 60ULL * 60ULL * 1000ULL;
    g_config = config;
    g_idle_ms = idle_ms;
    g_microbatch_ms = (int)microbatch_ms;
    if (microbatch_ms > 1000u) microbatch_ms = 1000u;
    if (idle_release_ms > 60000u) idle_release_ms = 60000u;
    const unsigned int limit = max_batch > 1u ? (max_batch > 64u ? 64u : max_batch) : 1u;

    g_listen_event = CreateEventA(nullptr, TRUE, FALSE, nullptr);
    if (!g_listen_event) return 1;
    // The process that this one replaces may need a moment to disappear.
    bool first_ok = false;
    for (int tries = 0; tries < 500; tries++) {
        if (start_listen(access, true)) { first_ok = true; break; }
        Sleep(20);
    }
    if (!first_ok) return 1;
    HANDLE stop_ev = CreateEventA(&access.sa, TRUE, FALSE, stop_event_name().c_str());
    if (!stop_ev) return 1;
    CloseHandle(CreateThread(nullptr, 0, stop_thread, stop_ev, 0, nullptr));

    auto ensure_listen = [&]() -> bool {
        if (g_pipe != INVALID_HANDLE_VALUE) return true;
        for (int tries = 0; tries < 50; tries++) {
            if (start_listen(access, false)) return true;
            Sleep(10);
        }
        return false;
    };

    const DWORD idle_total = (DWORD)g_idle_ms;
    const DWORD release_after = idle_release_ms;
    bool idle_released = false;
    while (true) {
        if (g_pipe == INVALID_HANDLE_VALUE && !ensure_listen()) return 1;
        int got = 0;
        const ULONGLONG idle_start = GetTickCount64();
        DWORD remaining = idle_total;
        while (true) {
            DWORD slice = remaining;
            if (on_idle && release_after > 0 && !idle_released && release_after < slice) slice = release_after;
            got = wait_listen(slice);
            if (got != 0) break;
            const ULONGLONG elapsed = GetTickCount64() - idle_start;
            if (elapsed >= (ULONGLONG)idle_total) {
                clear_active_config();
                return 0; // idle for too long
            }
            remaining = (DWORD)((ULONGLONG)idle_total - elapsed);
            if (on_idle && !idle_released) {
                on_idle();
                idle_released = true;
            }
        }
        if (got < 0) {
            if (g_pipe != INVALID_HANDLE_VALUE) CloseHandle(g_pipe);
            g_pipe = INVALID_HANDLE_VALUE;
            g_listen_io = false;
            if (!ensure_listen()) return 1;
            continue;
        }
        idle_released = false;
        HANDLE first = take_connected_client();
        ensure_listen();
        std::string first_req;
        if (!receive(first, first_req, MESSAGE_MS)) {
            DisconnectNamedPipe(first);
            CloseHandle(first);
            continue;
        }
        std::vector<HANDLE> conns;
        std::vector<std::string> reqs;
        conns.push_back(first);
        reqs.push_back(first_req);
        const bool can_batch = microbatch_ms > 0 && limit > 1 && coalescable && coalescable(first_req);
        if (can_batch) {
            const ULONGLONG deadline = GetTickCount64() + (ULONGLONG)microbatch_ms;
            while (conns.size() < limit) {
                const ULONGLONG now = GetTickCount64();
                if (now >= deadline) break;
                if (g_pipe == INVALID_HANDLE_VALUE && !ensure_listen()) break;
                const DWORD remain = (DWORD)(deadline - now);
                const int r = wait_listen(remain);
                if (r == 0) break;
                if (r < 0) {
                    if (g_pipe != INVALID_HANDLE_VALUE) CloseHandle(g_pipe);
                    g_pipe = INVALID_HANDLE_VALUE;
                    g_listen_io = false;
                    if (!ensure_listen()) break;
                    continue;
                }
                HANDLE c = take_connected_client();
                ensure_listen();
                std::string req;
                if (!receive(c, req, MESSAGE_MS)) {
                    DisconnectNamedPipe(c);
                    CloseHandle(c);
                    continue;
                }
                conns.push_back(c);
                reqs.push_back(req);
                if (!coalescable || !coalescable(req)) break;
            }
        }
        g_active_conns = conns;
        std::vector<std::string> responses;
        try {
            responses = handler(reqs);
        } catch (...) {
            responses.clear();
        }
        g_active_conns.clear();
        for (size_t i = 0; i < conns.size(); ++i) {
            if (i < responses.size()) {
                answer_client(conns[i], responses[i]);
            } else {
                DisconnectNamedPipe(conns[i]);
                CloseHandle(conns[i]);
            }
        }
    }
}

void answer_and_replace(const std::string& response) {
    std::vector<HANDLE> conns;
    conns.swap(g_active_conns);
    for (HANDLE h : conns) answer_client(h, response);
    if (g_pipe != INVALID_HANDLE_VALUE) {
        CloseHandle(g_pipe);
        g_pipe = INVALID_HANDLE_VALUE;
    }
    g_listen_io = false;
    spawn(nullptr, nullptr, g_idle_ms, (unsigned int)g_microbatch_ms, g_config);
}

} // namespace host_server

// ---- stat() for platform.hpp ----

// Fills in what identifies a file's contents. Used to decide whether a cached copy is still right, so
// it must notice every change:
// - st_mtim has the full 100 ns precision of the file system.
// - st_ino also covers the change time, which programs that restore old time stamps do not reset.
// - Time stamps advance in steps of up to 16 ms (2 s on FAT). A file that changed this recently could change
//   again without a new time stamp, so it gets a time that never compares equal.
static bool fill_stat(HANDLE h, PlatStat* out) {
    BY_HANDLE_FILE_INFORMATION bi;
    FILE_BASIC_INFO fb;
    if (!GetFileInformationByHandle(h, &bi) || !GetFileInformationByHandleEx(h, FileBasicInfo, &fb, sizeof(fb))) return false;
    const int64_t EPOCH = 116444736000000000ll; // 1601 -> 1970
    const int64_t mtime = fb.LastWriteTime.QuadPart;
    out->dir = (bi.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
    out->dev = bi.dwVolumeSerialNumber;
    out->ino = ((uint64_t)bi.nFileIndexHigh << 32 | bi.nFileIndexLow) ^ ((uint64_t)fb.ChangeTime.QuadPart * 0x9E3779B97F4A7C15ull);
    out->size = (int64_t)((uint64_t)bi.nFileSizeHigh << 32 | bi.nFileSizeLow);
    out->mtime_sec = (mtime - EPOCH) / 10000000;
    out->mtime_nsec = (long)((mtime - EPOCH) % 10000000 * 100);
    FILETIME ft;
    GetSystemTimePreciseAsFileTime(&ft);
    const int64_t now = (int64_t)((uint64_t)ft.dwHighDateTime << 32 | ft.dwLowDateTime);
    const int64_t recent = mtime % 10000000 == 0 ? 40000000 : 1000000; // 4 s for whole seconds, else 0.1 s
    if (now - mtime < recent) {
        static std::atomic<long> unique{0};
        out->mtime_nsec = 1000000000 + unique.fetch_add(1) % 1000000000;
    }
    return true;
}

bool plat_stat_path(const char* path, PlatStat* out) {
    HANDLE h = CreateFileA(path, FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
                           OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, nullptr);
    if (h == INVALID_HANDLE_VALUE) return false;
    const bool ok = fill_stat(h, out);
    CloseHandle(h);
    return ok;
}
bool plat_stat_fd(int fd, PlatStat* out) { return fill_stat((HANDLE)_get_osfhandle(fd), out); }
