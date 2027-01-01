#include "util.h"

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <bcrypt.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cwchar>
#include <fstream>
#include <system_error>

#pragma comment(lib, "bcrypt.lib")

namespace fs = std::filesystem;

namespace drv {

std::string lower_ascii(std::string s) {
    for (char& c : s) {
        if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    }
    return s;
}

static bool is_ws_char(char c) {
    return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v';
}

std::string trim_copy(const std::string& s) {
    size_t a = 0;
    size_t b = s.size();
    while (a < b && is_ws_char(s[a])) ++a;
    while (b > a && is_ws_char(s[b - 1])) --b;
    return s.substr(a, b - a);
}

std::string strip_bytes_ws(const std::string& s) {
    return trim_copy(s);
}

std::string lstrip_chars(const std::string& s, const char* chars) {
    size_t i = 0;
    while (i < s.size()) {
        bool found = false;
        for (const char* p = chars; *p; ++p) {
            if (s[i] == *p) {
                found = true;
                break;
            }
        }
        if (!found) break;
        ++i;
    }
    return s.substr(i);
}

bool starts_with(const std::string& s, const std::string& prefix) {
    return s.size() >= prefix.size() && s.compare(0, prefix.size(), prefix) == 0;
}

bool ends_with(const std::string& s, const std::string& suffix) {
    return s.size() >= suffix.size() &&
           s.compare(s.size() - suffix.size(), suffix.size(), suffix) == 0;
}

std::string replace_all(std::string s, const std::string& from, const std::string& to) {
    if (from.empty()) return s;
    size_t pos = 0;
    while ((pos = s.find(from, pos)) != std::string::npos) {
        s.replace(pos, from.size(), to);
        pos += to.size();
    }
    return s;
}

// bytes.splitlines() splits on \n, \r, \r\n. Keep the same behavior for text.
std::vector<std::string> split_lines(const std::string& s) {
    std::vector<std::string> out;
    size_t i = 0;
    size_t n = s.size();
    while (i < n) {
        size_t start = i;
        while (i < n && s[i] != '\n' && s[i] != '\r') ++i;
        out.push_back(s.substr(start, i - start));
        if (i < n) {
            if (s[i] == '\r' && i + 1 < n && s[i + 1] == '\n') i += 2;
            else ++i;
        }
    }
    return out;
}

std::optional<std::string> getenv_opt(const char* name) {
    std::wstring wname;
    for (const char* p = name; *p; ++p) wname.push_back(static_cast<wchar_t>(*p));
    SetLastError(0);
    DWORD needed = GetEnvironmentVariableW(wname.c_str(), nullptr, 0);
    if (needed == 0) {
        DWORD err = GetLastError();
        if (err == ERROR_ENVVAR_NOT_FOUND) return std::nullopt;
        return std::string();
    }
    std::wstring value(needed, L'\0');
    DWORD got = GetEnvironmentVariableW(wname.c_str(), &value[0], needed);
    if (got == 0 || got >= needed) return std::nullopt;
    value.resize(got);
    return utf8_from_wide(value);
}

std::string getenv_str(const char* name) {
    auto value = getenv_opt(name);
    return value.has_value() ? *value : std::string();
}

FileStat stat_file(const std::string& path) {
    FileStat out;
    if (path.empty()) return out;
    std::wstring wpath = wide_path(path);
    WIN32_FILE_ATTRIBUTE_DATA data;
    ZeroMemory(&data, sizeof(data));
    if (!GetFileAttributesExW(wpath.c_str(), GetFileExInfoStandard, &data)) return out;
    unsigned long long size = (static_cast<unsigned long long>(data.nFileSizeHigh) << 32) |
                              static_cast<unsigned long long>(data.nFileSizeLow);
    unsigned long long ft = (static_cast<unsigned long long>(data.ftLastWriteTime.dwHighDateTime)
                             << 32) |
                            static_cast<unsigned long long>(data.ftLastWriteTime.dwLowDateTime);
    out.ok = true;
    out.is_dir = (data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
    out.size = static_cast<long long>(size);
    out.mtime_ns = (static_cast<long long>(ft) - 116444736000000000LL) * 100LL;
    return out;
}

static HANDLE open_read_handle(const std::string& path) {
    return CreateFileW(wide_path(path).c_str(), GENERIC_READ,
                       FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
                       OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
}

static HANDLE open_write_handle(const std::string& path) {
    return CreateFileW(wide_path(path).c_str(), GENERIC_WRITE,
                       FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
                       CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
}

bool copy_file_bytes(const std::string& src, const std::string& dst) {
    HANDLE in = open_read_handle(src);
    if (in == INVALID_HANDLE_VALUE) return false;
    HANDLE out = open_write_handle(dst);
    if (out == INVALID_HANDLE_VALUE) {
        CloseHandle(in);
        return false;
    }
    std::vector<char> buf(1 << 16);
    bool ok = true;
    while (true) {
        DWORD got = 0;
        if (!ReadFile(in, buf.data(), static_cast<DWORD>(buf.size()), &got, nullptr)) {
            ok = false;
            break;
        }
        if (got == 0) break;
        DWORD written = 0;
        if (!WriteFile(out, buf.data(), got, &written, nullptr) || written != got) {
            ok = false;
            break;
        }
    }
    CloseHandle(out);
    CloseHandle(in);
    return ok;
}

bool touch_dir_mtime(const std::string& path) {
    if (path.empty()) return false;
    HANDLE h = CreateFileW(wide_path(path).c_str(), FILE_WRITE_ATTRIBUTES,
                           FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
                           OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, nullptr);
    if (h == INVALID_HANDLE_VALUE) return false;
    FILETIME now;
    GetSystemTimeAsFileTime(&now);
    BOOL ok = SetFileTime(h, nullptr, nullptr, &now);
    CloseHandle(h);
    return ok != FALSE;
}

bool is_abs_path(const std::string& p) {
    if (p.empty()) return false;
    if (p[0] == '/' || p[0] == '\\') return true;
    if (p.size() >= 2 && p[1] == ':' && std::isalpha(static_cast<unsigned char>(p[0]))) return true;
    return false;
}

long long time_ns() {
    using clock = std::chrono::system_clock;
    return std::chrono::duration_cast<std::chrono::nanoseconds>(
               clock::now().time_since_epoch())
        .count();
}

bool env_is_truthy(const char* name) {
    std::string v = lower_ascii(trim_copy(getenv_str(name)));
    return v == "1" || v == "true" || v == "on" || v == "yes";
}

std::string utf8_from_wide(const std::wstring& w) {
    if (w.empty()) return std::string();
    int need = WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()),
                                   nullptr, 0, nullptr, nullptr);
    if (need <= 0) return std::string();
    std::string out(static_cast<size_t>(need), '\0');
    WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()), &out[0], need,
                        nullptr, nullptr);
    return out;
}

