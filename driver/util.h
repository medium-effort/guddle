#pragma once

#include <cstdint>
#include <filesystem>
#include <optional>
#include <string>
#include <vector>

namespace drv {

std::string lower_ascii(std::string s);
std::string trim_copy(const std::string& s);
std::string lstrip_chars(const std::string& s, const char* chars);
bool starts_with(const std::string& s, const std::string& prefix);
bool ends_with(const std::string& s, const std::string& suffix);
std::string replace_all(std::string s, const std::string& from, const std::string& to);

// Python str.splitlines()/bytes.splitlines() equivalent for text logs and prefixes.
std::vector<std::string> split_lines(const std::string& s);
std::string strip_bytes_ws(const std::string& s);

std::string getenv_str(const char* name);
std::optional<std::string> getenv_opt(const char* name);
bool env_is_truthy(const char* name);

struct FileStat {
    bool ok = false;
    bool is_dir = false;
    long long size = 0;
    long long mtime_ns = 0;
};
FileStat stat_file(const std::string& path);
bool copy_file_bytes(const std::string& src, const std::string& dst);
bool touch_dir_mtime(const std::string& path);
bool is_abs_path(const std::string& p);
long long time_ns();

std::string utf8_from_wide(const std::wstring& w);
std::wstring wide_from_utf8(const std::string& s);
// Win32 API path with a \\?\ (or \\?\UNC\) prefix for absolute paths so paths
// beyond MAX_PATH still work for cache entries and manifests.
std::wstring wide_path(const std::string& utf8_path);

// Filesystem helpers (UTF-8 strings in/out, std::filesystem::u8path underneath).
std::filesystem::path upath(const std::string& utf8);
std::string path_utf8(const std::filesystem::path& p);
bool file_exists(const std::string& path);
bool dir_exists(const std::string& path);
long long file_size(const std::string& path);
std::optional<std::string> read_file_bytes(const std::string& path);
std::optional<std::string> read_prefix_bytes(const std::string& path, uint64_t limit,
                                             uint64_t offset = 0);
bool write_file_bytes(const std::string& path, const std::string& data);
bool remove_file(const std::string& path);
bool create_dirs(const std::string& path);
bool remove_tree(const std::string& path);
std::string current_dir();
std::string absolute_path(const std::string& path);
std::string normcase_path(const std::string& path);
std::string join_path(const std::string& a, const std::string& b);
std::string basename(const std::string& path);
std::string dirname(const std::string& path);
std::string stem(const std::string& path);
std::string extension_lower(const std::string& path);
std::string temp_dir();
std::string make_temp_dir(const std::string& prefix, const std::string& parent);

std::string sha256_raw(const std::string& data);
std::string sha256_hex(const std::string& data);
std::string sha256_file_hex(const std::string& path);

std::string expand_vars_user(const std::string& value);
std::optional<std::string> resolve_which(const std::string& name);
std::string normalize_match(const std::string& text);

double perf_counter();
double unix_time();
double round3(double v);

}  // namespace drv
