#pragma once
// Optional portable self-install for the compiler executable.
//
// Everything lives in this header behind ENABLE_SELF_INSTALL so the main
// translation unit only needs a tiny dispatch hook. The program name, install
// folder and help text are derived from GetModuleFileNameW, so renaming the
// executable changes the installed name without code edits.
#ifndef ENABLE_SELF_INSTALL
#define ENABLE_SELF_INSTALL 1
#endif

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <regex>
#include <regex>
#include <set>
#include <string>
#include <system_error>
#include <vector>

#include "../driver/tool_env.h"

#if defined(_WIN32)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <wincrypt.h>
#include <shellapi.h>
#pragma comment(lib, "advapi32.lib")
#pragma comment(lib, "shell32.lib")
#pragma comment(lib, "user32.lib")
#endif

namespace self_install {

#if ENABLE_SELF_INSTALL && defined(_WIN32)

namespace fs = std::filesystem;

static const wchar_t* const kManifestName = L"install-manifest.txt";
static const wchar_t* const kManifestHeader = L"self-install-manifest 1";

struct Options {
    std::wstring prefix;
    bool has_prefix = false;
    bool no_path = false;
    bool help = false;
};

static std::string wide_to_utf8(const std::wstring& w) {
    if (w.empty()) return std::string();
    const int n = WideCharToMultiByte(CP_UTF8, 0, w.data(), (int)w.size(), nullptr, 0, nullptr, nullptr);
    if (n <= 0) return std::string();
    std::string s((size_t)n, '\0');
    WideCharToMultiByte(CP_UTF8, 0, w.data(), (int)w.size(), &s[0], n, nullptr, nullptr);
    return s;
}

static std::wstring utf8_to_wide(const std::string& s) {
    if (s.empty()) return std::wstring();
    const int n = MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), nullptr, 0);
    if (n <= 0) return std::wstring();
    std::wstring w((size_t)n, L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), &w[0], n);
    return w;
}

static void print_msg(const std::wstring& s) {
    const std::string u = wide_to_utf8(s);
    fwrite(u.data(), 1, u.size(), stdout);
    fflush(stdout);
}

static void print_err(const std::wstring& s) {
    const std::string u = wide_to_utf8(s);
    fwrite(u.data(), 1, u.size(), stderr);
    fflush(stderr);
}

static bool module_exe_path(std::wstring& out) {
    std::vector<wchar_t> buf(512);
    for (;;) {
        const DWORD n = GetModuleFileNameW(nullptr, buf.data(), (DWORD)buf.size());
        if (n == 0) return false;
        if (n < buf.size() - 1 || buf.size() >= 32768) {
            out.assign(buf.data(), n);
            return true;
        }
        buf.resize(buf.size() * 2);
    }
}

static std::wstring exe_stem(const std::wstring& exe_path) {
    return fs::path(exe_path).stem().wstring();
}

static std::wstring trim_path_seps(std::wstring p) {
    while (p.size() > 1 && (p.back() == L'\\' || p.back() == L'/')) {
        if (p.size() == 3 && p[1] == L':') break;
        p.pop_back();
    }
    return p;
}

static bool is_root_path(const std::wstring& p) {
    const fs::path fp(p);
    const std::wstring root = fp.root_path().wstring();
    return !root.empty() && trim_path_seps(p) == trim_path_seps(root);
}

// Absolute, normalized directory path without a trailing separator (except drive roots).
static bool resolve_abs_path(const std::wstring& input, std::wstring& out, std::wstring& err) {
    if (input.empty()) {
        err = L"path is empty";
        return false;
    }
    std::vector<wchar_t> buf(512);
    for (;;) {
        const DWORD n = GetFullPathNameW(input.c_str(), (DWORD)buf.size(), buf.data(), nullptr);
        if (n == 0) {
            err = L"cannot resolve path: " + input;
            return false;
        }
        if (n < buf.size()) {
            out.assign(buf.data(), n);
            break;
        }
        buf.resize((size_t)n + 1);
    }
    out = trim_path_seps(out);
    // Normalize / to \ for consistent comparisons.
    for (auto& ch : out) if (ch == L'/') ch = L'\\';
    return true;
}

static bool default_install_dir(const std::wstring& stem, std::wstring& out) {
    wchar_t local[MAX_PATH * 4];
    const DWORD n = GetEnvironmentVariableW(L"LOCALAPPDATA", local, (DWORD)(sizeof(local) / sizeof(local[0])));
    if (n == 0 || n >= (sizeof(local) / sizeof(local[0]))) return false;
    out = trim_path_seps(std::wstring(local, n)) + L"\\Programs\\" + stem;
    return true;
}

static std::wstring fallback_default_dir(const std::wstring& stem) {
    return L"%LOCALAPPDATA%\\Programs\\" + stem;
}

static bool path_entry_matches(const std::wstring& entry, const std::wstring& target_clean) {
    if (entry.empty()) return false;
    std::wstring e = entry;
    if (e.size() >= 2 && e.front() == L'"' && e.back() == L'"') e = e.substr(1, e.size() - 2);
    // Expand %VAR% entries so %LOCALAPPDATA%\Programs\<stem> matches the real folder.
    const DWORD need = ExpandEnvironmentStringsW(e.c_str(), nullptr, 0);
    if (need > 0) {
        std::vector<wchar_t> buf((size_t)need);
        const DWORD got = ExpandEnvironmentStringsW(e.c_str(), buf.data(), need);
        if (got > 0 && got <= need) e.assign(buf.data(), got > 0 ? (size_t)got - 1 : 0);
    }
    for (auto& ch : e) if (ch == L'/') ch = L'\\';
    e = trim_path_seps(e);
    return CompareStringOrdinal(e.c_str(), (int)e.size(), target_clean.c_str(), (int)target_clean.size(), TRUE) == CSTR_EQUAL;
}