std::wstring wide_from_utf8(const std::string& s) {
    if (s.empty()) return std::wstring();
    int need = MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0);
    if (need <= 0) return std::wstring();
    std::wstring out(static_cast<size_t>(need), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), &out[0], need);
    return out;
}

std::wstring wide_path(const std::string& utf8_path) {
    if (utf8_path.empty()) return std::wstring();
    std::string norm = utf8_path;
    for (char& c : norm) {
        if (c == '/') c = '\\';
    }
    if (starts_with(norm, "\\\\?\\") || starts_with(norm, "\\\\.\\")) {
        return wide_from_utf8(norm);
    }
    bool drive_abs = norm.size() >= 3 &&
                     std::isalpha(static_cast<unsigned char>(norm[0])) && norm[1] == ':' &&
                     (norm[2] == '\\' || norm[2] == '/');
    if (drive_abs) return wide_from_utf8("\\\\?\\" + norm);
    if (starts_with(norm, "\\\\")) {
        return wide_from_utf8("\\\\?\\UNC\\" + norm.substr(2));
    }
    return wide_from_utf8(norm);
}

fs::path upath(const std::string& utf8) {
    return fs::u8path(utf8);
}

std::string path_utf8(const fs::path& p) {
    return p.u8string();
}

bool file_exists(const std::string& path) {
    if (path.empty()) return false;
    FileStat st = stat_file(path);
    return st.ok && !st.is_dir;
}

