// Persistent CPU front worker loop used by the native driver's resident front
// option. Protocol is binary over the worker's inherited stdin/stdout handles;
// compile stdout/stderr are captured per request through anonymous pipes.
#pragma once
#if defined(_WIN32)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <io.h>
#include <fcntl.h>
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <new>
#include <string>
#include <thread>
#include <vector>
#include "resident.cuh"

static int run_front_main(Front& f, int ac, char** av, double entry_ms);

namespace front_worker {

static const char kReqMagic[4] = { 'F', 'W', 'K', '1' };
static const char kRespMagic[4] = { 'F', 'W', 'R', '1' };
static const size_t kMaxRequestBytes = 16u * 1024u * 1024u;
static const size_t kMaxResponseBytes = 64u * 1024u * 1024u;
static const unsigned kMaxArgs = 1024;

enum Status : u32 {
    kOk = 0,
    kInvalidRequest = 1,
    kMemoryLimit = 2,
    kInternalError = 3,
};

struct WorkerConfig {
    unsigned long long idle_ms = 30000;
    size_t mem_limit_bytes = 2048ull * 1024ull * 1024ull;
    size_t cache_limit_bytes = 0; // 0 derives mem_limit_bytes / 4
    unsigned long max_requests = 256;
};

struct Request {
    std::string cwd;
    std::vector<std::string> args;
};

static void append_u32(std::string& out, u32 v) {
    char b[4];
    b[0] = (char)(v & 0xFFu);
    b[1] = (char)((v >> 8) & 0xFFu);
    b[2] = (char)((v >> 16) & 0xFFu);
    b[3] = (char)((v >> 24) & 0xFFu);
    out.append(b, 4);
}

static u32 load_u32(const unsigned char* p) {
    return (u32)p[0] | ((u32)p[1] << 8) | ((u32)p[2] << 16) | ((u32)p[3] << 24);
}

static bool read_exact_until(HANDLE h, void* data, size_t n, unsigned long long deadline_ms,
                             bool& eof, bool& timed_out) {
    eof = false;
    timed_out = false;
    unsigned char* p = (unsigned char*)data;
    size_t have = 0;
    while (have < n) {
        DWORD avail = 0;
        if (!PeekNamedPipe(h, nullptr, 0, nullptr, &avail, nullptr)) {
            eof = true;
            return false;
        }
        if (avail == 0) {
            const unsigned long long now = GetTickCount64();
            if (now >= deadline_ms) {
                timed_out = true;
                return false;
            }
            Sleep(1);
            continue;
        }
        const DWORD want = (DWORD)std::min<size_t>((size_t)avail, n - have);
        DWORD got = 0;
        if (!ReadFile(h, p + have, want, &got, nullptr) || got == 0) {
            eof = true;
            return false;
        }
        have += got;
    }
    return true;
}

static bool read_u32_until(HANDLE h, u32& v, unsigned long long deadline_ms, bool& eof,
                           bool& timed_out) {
    unsigned char b[4];
    if (!read_exact_until(h, b, 4, deadline_ms, eof, timed_out)) return false;
    v = load_u32(b);
    return true;
}

static bool read_string_until(HANDLE h, std::string& out, size_t max_len,
                              unsigned long long deadline_ms, size_t& total,
                              bool& eof, bool& timed_out, bool& too_large) {
    u32 len = 0;
    too_large = false;
    if (!read_u32_until(h, len, deadline_ms, eof, timed_out)) return false;
    if ((size_t)len > max_len || total > kMaxRequestBytes ||
        (size_t)len > kMaxRequestBytes - total) {
        too_large = true;
        return false;
    }
    total += (size_t)len;
    out.assign((size_t)len, '\0');
    if (len && !read_exact_until(h, out.data(), (size_t)len, deadline_ms, eof, timed_out)) return false;
    return true;
}

static bool write_all(HANDLE h, const void* data, size_t n) {
    const unsigned char* p = (const unsigned char*)data;
    size_t done = 0;
    while (done < n) {
        const DWORD chunk = (DWORD)std::min<size_t>(n - done, 1024u * 1024u);
        DWORD wrote = 0;
        if (!WriteFile(h, p + done, chunk, &wrote, nullptr) || wrote == 0) return false;
        done += wrote;
    }
    return true;
}

static bool write_response(HANDLE h_out, int rc, u32 status, const std::string& out,
                           const std::string& err) {
    if (out.size() + err.size() > kMaxResponseBytes) {
        return write_response(h_out, 9, (u32)kInternalError, std::string(),
                              std::string("front-worker: response too large\n"));
    }
    std::string head;
    head.reserve(24);
    head.append(kRespMagic, 4);
    append_u32(head, (u32)rc);
    append_u32(head, status);
    append_u32(head, (u32)out.size());
    append_u32(head, (u32)err.size());
    if (!write_all(h_out, head.data(), head.size())) return false;
    if (!out.empty() && !write_all(h_out, out.data(), out.size())) return false;
    if (!err.empty() && !write_all(h_out, err.data(), err.size())) return false;
    return true;
}

static std::wstring wide_from_utf8(const std::string& s) {
    if (s.empty()) return std::wstring();
    const int n = MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), nullptr, 0);
    if (n <= 0) return std::wstring();
    std::wstring w((size_t)n, L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), w.data(), n);
    return w;
}