static std::vector<std::wstring> split_path_list(const std::wstring& value) {
    std::vector<std::wstring> out;
    if (value.empty()) return out;
    size_t start = 0;
    for (;;) {
        const size_t pos = value.find(L';', start);
        if (pos == std::wstring::npos) {
            out.push_back(value.substr(start));
            break;
        }
        out.push_back(value.substr(start, pos - start));
        start = pos + 1;
    }
    while (!out.empty() && out.back().empty()) out.pop_back();
    return out;
}

static std::wstring join_path_list(const std::vector<std::wstring>& parts) {
    std::wstring s;
    for (size_t i = 0; i < parts.size(); i++) {
        if (i) s.push_back(L';');
        s += parts[i];
    }
    return s;
}

static bool read_user_path(std::wstring& value, DWORD& type, bool& exists, std::wstring& err) {
    value.clear();
    type = REG_EXPAND_SZ;
    exists = false;
    HKEY key = nullptr;
    const LSTATUS open = RegOpenKeyExW(HKEY_CURRENT_USER, L"Environment", 0, KEY_QUERY_VALUE, &key);
    if (open == ERROR_FILE_NOT_FOUND) return true;
    if (open != ERROR_SUCCESS) {
        err = L"cannot open user environment registry key";
        return false;
    }
    DWORD bytes = 0;
    DWORD reg_type = 0;
    LSTATUS st = RegQueryValueExW(key, L"Path", nullptr, &reg_type, nullptr, &bytes);
    if (st == ERROR_FILE_NOT_FOUND) {
        RegCloseKey(key);
        return true;
    }
    if (st != ERROR_SUCCESS) {
        RegCloseKey(key);
        err = L"cannot read user PATH";
        return false;
    }
    if (reg_type != REG_SZ && reg_type != REG_EXPAND_SZ) {
        RegCloseKey(key);
        err = L"user PATH has an unsupported registry type";
        return false;
    }
    if (bytes > 4u * 1024u * 1024u) {
        RegCloseKey(key);
        err = L"user PATH is too large";
        return false;
    }
    std::vector<wchar_t> buf(bytes / sizeof(wchar_t) + 2, L'\0');
    DWORD cap = (DWORD)(buf.size() * sizeof(wchar_t));
    st = RegQueryValueExW(key, L"Path", nullptr, &reg_type, (LPBYTE)buf.data(), &cap);
    RegCloseKey(key);
    if (st != ERROR_SUCCESS) {
        err = L"cannot read user PATH";
        return false;
    }
    size_t len = cap / sizeof(wchar_t);
    while (len > 0 && buf[len - 1] == L'\0') len--;
    value.assign(buf.data(), len);
    type = reg_type;
    exists = true;
    return true;
}

static bool write_user_path(const std::wstring& value, DWORD type, bool delete_if_empty, std::wstring& err) {
    HKEY key = nullptr;
    const LSTATUS st = RegCreateKeyExW(HKEY_CURRENT_USER, L"Environment", 0, nullptr, 0,
                                       KEY_SET_VALUE, nullptr, &key, nullptr);
    if (st != ERROR_SUCCESS) {
        err = L"cannot open user environment registry key for writing";
        return false;
    }
    LSTATUS w = ERROR_SUCCESS;
    if (value.empty() && delete_if_empty) {
        w = RegDeleteValueW(key, L"Path");
        if (w == ERROR_FILE_NOT_FOUND) w = ERROR_SUCCESS;
    } else {
        const DWORD bytes = (DWORD)((value.size() + 1) * sizeof(wchar_t));
        w = RegSetValueExW(key, L"Path", 0, type == REG_EXPAND_SZ ? REG_EXPAND_SZ : REG_SZ,
                           (const BYTE*)value.c_str(), bytes);
    }
    RegCloseKey(key);
    if (w != ERROR_SUCCESS) {
        err = L"cannot write user PATH";
        return false;
    }
    return true;
}

static void broadcast_environment_change() {
    DWORD_PTR result = 0;
    SendMessageTimeoutW(HWND_BROADCAST, WM_SETTINGCHANGE, 0, (LPARAM)L"Environment",
                        SMTO_ABORTIFHUNG, 5000, &result);
}

// Adds (deduplicating) or removes one folder in the user PATH and broadcasts the change.
static bool update_user_path(const std::wstring& target, bool add, bool& changed, std::wstring& message, std::wstring& err) {
    changed = false;
    const std::wstring target_clean = trim_path_seps(target);
    std::wstring value;
    DWORD type = REG_EXPAND_SZ;
    bool exists = false;
    if (!read_user_path(value, type, exists, err)) return false;

    const std::vector<std::wstring> segs = split_path_list(value);
    std::vector<std::wstring> out;
    out.reserve(segs.size() + 1);
    size_t matches = 0;
    for (const auto& seg : segs) {
        if (path_entry_matches(seg, target_clean)) {
            matches++;
            if (add && matches == 1) out.push_back(seg);  // keep the first occurrence
        } else {
            out.push_back(seg);
        }
    }
    if (add) {
        if (matches == 0) out.push_back(target_clean);
        if (matches == 1) {
            message = L"already in the user PATH";
            return true;
        }
    } else {
        if (matches == 0) {
            message = L"not present in the user PATH";
            return true;
        }
    }
    const std::wstring new_value = join_path_list(out);
    if (!write_user_path(new_value, exists ? type : REG_EXPAND_SZ, !add, err)) return false;
    changed = true;
    broadcast_environment_change();
    message = add ? L"added to the user PATH" : L"removed from the user PATH";
    return true;
}

static bool path_is_file(const fs::path& p) {
    std::error_code ec;
    return fs::is_regular_file(p, ec);
}

static bool path_is_dir(const fs::path& p) {
    std::error_code ec;
    return fs::is_directory(p, ec);
}

