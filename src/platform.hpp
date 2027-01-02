#pragma once
// ============================================================
// Host platform layer
//
// The GPU pipeline is OS-independent; only the host driver touches the OS
// (file I/O, paths, process spawning, page allocation).
//
// - Linux: this header only pulls in the usual POSIX headers.
// - Windows (MSVC host compiler): it provides the small POSIX subset that the
//   host driver uses (binary-mode fd I/O, stat with st_mtim, opendir/readdir,
//   writev, anonymous page mappings, setenv, memmem, a few GCC builtins) so
//   the rest of the code compiles unchanged. Build with
//   -D_CRT_DECLARE_NONSTDC_NAMES=0 so these definitions do not clash with the
//   CRT's deprecated POSIX aliases (see scripts/build_windows.ps1).
//
// Only the host side is ported: gpucc still emits x86-64 SysV ELF64 objects
// for Linux, whatever OS it runs on.
// ============================================================
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <string>
#include <vector>
#include <filesystem>

#if defined(_WIN32)

#if !defined(_CRT_DECLARE_NONSTDC_NAMES) || _CRT_DECLARE_NONSTDC_NAMES
#error "On Windows, build gpucc with -D_CRT_DECLARE_NONSTDC_NAMES=0 (see scripts/build_windows.ps1)"
#endif

#include <io.h>
#include <fcntl.h>
#include <direct.h>
#include <process.h>
#include <sys/types.h>
#include <sys/stat.h>
#include <time.h>
#include <intrin.h>
#include <chrono>
#include <thread>
#include "platform_stat.hpp"

typedef int64_t  ssize_t;
typedef uint32_t dev_t;
typedef uint64_t ino_t;
typedef int64_t  off_t;
typedef int      pid_t;

#define STDIN_FILENO  0
#define STDOUT_FILENO 1
#define STDERR_FILENO 2

// ---- fd I/O (always binary: ELF objects and C sources must not get CRLF translation) ----
#define O_RDONLY    _O_RDONLY
#define O_WRONLY    _O_WRONLY
#define O_RDWR      _O_RDWR
#define O_CREAT     _O_CREAT
#define O_TRUNC     _O_TRUNC
#define O_APPEND    _O_APPEND
#define O_EXCL      _O_EXCL
#define O_BINARY    _O_BINARY
#define O_CLOEXEC   _O_NOINHERIT
// Directory fds do not exist on Windows: open(..., O_DIRECTORY) fails, and every
// caller then falls back to path-based open()/stat() instead of openat()/fstatat().
#define O_DIRECTORY 0x40000000

inline int open(const char* path, int flags, int mode = 0) {
    if (flags & O_DIRECTORY) { errno = ENOTSUP; return -1; }
    int pm = 0;
    if (mode & 0400) pm |= _S_IREAD;
    if (mode & 0200) pm |= _S_IWRITE;
    if ((flags & _O_CREAT) && pm == 0) pm = _S_IREAD | _S_IWRITE;
    return _open(path, flags | _O_BINARY | _O_NOINHERIT, pm);
}
inline int openat(int, const char*, int, int = 0) { errno = ENOTSUP; return -1; }
inline ssize_t read(int fd, void* buf, size_t n) {
    if (n > 0x40000000u) n = 0x40000000u;
    return _read(fd, buf, (unsigned)n);
}
inline ssize_t write(int fd, const void* buf, size_t n) {
    if (n > 0x40000000u) n = 0x40000000u;
    return _write(fd, buf, (unsigned)n);
}
inline int   close(int fd) { return _close(fd); }
inline off_t lseek(int fd, off_t off, int whence) { return _lseeki64(fd, off, whence); }
inline int   unlink(const char* path) { return _unlink(path); }
inline pid_t getpid() { return _getpid(); }

struct iovec { void* iov_base; size_t iov_len; };
inline ssize_t writev(int fd, const struct iovec* iov, int cnt) {
    ssize_t total = 0;
    for (int i = 0; i < cnt; i++) {
        const char* p = (const char*)iov[i].iov_base;
        size_t left = iov[i].iov_len;
        while (left > 0) {
            ssize_t w = write(fd, p, left);
            if (w <= 0) return total > 0 ? total : -1;
            p += w; left -= (size_t)w; total += w;
        }
    }
    return total;
}

// ---- stat (see fill_stat in host_server.cpp for how changed files are noticed) ----
#define S_IFMT  _S_IFMT
#define S_IFDIR _S_IFDIR
#define S_IFREG _S_IFREG
#define S_ISDIR(m) (((m) & S_IFMT) == S_IFDIR)
#define S_ISREG(m) (((m) & S_IFMT) == S_IFREG)