struct CapturePipe {
    HANDLE read_h = INVALID_HANDLE_VALUE;
    int write_fd = -1;
    std::thread reader;
    std::string data;

    bool open() {
        HANDLE r = nullptr, w = nullptr;
        SECURITY_ATTRIBUTES sa;
        ZeroMemory(&sa, sizeof(sa));
        sa.nLength = sizeof(sa);
        sa.bInheritHandle = TRUE;
        if (!CreatePipe(&r, &w, &sa, 0)) return false;
        SetHandleInformation(r, HANDLE_FLAG_INHERIT, 0);
        write_fd = _open_osfhandle((intptr_t)w, _O_WRONLY | _O_BINARY);
        if (write_fd < 0) {
            CloseHandle(r);
            CloseHandle(w);
            return false;
        }
        read_h = r;
        return true;
    }

    void start_reader() {
        reader = std::thread([this]() {
            char buf[4096];
            DWORD got = 0;
            while (ReadFile(read_h, buf, sizeof(buf), &got, nullptr) && got > 0) {
                data.append(buf, got);
            }
        });
    }

    void finish() {
        if (reader.joinable()) reader.join();
        if (read_h != INVALID_HANDLE_VALUE) {
            CloseHandle(read_h);
            read_h = INVALID_HANDLE_VALUE;
        }
        if (write_fd >= 0) {
            _close(write_fd);
            write_fd = -1;
        }
    }

    void abandon() {
        if (write_fd >= 0) {
            _close(write_fd);
            write_fd = -1;
        }
        if (read_h != INVALID_HANDLE_VALUE) {
            CloseHandle(read_h);
            read_h = INVALID_HANDLE_VALUE;
        }
    }
};

static int execute_request(const Request& req, const WorkerConfig& cfg, ResidentPchCache& cache,
                           FrontArena& arena, u32& status) {
    status = (u32)kOk;
    arena.reset();
    bool have_old_cwd = false;
    std::wstring old_cwd;
    if (!req.cwd.empty()) {
        const DWORD need = GetCurrentDirectoryW(0, nullptr);
        if (need > 0) {
            old_cwd.resize(need);
            const DWORD got = GetCurrentDirectoryW(need, old_cwd.data());
            if (got > 0 && got < need) {
                old_cwd.resize(got);
                have_old_cwd = true;
            }
        }
        const std::wstring wcwd = wide_from_utf8(req.cwd);
        if (!wcwd.empty()) SetCurrentDirectoryW(wcwd.c_str());
    }

    Front f{};
    f.m.cpu = true;
    f.m.arena = &arena;
    f.resident_pch = &cache;
    std::vector<std::string> args;
    args.reserve(req.args.size() + 1);
    args.push_back("front");
    args.insert(args.end(), req.args.begin(), req.args.end());
    std::vector<char*> av;
    av.reserve(args.size());
    for (std::string& s : args) av.push_back(s.data());

    int rc = 0;
    try {
        const double entry_ms = front_profile_clock_ms();
        rc = run_front_main(f, (int)av.size(), av.data(), entry_ms);
        f.prof.arena_capacity_bytes = static_cast<unsigned long long>(arena.capacity());
        f.prof.arena_peak_bytes = static_cast<unsigned long long>(arena.peak_used);
        f.prof.emit(rc);
    } catch (const std::bad_alloc&) {
        status = (u32)kMemoryLimit;
        rc = 9;
        std::fprintf(stderr, "out of memory\n");
        std::fflush(stderr);
    } catch (const std::exception& e) {
        status = (u32)kInternalError;
        rc = 9;
        std::fprintf(stderr, "front-worker: internal error: %s\n", e.what());
        std::fflush(stderr);
    } catch (...) {
        status = (u32)kInternalError;
        rc = 9;
        std::fprintf(stderr, "front-worker: internal error\n");
        std::fflush(stderr);
    }
    arena.reset();
    arena.trim_to(cfg.mem_limit_bytes);
    if (have_old_cwd) SetCurrentDirectoryW(old_cwd.c_str());
    return rc;
}