static bool same_path(const fs::path& a, const fs::path& b) {
    std::error_code ec;
    if (fs::exists(a, ec) && fs::exists(b, ec)) {
        const bool eq = fs::equivalent(a, b, ec);
        if (!ec) return eq;
    }
    std::wstring ra, rb, err;
    if (!resolve_abs_path(a.wstring(), ra, err) || !resolve_abs_path(b.wstring(), rb, err)) return false;
    return CompareStringOrdinal(ra.c_str(), (int)ra.size(), rb.c_str(), (int)rb.size(), TRUE) == CSTR_EQUAL;
}

// Copies one file, creating parents. Returns false on error. "already" is true if source and destination are the same file.
static bool copy_one_file(const fs::path& src, const fs::path& dst, bool& already, std::wstring& err) {
    already = false;
    if (!path_is_file(src)) {
        err = L"missing source file: " + src.wstring();
        return false;
    }
    if (same_path(src, dst)) {
        already = true;
        return true;
    }
    std::error_code ec;
    if (!dst.parent_path().empty()) fs::create_directories(dst.parent_path(), ec);
    if (ec) {
        err = L"cannot create folder for " + dst.wstring();
        return false;
    }
    fs::copy_file(src, dst, fs::copy_options::overwrite_existing, ec);
    if (ec) {
        err = L"cannot copy " + src.wstring() + L" to " + dst.wstring();
        return false;
    }
    return true;
}

static std::wstring rel_to_generic(const fs::path& rel) {
    std::wstring w = rel.generic_wstring();
    return w;
}

static bool safe_relative_path(const std::wstring& rel) {
    if (rel.empty()) return false;
    const fs::path p(rel);
    if (p.is_absolute() || p.has_root_name() || p.has_root_directory()) return false;
    for (const auto& comp : p) {
        const std::wstring c = comp.wstring();
        if (c.empty() || c == L"." || c == L"..") return false;
    }
    return true;
}

struct Manifest {
    std::vector<std::wstring> files;
    std::vector<std::wstring> dirs;
};

static bool write_manifest(const fs::path& prefix, const std::wstring& stem, const Manifest& m, std::wstring& err) {
    const fs::path path = prefix / kManifestName;
    std::ofstream f(path, std::ios::binary | std::ios::trunc);
    if (!f) {
        err = L"cannot write " + path.wstring();
        return false;
    }
    f << "self-install-manifest 1\n";
    f << "stem=" << wide_to_utf8(stem) << "\n";
    for (const auto& d : m.dirs) f << "dir=" << wide_to_utf8(rel_to_generic(fs::path(d))) << "\n";
    for (const auto& file : m.files) f << "file=" << wide_to_utf8(rel_to_generic(fs::path(file))) << "\n";
    if (!f.good()) {
        err = L"cannot write " + path.wstring();
        return false;
    }
    return true;
}

static std::string trim_line(std::string s) {
    while (!s.empty() && (s.back() == '\r' || s.back() == '\n')) s.pop_back();
    return s;
}

static bool read_manifest(const fs::path& prefix, Manifest& m, std::wstring& err) {
    const fs::path path = prefix / kManifestName;
    std::ifstream f(path, std::ios::binary);
    if (!f) {
        err = L"cannot read " + path.wstring();
        return false;
    }
    std::string line;
    bool first = true;
    std::set<std::wstring> seen_files, seen_dirs;
    while (std::getline(f, line)) {
        line = trim_line(line);
        if (first) {
            first = false;
            if (line != "self-install-manifest 1") {
                err = L"unrecognized install manifest format in " + path.wstring();
                return false;
            }
            continue;
        }
        if (line.empty() || line.compare(0, 5, "stem=") == 0) continue;
        if (line.compare(0, 5, "file=") == 0) {
            const std::wstring rel = utf8_to_wide(line.substr(5));
            if (!safe_relative_path(rel)) {
                err = L"unsafe path in install manifest: " + rel;
                return false;
            }
            if (seen_files.insert(rel).second) m.files.push_back(rel);
        } else if (line.compare(0, 4, "dir=") == 0) {
            const std::wstring rel = utf8_to_wide(line.substr(4));
            if (!safe_relative_path(rel)) {
                err = L"unsafe folder in install manifest: " + rel;
                return false;
            }
            if (seen_dirs.insert(rel).second) m.dirs.push_back(rel);
        }
    }
    return true;
}

static bool has_suffix_ci(const std::wstring& s, const std::wstring& suffix) {
    if (s.size() < suffix.size()) return false;
    return CompareStringOrdinal(s.c_str() + (s.size() - suffix.size()), (int)suffix.size(),
                                suffix.c_str(), (int)suffix.size(), TRUE) == CSTR_EQUAL;
}