bool dir_exists(const std::string& path) {
    if (path.empty()) return false;
    FileStat st = stat_file(path);
    return st.ok && st.is_dir;
}

long long file_size(const std::string& path) {
    FileStat st = stat_file(path);
    if (!st.ok) return -1;
    return st.size;
}

std::optional<std::string> read_file_bytes(const std::string& path) {
    HANDLE h = open_read_handle(path);
    if (h == INVALID_HANDLE_VALUE) return std::nullopt;
    std::string out;
    std::vector<char> buf(1 << 16);
    bool ok = true;
    while (true) {
        DWORD got = 0;
        if (!ReadFile(h, buf.data(), static_cast<DWORD>(buf.size()), &got, nullptr)) {
            ok = false;
            break;
        }
        if (got == 0) break;
        out.append(buf.data(), static_cast<size_t>(got));
    }
    CloseHandle(h);
    if (!ok) return std::nullopt;
    return out;
}

std::optional<std::string> read_prefix_bytes(const std::string& path, uint64_t limit,
                                             uint64_t offset) {
    HANDLE h = open_read_handle(path);
    if (h == INVALID_HANDLE_VALUE) return std::nullopt;
    if (offset > 0) {
        LARGE_INTEGER pos;
        pos.QuadPart = static_cast<LONGLONG>(offset);
        if (!SetFilePointerEx(h, pos, nullptr, FILE_BEGIN)) {
            CloseHandle(h);
            return std::nullopt;
        }
    }
    std::string out;
    uint64_t remaining = limit;
    std::vector<char> buf(1 << 16);
    bool ok = true;
    while (remaining > 0) {
        DWORD want = static_cast<DWORD>(
            remaining < static_cast<uint64_t>(buf.size()) ? remaining
                                                          : static_cast<uint64_t>(buf.size()));
        DWORD got = 0;
        if (!ReadFile(h, buf.data(), want, &got, nullptr)) {
            ok = false;
            break;
        }
        if (got == 0) break;
        out.append(buf.data(), static_cast<size_t>(got));
        remaining -= static_cast<uint64_t>(got);
    }
    CloseHandle(h);
    if (!ok) return std::nullopt;
    return out;
}

bool write_file_bytes(const std::string& path, const std::string& data) {
    HANDLE h = open_write_handle(path);
    if (h == INVALID_HANDLE_VALUE) return false;
    bool ok = true;
    size_t offset = 0;
    while (offset < data.size()) {
        DWORD chunk = static_cast<DWORD>(
            std::min<size_t>(data.size() - offset, static_cast<size_t>(1 << 20)));
        DWORD written = 0;
        if (!WriteFile(h, data.data() + offset, chunk, &written, nullptr) || written != chunk) {
            ok = false;
            break;
        }
        offset += written;
    }
    CloseHandle(h);
    return ok;
}

bool remove_file(const std::string& path) {
    if (path.empty()) return false;
    return DeleteFileW(wide_path(path).c_str()) != 0;
}

bool create_dirs(const std::string& path) {
    if (path.empty()) return true;
    if (dir_exists(path)) return true;
    std::string norm = path;
    for (char& c : norm) {
        if (c == '/') c = '\\';
    }
    bool drive_abs = norm.size() >= 3 &&
                     std::isalpha(static_cast<unsigned char>(norm[0])) && norm[1] == ':' &&
                     norm[2] == '\\';
    if (!drive_abs) {
        std::error_code ec;
        fs::create_directories(upath(path), ec);
        return !ec || dir_exists(path);
    }
    while (norm.size() > 3 && norm.back() == '\\') norm.pop_back();
    size_t pos = 3;
    while (pos <= norm.size()) {
        size_t next = norm.find('\\', pos);
        std::string prefix = (next == std::string::npos) ? norm : norm.substr(0, next);
        if (!prefix.empty() && !dir_exists(prefix)) {
            CreateDirectoryW(wide_path(prefix).c_str(), nullptr);
        }
        if (next == std::string::npos) break;
        pos = next + 1;
    }
    return dir_exists(path);
}