static bool parse_config(int ac, char** av, WorkerConfig& cfg) {
    for (int i = 2; i < ac; i++) {
        if (!std::strcmp(av[i], "--idle-ms") && i + 1 < ac) {
            const long long v = std::strtoll(av[++i], nullptr, 10);
            if (v <= 0) return false;
            cfg.idle_ms = (unsigned long long)v;
        } else if (!std::strcmp(av[i], "--mem-mb") && i + 1 < ac) {
            const long long v = std::strtoll(av[++i], nullptr, 10);
            if (v <= 0 || v > 65536) return false;
            cfg.mem_limit_bytes = (size_t)v * 1024ull * 1024ull;
        } else if (!std::strcmp(av[i], "--cache-mb") && i + 1 < ac) {
            const long long v = std::strtoll(av[++i], nullptr, 10);
            if (v <= 0 || v > 65536) return false;
            cfg.cache_limit_bytes = (size_t)v * 1024ull * 1024ull;
        } else if (!std::strcmp(av[i], "--max-requests") && i + 1 < ac) {
            const long long v = std::strtoll(av[++i], nullptr, 10);
            if (v <= 0) return false;
            cfg.max_requests = (unsigned long)v;
        } else {
            return false;
        }
    }
    if (cfg.cache_limit_bytes == 0) {
        cfg.cache_limit_bytes = std::max<size_t>(cfg.mem_limit_bytes / 4, 1u);
    }
    return true;
}