// Artifact role names come from build-manifest.json (single layout source written by
// write_build_manifest.py). Legacy bundles without roles fall back to derived names.
static std::wstring manifest_role_name(const fs::path& manifest, const wchar_t* role) {
    std::ifstream f(manifest, std::ios::binary);
    if (!f) return std::wstring();
    std::string content((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
    std::regex block("\"roles\"\\s*:\\s*\\{([^}]*)\\}");
    std::smatch bm;
    if (!std::regex_search(content, bm, block)) return std::wstring();
    const std::string body = bm.str(1);
    const std::string role_u = wide_to_utf8(role);
    std::regex item("\"" + role_u + "\"\\s*:\\s*\"([^\"]+)\"");
    std::smatch m;
    if (!std::regex_search(body, m, item)) return std::wstring();
    const std::wstring value = utf8_to_wide(m.str(1));
    if (!safe_relative_path(value)) return std::wstring();
    return value;
}

static std::wstring default_driver_name(const std::wstring& stem) {
    if (has_suffix_ci(stem, L"_driver")) return stem + L".exe";
    return stem + L"_driver.exe";
}

static std::wstring compute_driver_name(const fs::path& manifest, const std::wstring& stem) {
    const std::wstring role = manifest_role_name(manifest, L"driver");
    return role.empty() ? default_driver_name(stem) : role;
}

static std::wstring install_help_text(const std::wstring& stem, const std::wstring& default_dir,
                                      const std::wstring& driver_name,
                                      const std::wstring& front_name,
                                      const std::wstring& front_cpu_name,
                                      const std::wstring& rt_name) {
    return L"Usage: " + stem + L" install [--prefix <dir>] [--no-path]\n"
           L"\n"
           L"Copies the running executable and its portable hybrid compiler driver bundle\n"
           L"(" + driver_name + L", " + front_name + L", " + front_cpu_name + L", " + rt_name + L",\n"
           L"include\\, mingw\\, compiler_driver.py, toolchain_paths.py, tool_env.py, env_contract.json) from the folder of\n"
           L"the running program into a folder on this computer.\n"
           L"\n"
           L"Default folder: " + default_dir + L"\n"
           L"\n"
           L"  --prefix <dir>  Install into <dir> instead of the default folder\n"
           L"  --no-path       Do not add the install folder to the user PATH\n"
           L"  -h, --help      Show this help\n";
}

static std::wstring uninstall_help_text(const std::wstring& stem, const std::wstring& default_dir) {
    return L"Usage: " + stem + L" uninstall [--prefix <dir>] [--no-path]\n"
           L"\n"
           L"Removes the files listed in the install manifest of the install folder,\n"
           L"removes empty folders up to that folder, and removes the folder from the\n"
           L"user PATH. Extra files that were not installed are kept.\n"
           L"\n"
           L"Default folder: " + default_dir + L"\n"
           L"\n"
           L"  --prefix <dir>  Uninstall from <dir> instead of the default folder\n"
           L"  --no-path       Do not change the user PATH\n"
           L"  -h, --help      Show this help\n";
}

static bool parse_options(const std::vector<std::wstring>& args, Options& opt, std::wstring& err) {
    for (size_t i = 0; i < args.size(); i++) {
        const std::wstring& a = args[i];
        if (a == L"-h" || a == L"--help") {
            opt.help = true;
        } else if (a == L"--no-path") {
            opt.no_path = true;
        } else if (a == L"--prefix") {
            if (i + 1 >= args.size()) {
                err = L"--prefix needs a folder";
                return false;
            }
            opt.prefix = args[++i];
            opt.has_prefix = true;
        } else if (a.compare(0, 9, L"--prefix=") == 0) {
            opt.prefix = a.substr(9);
            opt.has_prefix = true;
        } else {
            err = L"unknown option: " + a;
            return false;
        }
    }
    return true;
}

inline int verify_install(const std::wstring& prefix, const std::wstring& stem);

static int cmd_install(const std::vector<std::wstring>& args, const std::wstring& exe_path, const std::wstring& stem) {
    Options opt;
    std::wstring err;
    const fs::path help_manifest = fs::path(exe_path).parent_path() / L"build-manifest.json";
    const std::wstring help_driver = compute_driver_name(help_manifest, stem);
    std::wstring help_front = manifest_role_name(help_manifest, L"front");
    if (help_front.empty()) help_front = L"front.exe";
    std::wstring help_front_cpu = manifest_role_name(help_manifest, L"front_cpu");
    if (help_front_cpu.empty()) help_front_cpu = L"front.cpu.exe";
    std::wstring help_rt = manifest_role_name(help_manifest, L"rt_lib");
    if (help_rt.empty()) help_rt = L"*_rt.lib";
    auto help_text = [&](const std::wstring& default_dir) {
        return install_help_text(stem, default_dir, help_driver, help_front, help_front_cpu, help_rt);
    };
    if (!parse_options(args, opt, err)) {
        print_err(L"error: " + err + L"\n");
        std::wstring dummy;
        print_err(help_text(default_install_dir(stem, dummy) ? dummy : fallback_default_dir(stem)));
        return 1;
    }
    std::wstring def_dir;
    if (!default_install_dir(stem, def_dir)) def_dir = fallback_default_dir(stem);
    if (opt.help) {
        print_msg(help_text(def_dir));
        return 0;
    }

    std::wstring prefix;
    if (opt.has_prefix) {
        if (!resolve_abs_path(opt.prefix, prefix, err)) {
            print_err(L"error: " + err + L"\n");
            return 1;
        }
    } else {
        std::wstring tmp;
        if (!default_install_dir(stem, tmp) || !resolve_abs_path(tmp, prefix, err)) {
            print_err(L"error: cannot determine the default install folder (set LOCALAPPDATA or use --prefix)\n");
            return 1;
        }
    }
    if (is_root_path(prefix)) {
        print_err(L"error: refusing to install into a drive root: " + prefix + L"\n");
        return 1;
    }
    {
        std::error_code ec;
        if (fs::exists(prefix, ec) && !fs::is_directory(prefix, ec)) {
            print_err(L"error: install path is not a folder: " + prefix + L"\n");
            return 1;
        }
        fs::create_directories(prefix, ec);
        if (ec) {
            print_err(L"error: cannot create install folder " + prefix + L": " + utf8_to_wide(ec.message()) + L"\n");
            return 1;
        }
    }

    const fs::path src_dir = fs::path(exe_path).parent_path();
    const fs::path source_manifest = src_dir / L"build-manifest.json";
    const std::wstring driver_rel = compute_driver_name(source_manifest, stem);
    std::wstring front_rel = manifest_role_name(source_manifest, L"front");
    if (front_rel.empty()) front_rel = L"front.exe";
    std::wstring front_cpu_rel = manifest_role_name(source_manifest, L"front_cpu");
    if (front_cpu_rel.empty()) front_cpu_rel = L"front.cpu.exe";
    const std::wstring rt_rel = manifest_role_name(source_manifest, L"rt_lib");
    const fs::path dst_dir(prefix);
    Manifest manifest;
    std::set<std::wstring> manifest_file_set, manifest_dir_set;
    auto record_file = [&](const std::wstring& rel) {
        if (manifest_file_set.insert(rel).second) manifest.files.push_back(rel);
    };
    auto record_dir = [&](const std::wstring& rel) {
        if (manifest_dir_set.insert(rel).second) manifest.dirs.push_back(rel);
    };

    auto copy_named = [&](const fs::path& src, const std::wstring& rel, bool optional) -> bool {
        const fs::path dst = dst_dir / fs::path(rel);
        if (optional && !path_is_file(src)) {
            print_msg(L"  skipped (not found): " + rel + L"\n");
            return true;
        }
        bool already = false;
        if (!copy_one_file(src, dst, already, err)) {
            print_err(L"error: " + err + L"\n");
            return false;
        }
        record_file(rel);
        print_msg((already ? L"  in place: " : L"  copied:   ") + rel + L"\n");
        return true;
    };

    print_msg(L"Installing " + stem + L" into " + prefix + L"\n");
    const fs::path exe_name = fs::path(exe_path).filename();
    const std::wstring exe_rel = exe_name.wstring();
    if (!copy_named(fs::path(exe_path), exe_rel, false)) return 1;

    if (!copy_named(src_dir / front_rel, front_rel, true)) return 1;
    if (!copy_named(src_dir / front_cpu_rel, front_cpu_rel, true)) return 1;
    if (!copy_named(src_dir / driver_rel, driver_rel, true)) return 1;

    // Runtime library: role name from the manifest when present, else legacy wildcard.
    if (!rt_rel.empty()) {
        if (!copy_named(src_dir / rt_rel, rt_rel, true)) return 1;
    } else {
        std::vector<std::wstring> rt_names;
        {
            std::error_code ec;
            for (fs::directory_iterator it(src_dir, ec), end; !ec && it != end; it.increment(ec)) {
                const fs::directory_entry& de = *it;
                if (!de.is_regular_file(ec)) continue;
                const std::wstring name = de.path().filename().wstring();
                if (has_suffix_ci(name, L"_rt.lib")) rt_names.push_back(name);
            }
            std::sort(rt_names.begin(), rt_names.end());
        }
        if (rt_names.empty()) {
            print_msg(L"  skipped (not found): *_rt.lib\n");
        } else {
            for (const auto& name : rt_names) {
                if (!copy_named(src_dir / name, name, false)) return 1;
            }
        }
    }

    // Header folders: beside the exe (packed/installed layout) or one level up (repository build folder).
    // mingw/include holds the C and Windows headers that main.cu looks for next to include/.
    auto copy_dir_tree = [&](const std::wstring& root_name) -> bool {
        fs::path tree_src;
        if (path_is_dir(src_dir / root_name)) tree_src = src_dir / root_name;
        else if (src_dir.has_parent_path() && path_is_dir(src_dir.parent_path() / root_name))
            tree_src = src_dir.parent_path() / root_name;
        if (tree_src.empty()) {
            print_msg(L"  skipped (not found): " + root_name + L"\\\n");
            return true;
        }
        const fs::path tree_dst = dst_dir / root_name;
        std::error_code ec;
        fs::create_directories(tree_dst, ec);
        if (ec) {
            print_err(L"error: cannot create " + tree_dst.wstring() + L"\n");
            return false;
        }
        record_dir(root_name);
        struct Item { fs::path rel; bool is_dir; };
        std::vector<Item> items;
        for (fs::recursive_directory_iterator it(tree_src, fs::directory_options::skip_permission_denied, ec), end;
             !ec && it != end; it.increment(ec)) {
            const fs::directory_entry& de = *it;
            std::error_code rec;
            const fs::path rel = fs::relative(de.path(), tree_src, rec);
            if (rec || rel.empty()) continue;
            const bool dir = de.is_directory(rec);
            if (!dir && !de.is_regular_file(rec)) continue;
            items.push_back({rel, dir});
        }
        if (ec) {
            print_err(L"error: cannot read folder " + tree_src.wstring() + L"\n");
            return false;
        }
        std::sort(items.begin(), items.end(), [](const Item& a, const Item& b) {
            return a.rel.generic_wstring() < b.rel.generic_wstring();
        });
        int copied_files = 0;
        for (const auto& item : items) {
            const fs::path rel_tree = fs::path(root_name) / item.rel;
            if (item.is_dir) {
                record_dir(rel_to_generic(rel_tree));
                std::error_code dec;
                fs::create_directories(dst_dir / rel_tree, dec);
                if (dec) {
                    print_err(L"error: cannot create " + (dst_dir / rel_tree).wstring() + L"\n");
                    return false;
                }
            } else {
                bool already = false;
                if (!copy_one_file(tree_src / item.rel, dst_dir / rel_tree, already, err)) {
                    print_err(L"error: " + err + L"\n");
                    return false;
                }
                record_file(rel_to_generic(rel_tree));
                copied_files++;
            }
        }
        print_msg(L"  copied:   " + root_name + L"\\ (" + std::to_wstring(copied_files) + L" files)\n");
        return true;
    };
    if (!copy_dir_tree(L"include")) return 1;
    if (!copy_dir_tree(L"mingw")) return 1;

    // Driver script: beside the exe, in ../scripts (repository or packed layout), with the old name as fallback.
    fs::path driver_src;
    {
        const fs::path parent = src_dir.parent_path();
        std::vector<fs::path> cands;
        cands.push_back(src_dir / L"compiler_driver.py");
        if (!parent.empty()) cands.push_back(parent / L"scripts" / L"compiler_driver.py");
        cands.push_back(src_dir / L"gpu2exe_driver.py");
        if (!parent.empty()) cands.push_back(parent / L"scripts" / L"gpu2exe_driver.py");
        for (const auto& c : cands) {
            if (path_is_file(c)) {
                driver_src = c;
                break;
            }
        }
    }
    if (driver_src.empty()) {
        print_msg(L"  skipped (not found): compiler_driver.py\n");
    } else {
        if (!copy_named(driver_src, L"compiler_driver.py", false)) return 1;
    }
    // Python fallback support module (needed by compiler_driver.py when the
    // explicit DRIVER=python escape is used).
    fs::path toolchain_src;
    {
        const fs::path parent = src_dir.parent_path();
        std::vector<fs::path> cands;
        if (!driver_src.empty()) cands.push_back(driver_src.parent_path() / L"toolchain_paths.py");
        cands.push_back(src_dir / L"toolchain_paths.py");
        if (!parent.empty()) cands.push_back(parent / L"scripts" / L"toolchain_paths.py");
        for (const auto& c : cands) {
            if (path_is_file(c)) {
                toolchain_src = c;
                break;
            }
        }
    }
    if (toolchain_src.empty()) {
        print_msg(L"  skipped (not found): toolchain_paths.py\n");
    } else {
        if (!copy_named(toolchain_src, L"toolchain_paths.py", false)) return 1;
    }
    // Env contract resolver and data used by compiler_driver.py and toolchain_paths.py.
    const wchar_t* support_names[] = { L"tool_env.py", L"env_contract.json" };
    for (const wchar_t* support_name : support_names) {
        fs::path support_src;
        {
            const fs::path parent = src_dir.parent_path();
            std::vector<fs::path> cands;
            if (!driver_src.empty()) cands.push_back(driver_src.parent_path() / support_name);
            cands.push_back(src_dir / support_name);
            if (!parent.empty()) cands.push_back(parent / L"scripts" / support_name);
            for (const auto& c : cands) {
                if (path_is_file(c)) {
                    support_src = c;
                    break;
                }
            }
        }
        if (support_src.empty()) {
            print_msg(L"  skipped (not found): " + std::wstring(support_name) + L"\n");
        } else if (!copy_named(support_src, support_name, false)) {
            return 1;
        }
    }

    if (!copy_named(source_manifest, L"build-manifest.json", true)) return 1;

    // Remove stale files recorded by a previous install manifest but not present in this install.
    {
        Manifest old_manifest;
        std::wstring old_err;
        if (read_manifest(dst_dir, old_manifest, old_err)) {
            std::set<std::wstring> new_files(manifest.files.begin(), manifest.files.end());
            for (const auto& rel : old_manifest.files) {
                if (new_files.count(rel)) continue;
                std::error_code ec;
                fs::remove(dst_dir / fs::path(rel), ec);
            }
        }
    }

    if (!write_manifest(dst_dir, stem, manifest, err)) {
        print_err(L"error: " + err + L"\n");
        return 1;
    }

    if (path_is_file(dst_dir / L"build-manifest.json") &&
        verify_install(dst_dir.wstring(), stem) != 0) {
        print_err(L"error: installed artifact verification failed\n");
        return 1;
    }

    if (opt.no_path) {
        print_msg(L"  PATH not changed (--no-path)\n");
    } else {
        bool changed = false;
        std::wstring msg;
        if (!update_user_path(prefix, true, changed, msg, err)) {
            print_err(L"error: " + err + L"\n");
            return 1;
        }
        print_msg(L"  PATH: " + msg + L"\n");
    }

    print_msg(L"Installed " + stem + L" (" + std::to_wstring(manifest.files.size()) +
              L" files) into " + prefix + L"\n");
    return 0;
}

static int cmd_uninstall(const std::vector<std::wstring>& args, const std::wstring& exe_path, const std::wstring& stem) {
    Options opt;
    std::wstring err;
    if (!parse_options(args, opt, err)) {
        print_err(L"error: " + err + L"\n");
        std::wstring dummy;
        print_err(uninstall_help_text(stem, default_install_dir(stem, dummy) ? dummy : fallback_default_dir(stem)));
        return 1;
    }
    std::wstring def_dir;
    if (!default_install_dir(stem, def_dir)) def_dir = fallback_default_dir(stem);
    if (opt.help) {
        print_msg(uninstall_help_text(stem, def_dir));
        return 0;
    }
    (void)exe_path;

    std::wstring prefix;
    if (opt.has_prefix) {
        if (!resolve_abs_path(opt.prefix, prefix, err)) {
            print_err(L"error: " + err + L"\n");
            return 1;
        }
    } else {
        std::wstring tmp;
        if (!default_install_dir(stem, tmp) || !resolve_abs_path(tmp, prefix, err)) {
            print_err(L"error: cannot determine the default install folder (set LOCALAPPDATA or use --prefix)\n");
            return 1;
        }
    }
    if (is_root_path(prefix)) {
        print_err(L"error: refusing to uninstall from a drive root: " + prefix + L"\n");
        return 1;
    }

    if (opt.no_path) {
        print_msg(L"  PATH not changed (--no-path)\n");
    } else {
        bool changed = false;
        std::wstring msg;
        if (!update_user_path(prefix, false, changed, msg, err)) {
            print_err(L"error: " + err + L"\n");
            return 1;
        }
        print_msg(L"  PATH: " + msg + L"\n");
    }

    const fs::path target(prefix);
    {
        std::error_code ec;
        if (!fs::exists(target, ec)) {
            print_msg(L"Nothing installed at " + prefix + L"\n");
            return 0;
        }
        if (!fs::is_directory(target, ec)) {
            print_err(L"error: uninstall path is not a folder: " + prefix + L"\n");
            return 1;
        }
    }
    const fs::path manifest_path = target / kManifestName;
    if (!path_is_file(manifest_path)) {
        print_msg(L"No install manifest found in " + prefix + L"; leaving its files untouched.\n");
        return 0;
    }
    Manifest manifest;
    if (!read_manifest(target, manifest, err)) {
        print_err(L"error: " + err + L"\n");
        return 1;
    }

    int removed_files = 0;
    bool failed = false;
    for (const auto& rel : manifest.files) {
        const fs::path p = target / fs::path(rel);
        std::error_code ec;
        if (fs::exists(p, ec) && fs::is_regular_file(p, ec)) {
            const bool ok = fs::remove(p, ec);
            if (ec || !ok) {
                print_err(L"error: cannot remove " + p.wstring() + (ec ? L": " + utf8_to_wide(ec.message()) : L"") + L"\n");
                failed = true;
            } else {
                removed_files++;
            }
        }
    }
    if (failed) {
        print_err(L"error: some files could not be removed; install manifest was kept\n");
        return 1;
    }

    // Try to remove folders that belonged to the installation, deepest first. remove() only deletes empty folders.
    std::set<std::wstring> dir_candidates(manifest.dirs.begin(), manifest.dirs.end());
    for (const auto& rel : manifest.files) {
        fs::path p(rel);
        while (p.has_parent_path() && p.parent_path() != fs::path(rel)) {
            p = p.parent_path();
            const std::wstring w = p.generic_wstring();
            if (w.empty() || w == L"." || w == L".." ) break;
            dir_candidates.insert(w);
            if (!p.has_parent_path() || p.parent_path() == p) break;
        }
    }
    std::vector<std::wstring> dirs(dir_candidates.begin(), dir_candidates.end());
    std::sort(dirs.begin(), dirs.end(), [](const std::wstring& a, const std::wstring& b) {
        const size_t da = (size_t)std::count(a.begin(), a.end(), L'/');
        const size_t db = (size_t)std::count(b.begin(), b.end(), L'/');
        if (da != db) return da > db;
        return a.size() > b.size();
    });
    for (const auto& rel : dirs) {
        if (!safe_relative_path(rel)) continue;
        std::error_code ec;
        fs::remove(target / fs::path(rel), ec);  // removes only if empty
    }

    {
        std::error_code ec;
        fs::remove(manifest_path, ec);
        if (ec) {
            print_err(L"error: cannot remove " + manifest_path.wstring() + L"\n");
            return 1;
        }
    }
    bool dir_removed = false;
    {
        std::error_code ec;
        if (fs::is_empty(target, ec) && !ec) {
            const bool ok = fs::remove(target, ec);
            dir_removed = ok && !ec;
        }
    }
    if (dir_removed) {
        print_msg(L"Removed " + std::to_wstring(removed_files) + L" installed files and folder " + prefix + L"\n");
    } else {
        print_msg(L"Removed " + std::to_wstring(removed_files) + L" installed files from " + prefix +
                  L"; kept non-empty folder\n");
    }
    return 0;
}

static std::string sha256_file_hex(const fs::path& p) {
    HCRYPTPROV prov = 0;
    HCRYPTHASH hash = 0;
    if (!CryptAcquireContextW(&prov, nullptr, nullptr, PROV_RSA_AES, CRYPT_VERIFYCONTEXT)) return std::string();
    if (!CryptCreateHash(prov, CALG_SHA_256, 0, 0, &hash)) { CryptReleaseContext(prov, 0); return std::string(); }
    std::ifstream f(p, std::ios::binary);
    char buf[65536];
    for (;;) {
        f.read(buf, sizeof(buf));
        const std::streamsize n = f.gcount();
        if (n > 0) {
            if (!CryptHashData(hash, (const BYTE*)buf, (DWORD)n, 0)) {
                CryptDestroyHash(hash); CryptReleaseContext(prov, 0); return std::string();
            }
        }
        if (f.eof()) break;
        if (f.fail() && !f.eof()) { CryptDestroyHash(hash); CryptReleaseContext(prov, 0); return std::string(); }
    }
    BYTE out[32];
    DWORD len = 32;
    if (!CryptGetHashParam(hash, HP_HASHVAL, out, &len, 0)) { CryptDestroyHash(hash); CryptReleaseContext(prov, 0); return std::string(); }
    CryptDestroyHash(hash);
    CryptReleaseContext(prov, 0);
    static const char* hex = "0123456789abcdef";
    std::string s;
    s.reserve(64);
    for (DWORD i = 0; i < len; i++) { s.push_back(hex[out[i] >> 4]); s.push_back(hex[out[i] & 15]); }
    return s;
}

static std::string manifest_hash_for(const fs::path& manifest, const std::string& name) {
    std::ifstream f(manifest, std::ios::binary);
    if (!f) return std::string();
    std::string content((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
    const std::regex re("\"" + name + "\"\\s*:\\s*\\{[^}]*\"sha256\"\\s*:\\s*\"([0-9a-fA-F]+)\"");
    std::smatch m;
    if (std::regex_search(content, m, re) && m.size() >= 2) return m.str(1);
    return std::string();
}

inline std::string running_exe_build_time() {
    std::wstring exe_path;
    if (!module_exe_path(exe_path)) return std::string();
    const fs::path manifest = fs::path(exe_path).parent_path() / L"build-manifest.json";
    if (!path_is_file(manifest)) return std::string();
    std::ifstream f(manifest, std::ios::binary);
    if (!f) return std::string();
    std::string content((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
    const std::regex re("\"built_at\"\\s*:\\s*\"([^\"]+)\"");
    std::smatch m;
    if (std::regex_search(content, m, re) && m.size() >= 2) return m.str(1);
    return std::string();
}

inline void print_running_exe_hash_status() {
    std::wstring exe_path;
    if (!module_exe_path(exe_path)) return;
    const fs::path manifest = fs::path(exe_path).parent_path() / L"build-manifest.json";
    if (!path_is_file(manifest)) return;
    const std::string name = wide_to_utf8(fs::path(exe_path).filename().wstring());
    const std::string expected = manifest_hash_for(manifest, name);
    if (expected.empty()) return;
    const std::string actual = sha256_file_hex(fs::path(exe_path));
    if (actual == expected) print_msg(L"  build-manifest: sha256 matches (" + utf8_to_wide(expected.substr(0, 12)) + L"...)\n");
    else print_msg(L"  build-manifest: SHA256 MISMATCH for " + utf8_to_wide(name) + L"\n");
}

inline int verify_install(const std::wstring& prefix, const std::wstring& stem) {
    const fs::path root(prefix);
    const fs::path manifest = root / L"build-manifest.json";
    if (!path_is_file(manifest)) {
        print_msg(L"verify-install: no build-manifest.json in " + prefix + L"\n");
        return 1;
    }
    std::vector<std::wstring> candidates;
    auto add_candidate = [&](const std::wstring& name) {
        if (!name.empty()) candidates.push_back(name);
    };
    // The executable's own name is discovered at runtime.
    std::wstring exe_name;
    if (module_exe_path(exe_name)) add_candidate(fs::path(exe_name).filename().wstring());
    // Role names from build-manifest.json, with legacy fallbacks.
    add_candidate(manifest_role_name(manifest, L"tool"));
    add_candidate(manifest_role_name(manifest, L"compiler"));
    std::wstring driver_role = manifest_role_name(manifest, L"driver");
    add_candidate(driver_role.empty() ? default_driver_name(stem) : driver_role);
    std::wstring front_role = manifest_role_name(manifest, L"front");
    add_candidate(front_role.empty() ? L"front.exe" : front_role);
    std::wstring front_cpu_role = manifest_role_name(manifest, L"front_cpu");
    add_candidate(front_cpu_role.empty() ? L"front.cpu.exe" : front_cpu_role);
    std::wstring rt_role = manifest_role_name(manifest, L"rt_lib");
    if (!rt_role.empty()) {
        add_candidate(rt_role);
    } else {
        std::error_code ec;
        for (fs::directory_iterator it(root, ec), end; !ec && it != end; it.increment(ec)) {
            const std::wstring name = it->path().filename().wstring();
            if (has_suffix_ci(name, L"_rt.lib")) add_candidate(name);
        }
    }
    for (const wchar_t* name : { L"compiler_driver.py", L"toolchain_paths.py", L"tool_env.py",
                                 L"env_contract.json", L"build-manifest.json" }) {
        add_candidate(name);
    }
    std::set<std::wstring> seen;
    int failures = 0, checked = 0;
    for (const auto& name : candidates) {
        if (seen.count(name)) continue;
        seen.insert(name);
        const std::string utf8_name = wide_to_utf8(name);
        const std::string expected = manifest_hash_for(manifest, utf8_name);
        if (expected.empty()) continue;
        const fs::path p = root / name;
        const std::string actual = path_is_file(p) ? sha256_file_hex(p) : std::string();
        checked++;
        if (actual == expected) print_msg(L"  OK   " + name + L"\n");
        else { print_msg(L"  FAIL " + name + L"\n"); failures++; }
    }
    for (const wchar_t* d : { L"include", L"mingw" }) {
        if (path_is_dir(root / d)) print_msg(std::wstring(L"  OK   ") + d + L"\\\n");
        else { print_msg(std::wstring(L"  FAIL ") + d + L"\\\n"); failures++; checked++; }
    }
    print_msg(L"verify-install: " + std::to_wstring(checked - failures) + L"/" + std::to_wstring(checked) +
              L" passed for " + stem + L"\n");
    return failures == 0 ? 0 : 1;
}

inline std::wstring current_exe_stem() {
    std::wstring p;
    if (!module_exe_path(p)) return utf8_to_wide(std::string(drv::tool_env::default_tool_name()));
    return exe_stem(p);
}

inline std::wstring default_install_prefix() {
    const std::wstring stem = current_exe_stem();
    std::wstring def;
    if (default_install_dir(stem, def)) return def;
    return fallback_default_dir(stem);
}

inline std::wstring to_wide(const std::string& s) { return utf8_to_wide(s); }

static int run_command(const std::wstring& cmd, const std::vector<std::wstring>& rest, const std::wstring& exe_path) {
    const std::wstring stem = exe_stem(exe_path);
    if (stem.empty()) {
        print_err(L"error: cannot determine the program name\n");
        return 1;
    }
    if (cmd == L"install") return cmd_install(rest, exe_path, stem);
    return cmd_uninstall(rest, exe_path, stem);
}

static void print_main_help_suffix(const std::wstring& stem, const std::wstring& default_dir) {
    print_msg(L"\n"
              L"  Self-install:\n"
              L"    " + stem + L" install [--prefix <dir>] [--no-path]\n"
              L"    " + stem + L" uninstall [--prefix <dir>] [--no-path]\n"
              L"    (default install folder: " + default_dir + L")\n");
}

inline int maybe_run(int argc, char** argv, void (*print_usage)(FILE*)) {
    (void)argc;
    (void)argv;
    int wargc = 0;
    LPWSTR* wargv = CommandLineToArgvW(GetCommandLineW(), &wargc);
    if (!wargv || wargc < 2) {
        if (wargv) LocalFree(wargv);
        return -1;
    }
    const std::wstring first = wargv[1];
    if (first != L"install" && first != L"uninstall" &&
        !(wargc == 2 && (first == L"-h" || first == L"--help"))) {
        LocalFree(wargv);
        return -1;
    }
    std::wstring exe_path;
    if (!module_exe_path(exe_path)) {
        LocalFree(wargv);
        print_err(L"error: cannot determine the path of the running program\n");
        return 1;
    }
    if (first == L"-h" || first == L"--help") {
        const std::wstring stem = exe_stem(exe_path);
        std::wstring def_dir;
        if (!default_install_dir(stem, def_dir)) def_dir = fallback_default_dir(stem);
        if (print_usage) print_usage(stdout);
        print_main_help_suffix(stem, def_dir);
        fflush(stdout);
        LocalFree(wargv);
        return 0;
    }
    std::vector<std::wstring> rest;
    for (int i = 2; i < wargc; i++) rest.push_back(wargv[i]);
    LocalFree(wargv);
    return run_command(first, rest, exe_path);
}

#else  // not Windows or disabled

inline int maybe_run(int argc, char** argv, void (*print_usage)(FILE*)) {
    (void)argc;
    (void)argv;
    (void)print_usage;
    return -1;
}

#endif

}  // namespace self_install