struct stat {
    dev_t    st_dev;
    ino_t    st_ino;
    unsigned st_mode;
    off_t    st_size;
    struct timespec st_mtim;
};
inline int plat_to_stat(bool ok, const PlatStat& s, struct stat* out) {
    if (!ok) { errno = ENOENT; return -1; }
    out->st_dev = s.dev;
    out->st_ino = s.ino;
    out->st_mode = s.dir ? S_IFDIR : S_IFREG;
    out->st_size = s.size;
    out->st_mtim.tv_sec = s.mtime_sec;
    out->st_mtim.tv_nsec = s.mtime_nsec;
    return 0;
}
inline int stat(const char* path, struct stat* out) { PlatStat s; return plat_to_stat(plat_stat_path(path, &s), s, out); }
inline int fstat(int fd, struct stat* out) { PlatStat s; return plat_to_stat(plat_stat_fd(fd, &s), s, out); }
inline int fstatat(int, const char*, struct stat*, int) { errno = ENOTSUP; return -1; }

// ---- directories ----
#define DT_UNKNOWN 0
#define DT_DIR     4
#define DT_REG     8
#define DT_LNK     10
struct dirent {
    unsigned char d_type;
    char d_name[260];
};
struct DIR {
    intptr_t h = -1;
    struct __finddata64_t fd; // UCRT name for 64-bit time + 64-bit size
    bool first = true;
    struct dirent ent;
};
inline DIR* opendir(const char* path) {
    std::string pat(path);
    if (!pat.empty() && pat.back() != '/' && pat.back() != '\\') pat.push_back('/');
    pat.push_back('*');
    DIR* d = new DIR();
    d->h = _findfirst64(pat.c_str(), &d->fd);
    if (d->h == -1) { delete d; return nullptr; }
    return d;
}
inline struct dirent* readdir(DIR* d) {
    if (!d->first && _findnext64(d->h, &d->fd) != 0) return nullptr;
    d->first = false;
    d->ent.d_type = (d->fd.attrib & _A_SUBDIR) ? DT_DIR : DT_REG;
    size_t n = strlen(d->fd.name);
    if (n >= sizeof(d->ent.d_name)) n = sizeof(d->ent.d_name) - 1;
    memcpy(d->ent.d_name, d->fd.name, n);
    d->ent.d_name[n] = '\0';
    return &d->ent;
}
inline int closedir(DIR* d) {
    if (d->h != -1) _findclose(d->h);
    delete d;
    return 0;
}

// getcwd() returns forward slashes ("C:/src/proj") so the '/'-based path logic
// in the host VFS and the GPU include resolver works unchanged.
inline char* getcwd(char* buf, size_t n) {
    char* r = _getcwd(buf, (int)n);
    if (r) for (char* p = r; *p; ++p) if (*p == '\\') *p = '/';
    return r;
}

// ---- environment & sleeping ----
inline int setenv(const char* k, const char* v, int overwrite) {
    if (!overwrite && getenv(k)) return 0;
    return _putenv_s(k, v) == 0 ? 0 : -1;
}
inline int unsetenv(const char* k) { return _putenv_s(k, "") == 0 ? 0 : -1; }
inline int usleep(unsigned us) { std::this_thread::sleep_for(std::chrono::microseconds(us)); return 0; }

// ---- anonymous page mappings (only what main.cu uses: MAP_PRIVATE|MAP_ANONYMOUS) ----
extern "C" __declspec(dllimport) void* __stdcall VirtualAlloc(void*, size_t, unsigned long, unsigned long);
extern "C" __declspec(dllimport) int   __stdcall VirtualFree(void*, size_t, unsigned long);
#define PROT_READ     0x1
#define PROT_WRITE    0x2
#define MAP_PRIVATE   0x02
#define MAP_ANONYMOUS 0x20
#define MAP_FAILED    ((void*)-1)
#define MADV_HUGEPAGE 14
inline void* mmap(void*, size_t len, int, int flags, int fd, off_t) {
    if (fd != -1 || !(flags & MAP_ANONYMOUS)) { errno = ENOTSUP; return MAP_FAILED; }
    void* p = VirtualAlloc(nullptr, len, 0x1000 /*MEM_COMMIT*/ | 0x2000 /*MEM_RESERVE*/, 0x04 /*PAGE_READWRITE*/);
    return p ? p : MAP_FAILED;
}
inline int munmap(void* p, size_t) { return VirtualFree(p, 0, 0x8000 /*MEM_RELEASE*/) ? 0 : -1; }
inline int madvise(void*, size_t, int) { return 0; }