static int run_worker(WorkerConfig cfg) {
    HANDLE raw_in = GetStdHandle(STD_INPUT_HANDLE);
    HANDLE raw_out = GetStdHandle(STD_OUTPUT_HANDLE);
    if (raw_in == nullptr || raw_in == INVALID_HANDLE_VALUE ||
        raw_out == nullptr || raw_out == INVALID_HANDLE_VALUE) {
        std::fprintf(stderr, "front-worker: missing protocol handles\n");
        return 1;
    }
    HANDLE h_in = nullptr, h_out = nullptr;
    if (!DuplicateHandle(GetCurrentProcess(), raw_in, GetCurrentProcess(), &h_in, 0, FALSE,
                         DUPLICATE_SAME_ACCESS) ||
        !DuplicateHandle(GetCurrentProcess(), raw_out, GetCurrentProcess(), &h_out, 0, FALSE,
                         DUPLICATE_SAME_ACCESS)) {
        if (h_in) CloseHandle(h_in);
        if (h_out) CloseHandle(h_out);
        std::fprintf(stderr, "front-worker: duplicate protocol handles failed\n");
        return 1;
    }

    HANDLE nul_handle = CreateFileW(L"NUL", GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE,
                                    nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    int nul_fd = -1;
    if (nul_handle != INVALID_HANDLE_VALUE) {
        nul_fd = _open_osfhandle((intptr_t)nul_handle, _O_WRONLY | _O_BINARY);
        if (nul_fd < 0) CloseHandle(nul_handle);
    }
    if (nul_fd >= 0) {
        _dup2(nul_fd, 1);
        _dup2(nul_fd, 2);
    }

    ResidentPchCache cache;
    cache.configure(std::max<size_t>(cfg.cache_limit_bytes, 1u));
    FrontArena arena(cfg.mem_limit_bytes);

    unsigned long served = 0;
    int exit_rc = 0;
    while (true) {
        unsigned char magic[4] = {};
        bool eof = false, timed_out = false;
        const unsigned long long idle_deadline = GetTickCount64() + cfg.idle_ms;
        if (!read_exact_until(h_in, magic, 4, idle_deadline, eof, timed_out)) {
            if (timed_out || eof) break;
            exit_rc = 1;
            break;
        }
        if (std::memcmp(magic, kReqMagic, 4) != 0) {
            write_response(h_out, 2, (u32)kInvalidRequest, std::string(),
                           std::string("front-worker: invalid request magic\n"));
            exit_rc = 1;
            break;
        }
        const unsigned long long frame_deadline = GetTickCount64() + 30000ull;
        size_t total = 0;
        Request req;
        bool too_large = false;
        if (!read_string_until(h_in, req.cwd, kMaxRequestBytes, frame_deadline, total, eof,
                               timed_out, too_large)) {
            if (!eof && !timed_out) {
                write_response(h_out, 2, (u32)kInvalidRequest, std::string(),
                               std::string(too_large ? "front-worker: request too large\n"
                                                     : "front-worker: malformed request\n"));
            }
            exit_rc = 1;
            break;
        }
        u32 argc = 0;
        if (!read_u32_until(h_in, argc, frame_deadline, eof, timed_out) || argc > kMaxArgs) {
            if (!eof && !timed_out) {
                write_response(h_out, 2, (u32)kInvalidRequest, std::string(),
                               std::string("front-worker: invalid argument count\n"));
            }
            exit_rc = 1;
            break;
        }
        bool bad_request = false;
        for (u32 i = 0; i < argc; i++) {
            std::string arg;
            if (!read_string_until(h_in, arg, kMaxRequestBytes, frame_deadline, total, eof,
                                   timed_out, too_large)) {
                if (!eof && !timed_out) {
                    write_response(h_out, 2, (u32)kInvalidRequest, std::string(),
                                   std::string(too_large ? "front-worker: request too large\n"
                                                         : "front-worker: malformed request\n"));
                } else {
                    bad_request = true;
                }
                exit_rc = 1;
                break;
            }
            req.args.push_back(std::move(arg));
        }
        if (exit_rc != 0 || bad_request) break;

        CapturePipe out_cap, err_cap;
        if (!out_cap.open() || !err_cap.open()) {
            out_cap.abandon();
            err_cap.abandon();
            write_response(h_out, 9, (u32)kInternalError, std::string(),
                           std::string("front-worker: capture pipe failed\n"));
            exit_rc = 1;
            break;
        }
        out_cap.start_reader();
        err_cap.start_reader();
        std::fflush(stdout);
        std::fflush(stderr);
        _dup2(out_cap.write_fd, 1);
        _close(out_cap.write_fd);
        out_cap.write_fd = -1;
        _dup2(err_cap.write_fd, 2);
        _close(err_cap.write_fd);
        err_cap.write_fd = -1;

        u32 status = (u32)kOk;
        const int rc = execute_request(req, cfg, cache, arena, status);

        std::fflush(stdout);
        std::fflush(stderr);
        if (nul_fd >= 0) {
            _dup2(nul_fd, 1);
            _dup2(nul_fd, 2);
        } else {
            _close(1);
            _close(2);
        }
        out_cap.finish();
        err_cap.finish();

        if (!write_response(h_out, rc, status, out_cap.data, err_cap.data)) {
            exit_rc = 1;
            break;
        }
        served++;
        if (cfg.max_requests && served >= cfg.max_requests) break;
    }
    arena.clear();
    cache.clear();
    if (nul_fd >= 0) _close(nul_fd);
    CloseHandle(h_in);
    CloseHandle(h_out);
    return exit_rc;
}

}  // namespace front_worker

static int run_front_worker_main(int ac, char** av, double entry_ms) {
    (void)entry_ms;
    front_worker::WorkerConfig cfg;
    if (!front_worker::parse_config(ac, av, cfg)) {
        std::fprintf(stderr,
                     "front-worker: usage: front.cpu.exe --front-worker [--idle-ms N] "
                     "[--mem-mb N] [--cache-mb N] [--max-requests N]\n");
        return 2;
    }
    return front_worker::run_worker(cfg);
}
#endif