static bool remove_tree_wide(const std::wstring& wpath) {
    DWORD attr = GetFileAttributesW(wpath.c_str());
    if (attr == INVALID_FILE_ATTRIBUTES) return true;
    if (!(attr & FILE_ATTRIBUTE_DIRECTORY)) {
        if (attr & FILE_ATTRIBUTE_READONLY) {
            SetFileAttributesW(wpath.c_str(), attr & ~FILE_ATTRIBUTE_READONLY);
        }
        return DeleteFileW(wpath.c_str()) != 0;
    }
    std::wstring pattern = wpath + L"\\*";
    WIN32_FIND_DATAW fd;
    HANDLE h = FindFirstFileW(pattern.c_str(), &fd);
    if (h != INVALID_HANDLE_VALUE) {
        do {
            if (wcscmp(fd.cFileName, L".") == 0 || wcscmp(fd.cFileName, L"..") == 0) continue;
            std::wstring child = wpath + L"\\" + fd.cFileName;
            remove_tree_wide(child);
        } while (FindNextFileW(h, &fd));
        FindClose(h);
    }
    if (!RemoveDirectoryW(wpath.c_str())) {
        SetFileAttributesW(wpath.c_str(), FILE_ATTRIBUTE_NORMAL);
        return RemoveDirectoryW(wpath.c_str()) != 0;
    }
    return true;
}

bool remove_tree(const std::string& path) {
    if (path.empty()) return true;
    return remove_tree_wide(wide_path(path));
}

std::string current_dir() {
    std::error_code ec;
    fs::path p = fs::current_path(ec);
    if (ec) return std::string();
    return path_utf8(p);
}

std::string absolute_path(const std::string& path) {
    if (path.empty()) return current_dir();
    std::error_code ec;
    fs::path p = fs::absolute(upath(path), ec);
    if (ec) return path;
    return path_utf8(p.lexically_normal());
}

std::string normcase_path(const std::string& path) {
    std::string p = lower_ascii(path);
    for (char& c : p) {
        if (c == '/') c = '\\';
    }
    return p;
}

std::string join_path(const std::string& a, const std::string& b) {
    if (b.empty()) return a + "\\";
    if (is_abs_path(b)) {
        if (b.size() >= 2 && b[1] == ':' && std::isalpha(static_cast<unsigned char>(b[0]))) return b;
        if (a.size() >= 2 && a[1] == ':' && std::isalpha(static_cast<unsigned char>(a[0])) &&
            b.size() >= 1 && (b[0] == '\\' || b[0] == '/')) {
            return a.substr(0, 2) + b;
        }
        return b;
    }
    if (a.empty()) return b;
    char last = a[a.size() - 1];
    if (last == '\\' || last == '/') return a + b;
    return a + "\\" + b;
}

std::string basename(const std::string& path) {
    return path_utf8(upath(path).filename());
}

std::string dirname(const std::string& path) {
    return path_utf8(upath(path).parent_path());
}

std::string stem(const std::string& path) {
    return path_utf8(upath(path).stem());
}

std::string extension_lower(const std::string& path) {
    return lower_ascii(path_utf8(upath(path).extension()));
}

std::string temp_dir() {
    const char* names[] = {"TMPDIR", "TEMP", "TMP"};
    for (const char* name : names) {
        std::string value = getenv_str(name);
        if (!value.empty()) {
            std::string abs = absolute_path(value);
            if (dir_exists(abs)) return abs;
            if (dir_exists(value)) return value;
        }
    }
    wchar_t buf[32768];
    DWORD n = GetTempPathW(32768, buf);
    if (n > 0 && n < 32768) {
        std::wstring w(buf, n);
        while (!w.empty() && (w.back() == L'\\' || w.back() == L'/')) w.pop_back();
        if (!w.empty()) return utf8_from_wide(w);
    }
    return current_dir();
}