// ---- libc extras ----
inline void* memmem(const void* hay, size_t hn, const void* needle, size_t nn) {
    if (nn == 0) return (void*)hay;
    if (hn < nn) return nullptr;
    const unsigned char* h = (const unsigned char*)hay;
    const unsigned char* n = (const unsigned char*)needle;
    const unsigned char* end = h + (hn - nn) + 1;
    for (const unsigned char* p = h; p < end; ) {
        p = (const unsigned char*)memchr(p, n[0], (size_t)(end - p));
        if (!p) return nullptr;
        if (memcmp(p, n, nn) == 0) return (void*)p;
        ++p;
    }
    return nullptr;
}

// ---- GCC builtins used by host code ----
#if defined(_MSC_VER) && !defined(__clang__)
static inline int gpucc_ctz32(uint32_t x) { unsigned long i; _BitScanForward(&i, x); return (int)i; }
static inline int gpucc_ctz64(uint64_t x) { unsigned long i; _BitScanForward64(&i, x); return (int)i; }
#define __builtin_ctz(x)       gpucc_ctz32((uint32_t)(x))
#define __builtin_ctzll(x)     gpucc_ctz64((uint64_t)(x))
#define __builtin_expect(x, y) (x)
#endif

#else // POSIX

#include <fcntl.h>
#include <unistd.h>
#include <dirent.h>
#include <sys/stat.h>
#include <sys/uio.h>

#endif

// ---- small portable helpers ----

// True for "/abs/path" and, on Windows, for drive paths such as "C:/x" or "C:\x".
inline bool plat_is_abs_path(const std::string& p) {
    if (!p.empty() && p[0] == '/') return true;
#if defined(_WIN32)
    if (p.size() >= 3 && p[1] == ':' && (p[2] == '/' || p[2] == '\\') &&
        ((p[0] >= 'A' && p[0] <= 'Z') || (p[0] >= 'a' && p[0] <= 'z'))) return true;
    if (!p.empty() && p[0] == '\\') return true;
#endif
    return false;
}

// Converts '\' to '/' on Windows (no-op elsewhere).
inline void plat_fwd_slashes(std::string& p) {
#if defined(_WIN32)
    for (char& c : p) if (c == '\\') c = '/';
#else
    (void)p;
#endif
}

// Directory for short-lived scratch files, without a trailing slash.
inline std::string plat_temp_dir() {
#if defined(_WIN32)
    std::error_code ec;
    std::string t = std::filesystem::temp_directory_path(ec).string();
    plat_fwd_slashes(t);
    while (!t.empty() && t.back() == '/') t.pop_back();
    return t.empty() ? std::string(".") : t;
#else
    return "/tmp";
#endif
}

// Splits a command line (e.g. from the contract AS variable) on whitespace;
// double quotes group an argument that contains spaces.
inline std::vector<std::string> plat_split_cmdline(const char* s) {
    std::vector<std::string> out;
    if (!s) return out;
    std::string cur;
    bool in_q = false, have = false;
    for (const char* p = s; *p; ++p) {
        char c = *p;
        if (c == '"') { in_q = !in_q; have = true; continue; }
        if (!in_q && (c == ' ' || c == '\t')) {
            if (have) { out.push_back(cur); cur.clear(); have = false; }
            continue;
        }
        cur.push_back(c);
        have = true;
    }
    if (have) out.push_back(cur);
    return out;
}

#if defined(_WIN32)
// Quotes one argument so the child's CRT parses it back verbatim.
inline std::string plat_win_quote_arg(const std::string& a) {
    if (!a.empty() && a.find_first_of(" \t\n\v\"") == std::string::npos) return a;
    std::string r = "\"";
    size_t bs = 0;
    for (char c : a) {
        if (c == '\\') { bs++; continue; }
        if (c == '"') { r.append(bs * 2 + 1, '\\'); r.push_back('"'); bs = 0; continue; }
        r.append(bs, '\\');
        bs = 0;
        r.push_back(c);
    }
    r.append(bs * 2, '\\');
    r.push_back('"');
    return r;
}

// Runs args[0] (searched on PATH) and waits. Returns its exit code, or -1 if it could not start.
inline int plat_spawn_wait(const std::vector<std::string>& args) {
    if (args.empty()) { errno = EINVAL; return -1; }
    // _spawnvp joins argv with spaces, so every argument is pre-quoted.
    std::vector<std::string> quoted;
    quoted.reserve(args.size());
    for (const auto& s : args) quoted.push_back(plat_win_quote_arg(s));
    std::vector<const char*> argv_c;
    argv_c.reserve(quoted.size() + 1);
    for (const auto& s : quoted) argv_c.push_back(s.c_str());
    argv_c.push_back(nullptr);
    fflush(stdout);
    fflush(stderr);
    return (int)_spawnvp(_P_WAIT, args[0].c_str(), argv_c.data());
}
#endif
