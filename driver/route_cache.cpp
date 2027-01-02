#include "route_cache.h"

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <algorithm>
#include <atomic>
#include <cstdio>
#include <mutex>
#include <optional>

#include "obj_cache.h"
#include "state.h"
#include "tool_env.h"
#include "util.h"

namespace drv {

namespace {

const int kRouteCacheVersion = 1;
const char* kRouteCacheDirName = "gpu2exe_route_cache";
const char* kRouteCacheUnsupportedSimdReason = "gpu2exe_unsupported_simd";
const char* kRouteCacheLimitReason = "gpu2exe_limit";

bool route_cache_reason_allowed(const std::string& reason) {
    return reason == kRouteCacheUnsupportedSimdReason || reason == kRouteCacheLimitReason;
}

std::mutex g_route_cache_mutex;
std::atomic<unsigned long long> g_route_temp_seq{0};

bool route_cache_env_disabled() {
    return tool_env::is_disabled(tool_env::EnvVar::ROUTE_CACHE);
}

bool touch_file_mtime(const std::string& path) {
    if (path.empty()) return false;
    HANDLE h = CreateFileW(wide_path(path).c_str(), FILE_WRITE_ATTRIBUTES,
                           FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
                           OPEN_EXISTING, 0, nullptr);
    if (h == INVALID_HANDLE_VALUE) return false;
    FILETIME now;
    GetSystemTimeAsFileTime(&now);
    BOOL ok = SetFileTime(h, nullptr, nullptr, &now);
    CloseHandle(h);
    return ok != FALSE;
}

bool json_int_equals(const JsonValue* value, long long expected) {
    if (!value) return false;
    if (value->is_int()) return value->i == expected;
    if (value->type == JsonValue::Type::Double) {
        return static_cast<long long>(value->d) == expected &&
               static_cast<double>(static_cast<long long>(value->d)) == value->d;
    }
    return false;
}

}  // namespace

NegativeRouteCache::NegativeRouteCache(const Options& opts, const Tools& tools,
                                       const std::vector<std::string>& normalized_flags,
                                       bool show_includes, BinaryHashCache* binary)
    : opts_(opts),
      tools_(tools),
      flags_(normalized_flags),
      show_includes_(show_includes),
      binary_(binary) {
    enabled_ = !route_cache_env_disabled();
    std::string base;
    if (opts_.work_dir.has_value() && !opts_.work_dir->empty()) {
        base = *opts_.work_dir;
    } else {
        base = temp_dir();
    }
    root_ = join_path(base, kRouteCacheDirName);
    if (enabled_) {
        if (!binary_) {
            owned_binary_ = std::make_unique<BinaryHashCache>(std::string(), false);
            binary_ = owned_binary_.get();
        }
        std::string fp;
        auto append_tool = [&](const char* label, const std::optional<std::string>& path) {
            fp += label;
            fp.push_back('=');
            bool has_path = path.has_value() && !path->empty();
            if (has_path) fp += normcase_path(absolute_path(*path));
            fp.push_back('|');
            fp += has_path ? binary_->hash(*path) : std::string();
            fp.push_back('\0');
        };
        append_tool("gpu2exe", tools_.gpu2exe);
        append_tool("front", tools_.front);
        append_tool("front_gpu", tools_.front_gpu);
        tool_fingerprint_ = sha256_hex(fp);
    }
}

NegativeRouteCache::~NegativeRouteCache() = default;

std::string NegativeRouteCache::path_for(const std::string& key) const {
    return join_path(root_, key + ".json");
}

NegativeRouteCache::EntryKey NegativeRouteCache::build_key(const std::string& source,
                                                           const std::string& kind) const {
    EntryKey out;
    out.source_sha = sha256_file_hex(source);
    std::string source_abs = normcase_path(absolute_path(source));
    std::string h;
    h += "v" + std::to_string(kRouteCacheVersion);
    h.push_back('\0');
    h += source_abs;
    h.push_back('\0');
    h += out.source_sha;
    h.push_back('\0');
    h += kind;
    h.push_back('\0');
    for (const std::string& flag : flags_) {
        h += flag;
        h.push_back('\0');
    }
    char mode_buf[256];
    std::snprintf(mode_buf, sizeof(mode_buf),
                  "pch=%d\ngpu_front=%d\ndirect_ir=%d\nnormalize_abi=%d\nshow_includes=%d\ncpu_o2=%d\n",
                  opts_.pch ? 1 : 0, opts_.gpu_front ? 1 : 0, opts_.direct_ir ? 1 : 0,
                  opts_.normalize_abi ? 1 : 0, show_includes_ ? 1 : 0,
                  is_cpu_o2(source, opts_.cpu_o2) ? 1 : 0);
    h += mode_buf;
    std::vector<std::string> sorted_cpu = opts_.cpu_o2;
    std::sort(sorted_cpu.begin(), sorted_cpu.end());
    h += "cpu_o2_list=";
    for (size_t i = 0; i < sorted_cpu.size(); ++i) {
        if (i > 0) h.push_back('|');
        h += sorted_cpu[i];
    }
    h.push_back('\0');
    h += "include=";
    h += getenv_str("INCLUDE");
    h.push_back('\0');
    h += "tools=";
    h += tool_fingerprint_;
    h.push_back('\0');
    h += "env=";
    for (const auto& entry : tool_env::cache_key_env_pairs()) {
        h += entry.first;
        h.push_back('=');
        h += entry.second;
        h.push_back('\0');
    }
    out.key = sha256_hex(h);
    return out;
}

std::string NegativeRouteCache::key(const std::string& source, const std::string& kind) const {
    return build_key(source, kind).key;
}

std::string NegativeRouteCache::lookup(const std::string& source, const std::string& kind) {
    if (!enabled_) return std::string();
    EntryKey entry_key = build_key(source, kind);
    std::string path = path_for(entry_key.key);
    auto data = read_file_bytes(path);
    if (!data) return std::string();
    auto parsed = JsonValue::parse(*data);
    if (!parsed || !parsed->is_object()) return std::string();
    const JsonValue& entry = *parsed;
    if (!json_int_equals(entry.get("version"), kRouteCacheVersion)) return std::string();
    const JsonValue* key_field = entry.get("key");
    if (!key_field || !key_field->is_string() || key_field->s != entry_key.key) {
        return std::string();
    }
    const JsonValue* reason_field = entry.get("reason");
    if (!reason_field || !reason_field->is_string() ||
        !route_cache_reason_allowed(reason_field->s)) {
        return std::string();
    }
    const JsonValue* sha_field = entry.get("source_sha256");
    if (!sha_field || !sha_field->is_string() || sha_field->s != entry_key.source_sha) {
        return std::string();
    }
    touch_file_mtime(path);
    return reason_field->s;
}

bool NegativeRouteCache::record(const std::string& source, const std::string& kind,
                                const std::string& reason) {
    if (!enabled_ || !route_cache_reason_allowed(reason)) return false;
    EntryKey entry_key = build_key(source, kind);
    JsonValue entry = JsonValue::make_object();
    entry.set("version", JsonValue::make_int(kRouteCacheVersion));
    entry.set("key", JsonValue::make_string(entry_key.key));
    entry.set("reason", JsonValue::make_string(reason));
    entry.set("source", JsonValue::make_string(absolute_path(source)));
    entry.set("source_sha256", JsonValue::make_string(entry_key.source_sha));
    JsonValue flags_json = JsonValue::make_array();
    for (const std::string& flag : flags_) flags_json.push(JsonValue::make_string(flag));
    entry.set("flags", std::move(flags_json));
    entry.set("kind", JsonValue::make_string(kind));
    entry.set("tool_fingerprint", JsonValue::make_string(tool_fingerprint_));
    entry.set("created_ns", JsonValue::make_int(time_ns()));

    std::lock_guard<std::mutex> lock(g_route_cache_mutex);
    if (!create_dirs(root_)) return false;
    std::string path = path_for(entry_key.key);
    unsigned long long seq = g_route_temp_seq.fetch_add(1);
    std::string tmp = join_path(
        root_, "." + entry_key.key.substr(0, 16) + "." +
                   std::to_string(static_cast<unsigned long>(GetCurrentProcessId())) + "." +
                   std::to_string(static_cast<unsigned long>(GetCurrentThreadId())) + "." +
                   std::to_string(seq) + ".tmp");
    bool ok = write_file_bytes(tmp, entry.dump(true));
    if (ok) {
        std::wstring wtmp = wide_path(tmp);
        std::wstring wdst = wide_path(path);
        ok = MoveFileExW(wtmp.c_str(), wdst.c_str(), MOVEFILE_REPLACE_EXISTING) != FALSE;
    }
    if (!ok && file_exists(tmp)) remove_file(tmp);
    return ok;
}

}  // namespace drv