std::string make_temp_dir(const std::string& prefix, const std::string& parent) {
    static std::atomic<unsigned long long> counter{0};
    std::string base = parent.empty() ? temp_dir() : parent;
    create_dirs(base);
    for (int attempt = 0; attempt < 1000; ++attempt) {
        unsigned long long seq = counter.fetch_add(1);
        char name[128];
        std::snprintf(name, sizeof(name), "%s%lu_%llu", prefix.c_str(),
                      static_cast<unsigned long>(GetCurrentProcessId()), seq);
        std::string candidate = join_path(base, name);
        if (!file_exists(candidate) && !dir_exists(candidate)) {
            if (create_dirs(candidate)) return candidate;
        }
    }
    return std::string();
}

static std::string bcrypt_sha256_bytes(const std::string& data) {
    BCRYPT_ALG_HANDLE alg = nullptr;
    if (BCryptOpenAlgorithmProvider(&alg, BCRYPT_SHA256_ALGORITHM, nullptr, 0) != 0) {
        return std::string(32, '\0');
    }
    DWORD obj_len = 0;
    DWORD result_len = 0;
    BCryptGetProperty(alg, BCRYPT_OBJECT_LENGTH, reinterpret_cast<PUCHAR>(&obj_len),
                      sizeof(obj_len), &result_len, 0);
    std::vector<UCHAR> obj(obj_len > 0 ? obj_len : 1);
    BCRYPT_HASH_HANDLE hash = nullptr;
    if (BCryptCreateHash(alg, &hash, obj.data(), obj_len, nullptr, 0, 0) != 0) {
        BCryptCloseAlgorithmProvider(alg, 0);
        return std::string(32, '\0');
    }
    if (!data.empty()) {
        BCryptHashData(hash, reinterpret_cast<PUCHAR>(const_cast<char*>(data.data())),
                       static_cast<ULONG>(data.size()), 0);
    }
    std::string out(32, '\0');
    BCryptFinishHash(hash, reinterpret_cast<PUCHAR>(&out[0]), 32, 0);
    BCryptDestroyHash(hash);
    BCryptCloseAlgorithmProvider(alg, 0);
    return out;
}

static std::string hex_lower(const std::string& raw) {
    static const char* digits = "0123456789abcdef";
    std::string out;
    out.reserve(raw.size() * 2);
    for (unsigned char c : raw) {
        out.push_back(digits[c >> 4]);
        out.push_back(digits[c & 0x0f]);
    }
    return out;
}

std::string sha256_raw(const std::string& data) {
    return bcrypt_sha256_bytes(data);
}

std::string sha256_hex(const std::string& data) {
    return hex_lower(bcrypt_sha256_bytes(data));
}

std::string sha256_file_hex(const std::string& path) {
    std::ifstream f(upath(path), std::ios::binary);
    if (!f) return std::string();
    BCRYPT_ALG_HANDLE alg = nullptr;
    if (BCryptOpenAlgorithmProvider(&alg, BCRYPT_SHA256_ALGORITHM, nullptr, 0) != 0) {
        return std::string();
    }
    DWORD obj_len = 0;
    DWORD result_len = 0;
    BCryptGetProperty(alg, BCRYPT_OBJECT_LENGTH, reinterpret_cast<PUCHAR>(&obj_len),
                      sizeof(obj_len), &result_len, 0);
    std::vector<UCHAR> obj(obj_len > 0 ? obj_len : 1);
    BCRYPT_HASH_HANDLE hash = nullptr;
    if (BCryptCreateHash(alg, &hash, obj.data(), obj_len, nullptr, 0, 0) != 0) {
        BCryptCloseAlgorithmProvider(alg, 0);
        return std::string();
    }
    std::vector<char> buf(1 << 16);
    bool ok = true;
    while (f) {
        f.read(buf.data(), static_cast<std::streamsize>(buf.size()));
        std::streamsize got = f.gcount();
        if (got > 0) {
            if (BCryptHashData(hash, reinterpret_cast<PUCHAR>(buf.data()), static_cast<ULONG>(got), 0) != 0) {
                ok = false;
                break;
            }
        }
    }
    if (!f.eof() && f.fail()) ok = false;
    std::string out;
    if (ok) {
        std::string raw(32, '\0');
        if (BCryptFinishHash(hash, reinterpret_cast<PUCHAR>(&raw[0]), 32, 0) == 0) {
            out = hex_lower(raw);
        }
    }
    BCryptDestroyHash(hash);
    BCryptCloseAlgorithmProvider(alg, 0);
    return out;
}

std::string expand_vars_user(const std::string& value) {
    std::string out = value;
    if (!out.empty() && out[0] == '~' && (out.size() == 1 || out[1] == '/' || out[1] == '\\')) {
        std::string profile = getenv_str("USERPROFILE");
        if (!profile.empty()) out = profile + out.substr(1);
    }
    if (out.find('%') == std::string::npos) return out;
    std::wstring w = wide_from_utf8(out);
    DWORD need = ExpandEnvironmentStringsW(w.c_str(), nullptr, 0);
    if (need == 0) return out;
    std::wstring expanded(need, L'\0');
    DWORD got = ExpandEnvironmentStringsW(w.c_str(), &expanded[0], need);
    if (got == 0 || got > need) return out;
    if (!expanded.empty() && expanded.back() == L'\0') expanded.pop_back();
    return utf8_from_wide(expanded);
}

static bool has_path_sep(const std::string& s) {
    return s.find('/') != std::string::npos || s.find('\\') != std::string::npos;
}

static bool access_check(const std::string& path) {
    if (!file_exists(path)) return false;
    std::string ext = extension_lower(path);
    if (!ext.empty()) return true;
    static const char* pathext[] = {".com", ".exe", ".bat", ".cmd", nullptr};
    for (int i = 0; pathext[i]; ++i) {
        if (file_exists(path + pathext[i])) return true;
    }
    return true;
}

std::optional<std::string> resolve_which(const std::string& name) {
    if (name.empty()) return std::nullopt;
    if (has_path_sep(name)) {
        if (access_check(name)) return absolute_path(name);
        std::string ext = extension_lower(name);
        if (ext.empty()) {
            static const char* pathext[] = {".com", ".exe", ".bat", ".cmd", nullptr};
            for (int i = 0; pathext[i]; ++i) {
                if (file_exists(name + pathext[i])) return absolute_path(name + pathext[i]);
            }
        }
        return std::nullopt;
    }
    std::string path_env = getenv_str("PATH");
    size_t start = 0;
    while (start <= path_env.size()) {
        size_t end = path_env.find(';', start);
        if (end == std::string::npos) end = path_env.size();
        std::string dir = trim_copy(path_env.substr(start, end - start));
        if (dir.size() >= 2 && dir.front() == '"' && dir.back() == '"') {
            dir = dir.substr(1, dir.size() - 2);
        }
        if (!dir.empty()) {
            std::string candidate = join_path(dir, name);
            if (file_exists(candidate)) return absolute_path(candidate);
            std::string ext = extension_lower(name);
            if (ext.empty()) {
                static const char* pathext[] = {".com", ".exe", ".bat", ".cmd", nullptr};
                for (int i = 0; pathext[i]; ++i) {
                    if (file_exists(candidate + pathext[i])) return absolute_path(candidate + pathext[i]);
                }
            }
        }
        if (end == path_env.size()) break;
        start = end + 1;
    }
    return std::nullopt;
}

std::string normalize_match(const std::string& text) {
    std::string s = replace_all(text, "\\", "/");
    s = trim_copy(s);
    while (!s.empty() && (s.front() == '"' || s.back() == '"')) {
        if (s.front() == '"') s.erase(s.begin());
        if (!s.empty() && s.back() == '"') s.pop_back();
    }
    while (!s.empty() && (s.front() == '\'' || s.back() == '\'')) {
        if (s.front() == '\'') s.erase(s.begin());
        if (!s.empty() && s.back() == '\'') s.pop_back();
    }
    return lower_ascii(s);
}

double perf_counter() {
    using clock = std::chrono::steady_clock;
    static const clock::time_point start = clock::now();
    return std::chrono::duration<double>(clock::now() - start).count();
}

double unix_time() {
    using clock = std::chrono::system_clock;
    return std::chrono::duration<double>(clock::now().time_since_epoch()).count();
}

double round3(double v) {
    return std::round(v * 1000.0) / 1000.0;
}

}  // namespace drv
