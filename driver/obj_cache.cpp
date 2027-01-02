#include "obj_cache.h"

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <algorithm>
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <map>
#include <mutex>
#include <tuple>

#include "state.h"
#include "tool_env.h"
#include "util.h"

namespace fs = std::filesystem;

namespace drv {

static const int kObjCacheVersion = 1;
static const char* kObjCacheDirName = "gpu2exe_obj_cache";
static const char* kObjCacheManifest = "manifest.json";
static const char* kObjCacheObject = "object.obj";
static const long long kObjCacheDefaultLimitMb = 2048;
static const int kPpManifestVersion = 1;
static const char* kPpCacheDirName = "gpu2exe_preprocess_cache";

static std::mutex g_obj_cache_mutex;
static std::atomic<unsigned long long> g_temp_seq{0};
// Process-lifetime cache of parsed pp_cache manifests. In a short-lived driver
// process this is a single use; in the warm-hit daemon it avoids re-reading and
// re-parsing the same manifest on every request.
static std::mutex g_binary_cache_mutex;
static std::map<std::string, std::shared_ptr<BinaryHashCache>> g_binary_caches;

static std::string rstrip_ws_local(const std::string& s) {
    size_t b = s.size();
    while (b > 0) {
        char c = s[b - 1];
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v') --b;
        else break;
    }
    return s.substr(0, b);
}

static std::vector<std::string> show_includes_lines(const std::string& log) {
    std::vector<std::string> out;
    for (const std::string& line : split_lines(log)) {
        if (lower_ascii(line).find("including file:") != std::string::npos) {
            out.push_back(rstrip_ws_local(line));
        }
    }
    return out;
}

static bool obj_cache_env_disabled() {
    return tool_env::is_disabled(tool_env::EnvVar::OBJ_CACHE);
}

static bool pp_cache_env_disabled() {
    return tool_env::is_disabled(tool_env::EnvVar::PP_CACHE) ||
           tool_env::is_disabled(tool_env::EnvVar::PREPROCESS_CACHE);
}

static bool json_to_int64(const JsonValue& v, long long& out) {
    if (v.is_int()) {
        out = v.i;
        return true;
    }
    if (v.type == JsonValue::Type::Double) {
        out = static_cast<long long>(v.d);
        return true;
    }
    if (v.is_bool()) {
        out = v.b ? 1 : 0;
        return true;
    }
    return false;
}

static bool is_hex64(const std::string& s) {
    if (s.size() != 64) return false;
    for (char c : s) {
        bool hex = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') ||
                   (c >= 'A' && c <= 'F');
        if (!hex) return false;
    }
    return true;
}

static bool parse_float_strict(const std::string& raw, double& out) {
    std::string s = trim_copy(raw);
    if (s.empty()) return false;
    char* endp = nullptr;
    double v = std::strtod(s.c_str(), &endp);
    if (endp == s.c_str() || *endp != '\0') return false;
    out = v;
    return true;
}

static long long obj_cache_limit_bytes(const Options& opts) {
    if (opts.obj_cache_limit_bytes.has_value()) {
        double v = *opts.obj_cache_limit_bytes;
        if (v < 0) return 0;
        return static_cast<long long>(v);
    }
    std::string env_bytes = tool_env::get_string(tool_env::EnvVar::OBJ_CACHE_LIMIT_BYTES);
    if (!env_bytes.empty()) {
        double v = 0.0;
        if (parse_float_strict(env_bytes, v)) {
            if (v < 0) return 0;
            return static_cast<long long>(v);
        }
    }
    double raw_mb = static_cast<double>(kObjCacheDefaultLimitMb);
    bool have_mb = false;
    if (opts.obj_cache_limit_mb.has_value()) {
        raw_mb = *opts.obj_cache_limit_mb;
        have_mb = true;
    }
    if (!have_mb) {
        std::string env_mb = tool_env::get_string(tool_env::EnvVar::OBJ_CACHE_LIMIT_MB);
        if (!env_mb.empty()) {
            double v = 0.0;
            if (parse_float_strict(env_mb, v)) {
                raw_mb = v;
                have_mb = true;
            }
        }
    }
    if (raw_mb < 0.0) return 0;
    double bytes = raw_mb * 1024.0 * 1024.0;
    if (bytes <= 0.0) return 0;
    return static_cast<long long>(bytes);
}

static std::vector<std::string> flag_include_dirs(const std::vector<std::string>& flags) {
    std::vector<std::string> dirs;
    size_t i = 0;
    while (i < flags.size()) {
        const std::string& flag = flags[i];
        if ((flag == "/I" || flag == "-I") && i + 1 < flags.size()) {
            dirs.push_back(flags[i + 1]);
            i += 2;
            continue;
        }
        if (flag.size() > 2) {
            std::string head = lower_ascii(flag.substr(0, 2));
            if (head == "/i" || head == "-i") dirs.push_back(flag.substr(2));
        }
        i += 1;
    }
    return dirs;
}

BinaryHashCache::BinaryHashCache(std::string sidecar_path, bool persist)
    : sidecar_path_(std::move(sidecar_path)), persist_(persist) {}

std::string BinaryHashCache::hash(const std::string& path) {
    if (path.empty()) return std::string();
    FileStat st = stat_file(path);
    if (!st.ok) return std::string();
    std::string norm = normcase_path(absolute_path(path));
    std::string mem_key = norm + "|" + std::to_string(st.size) + "|" +
                          std::to_string(st.mtime_ns);
    std::lock_guard<std::mutex> lock(mu_);
    auto mem_it = memory_.find(mem_key);
    if (mem_it != memory_.end()) return mem_it->second;
    ensure_sidecar_loaded_locked();
    auto side_it = sidecar_.find(norm);
    if (side_it != sidecar_.end() && side_it->second.size == st.size &&
        side_it->second.mtime_ns == st.mtime_ns) {
        memory_[mem_key] = side_it->second.sha256;
        return side_it->second.sha256;
    }
    std::string digest = sha256_file_hex(path);
    if (digest.empty()) {
        // Python _hash_file returns "" on OSError; cache it in memory only.
        memory_[mem_key] = "";
        return std::string();
    }
    memory_[mem_key] = digest;
    SidecarEntry entry;
    entry.size = st.size;
    entry.mtime_ns = st.mtime_ns;
    entry.sha256 = digest;
    sidecar_[norm] = entry;
    save_sidecar_locked();
    return digest;
}

bool BinaryHashCache::to_int64(const JsonValue& v, long long& out) {
    if (v.is_int()) {
        out = v.i;
        return true;
    }
    if (v.type == JsonValue::Type::Double) {
        out = static_cast<long long>(v.d);
        return true;
    }
    return false;
}

void BinaryHashCache::ensure_sidecar_loaded_locked() {
    if (loaded_) return;
    loaded_ = true;
    if (sidecar_path_.empty()) return;
    auto data = read_file_bytes(sidecar_path_);
    if (!data) return;
    auto parsed = JsonValue::parse(*data);
    if (!parsed || !parsed->is_object()) return;
    for (const auto& kv : parsed->obj) {
        const JsonValue& arr = kv.second;
        if (!arr.is_array() || arr.arr.size() != 3) continue;
        SidecarEntry entry;
        if (!to_int64(arr.arr[0], entry.size)) continue;
        if (!to_int64(arr.arr[1], entry.mtime_ns)) continue;
        if (!arr.arr[2].is_string()) continue;
        entry.sha256 = arr.arr[2].s;
        sidecar_[kv.first] = entry;
    }
}

void BinaryHashCache::save_sidecar_locked() {
    if (!persist_ || sidecar_path_.empty()) return;
    JsonValue obj = JsonValue::make_object();
    for (const auto& kv : sidecar_) {
        JsonValue arr = JsonValue::make_array();
        arr.push(JsonValue::make_int(kv.second.size));
        arr.push(JsonValue::make_int(kv.second.mtime_ns));
        arr.push(JsonValue::make_string(kv.second.sha256));
        obj.set(kv.first, std::move(arr));
    }
    std::string parent = dirname(sidecar_path_);
    if (!parent.empty()) create_dirs(parent);
    unsigned long long seq = g_temp_seq.fetch_add(1);
    std::string tmp = sidecar_path_ + ".tmp." +
                      std::to_string(static_cast<unsigned long>(GetCurrentProcessId())) + "." +
                      std::to_string(seq);
    if (!write_file_bytes(tmp, obj.dump(true))) {
        remove_file(tmp);
        return;
    }
    std::wstring wtmp = wide_path(tmp);
    std::wstring wdst = wide_path(sidecar_path_);
    if (!MoveFileExW(wtmp.c_str(), wdst.c_str(), MOVEFILE_REPLACE_EXISTING)) {
        remove_file(tmp);
    }
}

std::string ObjectCacheHook::hash_provider_hash(const std::string& path) {
    if (!binary_) return std::string();
    return binary_->hash(path);
}

static std::shared_ptr<BinaryHashCache> shared_binary_hash_cache(const std::string& path,
                                                                  bool persist) {
    std::lock_guard<std::mutex> lock(g_binary_cache_mutex);
    std::string key = path + (persist ? "|p" : "|m");
    auto it = g_binary_caches.find(key);
    if (it != g_binary_caches.end()) return it->second;
    auto cache = std::make_shared<BinaryHashCache>(path, persist);
    g_binary_caches[key] = cache;
    return cache;
}

ObjectCacheHook::ObjectCacheHook(const Options& opts, const Tools& tools,
                                 const std::vector<std::string>& normalized_flags,
                                 bool show_includes)
    : opts_(opts),
      tools_(tools),
      flags_(normalized_flags),
      include_dirs_(flag_include_dirs(normalized_flags)),
      show_includes_(show_includes) {
    limit_bytes_ = obj_cache_limit_bytes(opts_);
    enabled_ = opts_.obj_cache && !obj_cache_env_disabled() && limit_bytes_ > 0;
    pp_env_disabled_ = pp_cache_env_disabled();
    std::string base;
    if (opts_.obj_cache_dir.has_value() && !opts_.obj_cache_dir->empty()) {
        base = *opts_.obj_cache_dir;
    } else {
        std::string env_dir = tool_env::get_string(tool_env::EnvVar::OBJ_CACHE_DIR);
        if (!env_dir.empty()) base = env_dir;
        else base = opts_.work_dir.has_value() ? *opts_.work_dir : temp_dir();
    }
    if (starts_with(lower_ascii(basename(base)), kObjCacheDirName)) {
        root_ = base;
    } else {
        root_ = join_path(base, kObjCacheDirName);
    }
    std::string pp_env_dir = tool_env::get_string(tool_env::EnvVar::PREPROCESS_CACHE_DIR);
    if (pp_env_dir.empty()) pp_env_dir = tool_env::get_string(tool_env::EnvVar::PP_CACHE_DIR);
    if (!pp_env_dir.empty()) {
        if (starts_with(lower_ascii(basename(pp_env_dir)), kPpCacheDirName)) {
            pp_root_ = pp_env_dir;
        } else {
            pp_root_ = join_path(pp_env_dir, kPpCacheDirName);
        }
    } else {
        std::string pp_base = dirname(root_);
        if (pp_base.empty()) pp_base = ".";
        pp_root_ = join_path(pp_base, kPpCacheDirName);
    }
    pp_enabled_ = enabled_ && !pp_env_disabled_;
    binary_ = shared_binary_hash_cache(join_path(root_, ".tool_hash_cache.json"), enabled_);
    if (enabled_) {
        std::string fp;
        auto append_tool = [&](const char* label, const std::optional<std::string>& path) {
            fp += label;
            fp.push_back('=');
            fp += path.has_value() ? hash_provider_hash(*path) : std::string();
            fp.push_back('\0');
        };
        append_tool("front", tools_.front);
        append_tool("front_gpu", tools_.front_gpu);
        append_tool("gpu2exe", tools_.gpu2exe);
        append_tool("cl", tools_.cl);
        tool_fingerprint_ = sha256_hex(fp);
    }
}

ObjectCacheHook::~ObjectCacheHook() = default;

bool ObjectCacheHook::enabled() const { return enabled_; }

std::string ObjectCacheHook::lookup_key(const std::string& source, const std::string& kind) const {
    std::string h;
    h += "v" + std::to_string(kObjCacheVersion);
    h.push_back('\0');
    h += normcase_path(absolute_path(source));
    h.push_back('\0');
    h += sha256_file_hex(source);
    h.push_back('\0');
    h += kind;
    h.push_back('\0');
    for (const std::string& flag : flags_) {
        h += flag;
        h.push_back('\0');
    }
    const char* mode = "pch=%d\ngpu_front=%d\ndirect_ir=%d\nnormalize_abi=%d\nshow_includes=%d\ncpu_o2=%d\n";
    char mode_buf[256];
    std::snprintf(mode_buf, sizeof(mode_buf), mode, opts_.pch ? 1 : 0, opts_.gpu_front ? 1 : 0,
                  opts_.direct_ir ? 1 : 0, opts_.normalize_abi ? 1 : 0, show_includes_ ? 1 : 0,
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
    return sha256_hex(h);
}

std::string ObjectCacheHook::manifest_key(const std::string& source, const std::string& kind) const {
    std::string h;
    h += "ppv" + std::to_string(kPpManifestVersion);
    h.push_back('\0');
    h += normcase_path(absolute_path(source));
    h.push_back('\0');
    h += kind;
    h.push_back('\0');
    for (const std::string& flag : flags_) {
        h += flag;
        h.push_back('\0');
    }
    const char* mode = "pch=%d\ngpu_front=%d\ndirect_ir=%d\nnormalize_abi=%d\nshow_includes=%d\ncpu_o2=%d\n";
    char mode_buf[256];
    std::snprintf(mode_buf, sizeof(mode_buf), mode, opts_.pch ? 1 : 0, opts_.gpu_front ? 1 : 0,
                  opts_.direct_ir ? 1 : 0, opts_.normalize_abi ? 1 : 0, show_includes_ ? 1 : 0,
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
    return sha256_hex(h);
}

struct RawDep {
    std::string path;
    long long mtime_ns = 0;
    long long size = 0;
};

static std::optional<RawDep> resolve_dep_path(const std::string& raw_path,
                                              const std::string& source,
                                              const std::vector<std::string>& include_dirs,
                                              const std::string& cwd) {
    if (raw_path.empty()) return std::nullopt;
    std::string clean = replace_all(raw_path, "\\\\", "\\");
    std::vector<std::string> candidates;
    if (is_abs_path(clean)) candidates.push_back(clean);
    if (!is_abs_path(clean)) {
        candidates.push_back(join_path(cwd, clean));
        for (const std::string& inc : include_dirs) candidates.push_back(join_path(inc, clean));
        candidates.push_back(join_path(dirname(absolute_path(source)), clean));
    }
    std::string source_abs = normcase_path(absolute_path(source));
    for (const std::string& candidate : candidates) {
        std::string abs_path = absolute_path(candidate);
        if (normcase_path(abs_path) == source_abs) continue;
        FileStat st = stat_file(abs_path);
        if (!st.ok) continue;
        if (file_exists(abs_path)) {
            RawDep dep;
            dep.path = abs_path;
            dep.mtime_ns = st.mtime_ns;
            dep.size = st.size;
            return dep;
        }
    }
    return std::nullopt;
}

static bool path_refers_to_source(const std::string& raw_path, const std::string& source,
                                  const std::vector<std::string>& include_dirs,
                                  const std::string& cwd) {
    if (raw_path.empty()) return false;
    std::string clean = replace_all(raw_path, "\\\\", "\\");
    std::vector<std::string> candidates;
    if (is_abs_path(clean)) candidates.push_back(clean);
    if (!is_abs_path(clean)) {
        candidates.push_back(join_path(cwd, clean));
        for (const std::string& inc : include_dirs) candidates.push_back(join_path(inc, clean));
        candidates.push_back(join_path(dirname(absolute_path(source)), clean));
    }
    std::string source_abs = normcase_path(absolute_path(source));
    for (const std::string& candidate : candidates) {
        if (normcase_path(absolute_path(candidate)) == source_abs) return true;
    }
    return false;
}

std::vector<ObjectCacheHook::Dep> ObjectCacheHook::deps_from_pre(const std::string& pre_path,
                                                                  const std::string& source,
                                                                  const std::string& include_log,
                                                                  bool* all_resolved) {
    std::map<std::string, Dep> deps;
    bool complete = true;
    std::string cwd = current_dir();
    auto data = read_file_bytes(pre_path);
    if (!data) complete = false;
    if (data) {
        const std::string& text = *data;
        size_t start = 0;
        while (start < text.size()) {
            size_t nl = text.find('\n', start);
            size_t end = (nl == std::string::npos) ? text.size() : nl + 1;
            std::string raw = text.substr(start, end - start);
            start = end;
            if (!(starts_with(raw, "#line ") || starts_with(raw, "# "))) continue;
            size_t q1 = raw.find('"');
            size_t q2 = raw.rfind('"');
            if (q1 == std::string::npos || q2 == std::string::npos || q2 <= q1) continue;
            std::string path = raw.substr(q1 + 1, q2 - q1 - 1);
            auto dep = resolve_dep_path(path, source, include_dirs_, cwd);
            if (!dep) {
                if (path.empty() || !path_refers_to_source(path, source, include_dirs_, cwd)) {
                    complete = false;
                }
                continue;
            }
            Dep d;
            d.path = dep->path;
            d.mtime_ns = dep->mtime_ns;
            d.size = dep->size;
            deps[normcase_path(d.path)] = d;
        }
    }
    for (const std::string& raw_line : split_lines(include_log)) {
        std::string low = lower_ascii(raw_line);
        size_t pos = low.find("including file:");
        if (pos == std::string::npos) continue;
        std::string path = trim_copy(raw_line.substr(pos + std::string("including file:").size()));
        auto dep = resolve_dep_path(path, source, include_dirs_, cwd);
        if (!dep) {
            if (path.empty() || !path_refers_to_source(path, source, include_dirs_, cwd)) {
                complete = false;
            }
            continue;
        }
        Dep d;
        d.path = dep->path;
        d.mtime_ns = dep->mtime_ns;
        d.size = dep->size;
        deps[normcase_path(d.path)] = d;
    }
    std::vector<Dep> out;
    out.reserve(deps.size());
    for (auto& kv : deps) {
        kv.second.sha256 = hash_provider_hash(kv.second.path);
        out.push_back(kv.second);
    }
    if (all_resolved) *all_resolved = complete;
    return out;
}

ObjectCacheHook::Hit ObjectCacheHook::lookup(const std::string& source,
                                             const std::string& kind) {
    Hit miss;
    if (!enabled_) return miss;
    std::string key = lookup_key(source, kind);
    std::string entry_dir = join_path(root_, key);
    std::string manifest_path = join_path(entry_dir, kObjCacheManifest);
    std::lock_guard<std::mutex> lock(g_obj_cache_mutex);
    auto manifest_data = read_file_bytes(manifest_path);
    if (!manifest_data) return miss;
    auto parsed = JsonValue::parse(*manifest_data);
    if (!parsed || !parsed->is_object()) return miss;
    const JsonValue& manifest = *parsed;
    auto get_int64 = [](const JsonValue& v, long long& out) -> bool {
        if (v.is_int()) {
            out = v.i;
            return true;
        }
        if (v.type == JsonValue::Type::Double) {
            out = static_cast<long long>(v.d);
            return true;
        }
        if (v.is_bool()) {
            out = v.b ? 1 : 0;
            return true;
        }
        return false;
    };
    const JsonValue* version = manifest.get("version");
    long long vnum = 0;
    if (!version || !get_int64(*version, vnum) || vnum != kObjCacheVersion) return miss;
    const JsonValue* key_field = manifest.get("key");
    if (!key_field || !key_field->is_string() || key_field->s != key) return miss;
    const JsonValue* src_sha = manifest.get("source_sha256");
    if (!src_sha || !src_sha->is_string() || src_sha->s != sha256_file_hex(source)) return miss;
    const JsonValue* deps = manifest.get("deps");
    if (!deps || !deps->is_array()) return miss;
    std::vector<std::string> dep_paths;
    dep_paths.reserve(deps->arr.size());
    for (const JsonValue& dep : deps->arr) {
        if (!dep.is_array() || (dep.arr.size() != 3 && dep.arr.size() != 4)) return miss;
        std::string dep_path = dep.arr[0].is_string() ? dep.arr[0].s
                                                      : json_to_display_string(dep.arr[0]);
        long long dep_mtime = 0;
        long long dep_size = 0;
        if (!get_int64(dep.arr[1], dep_mtime) || !get_int64(dep.arr[2], dep_size)) return miss;
        FileStat st = stat_file(dep_path);
        if (!st.ok) return miss;
        if (st.mtime_ns != dep_mtime || st.size != dep_size) return miss;
        if (dep.arr.size() == 4) {
            std::string expected = dep.arr[3].is_string() ? dep.arr[3].s
                                                          : json_to_display_string(dep.arr[3]);
            if (hash_provider_hash(dep_path) != expected) return miss;
        }
        if (!dep_path.empty()) dep_paths.push_back(dep_path);
    }
    std::string object_name = kObjCacheObject;
    const JsonValue* object_field = manifest.get("object");
    if (object_field && json_truthy(*object_field)) {
        if (!object_field->is_string()) return miss;
        object_name = object_field->s;
    }
    std::string object_path = join_path(entry_dir, object_name);
    long long osize = file_size(object_path);
    if (osize < 0) return miss;
    long long expected_size = -1;
    const JsonValue* size_field = manifest.get("size");
    if (size_field) {
        if (!get_int64(*size_field, expected_size)) return miss;
    }
    if (osize <= 0 || osize != expected_size) return miss;
    const JsonValue* obj_sha = manifest.get("object_sha256");
    if (obj_sha && obj_sha->is_string()) {
        if (sha256_file_hex(object_path) != obj_sha->s) return miss;
    }
    std::vector<std::string> notes;
    const JsonValue* notes_field = manifest.get("include_notes");
    if (notes_field && notes_field->is_array()) {
        for (const JsonValue& n : notes_field->arr) notes.push_back(json_to_display_string(n));
    }
    touch_dir_mtime(entry_dir);
    Hit hit;
    hit.hit = true;
    hit.object_path = object_path;
    hit.include_notes = notes;
    hit.deps = std::move(dep_paths);
    return hit;
}

ObjectCacheHook::Hit ObjectCacheHook::lookup_manifest(const std::string& source,
                                                     const std::string& kind) {
    Hit miss;
    if (!pp_enabled_) return miss;
    std::string mkey = manifest_key(source, kind);
    std::string manifest_path = join_path(pp_root_, mkey + ".json");
    std::string source_abs = absolute_path(source);
    std::string source_norm = normcase_path(source_abs);
    std::lock_guard<std::mutex> lock(g_obj_cache_mutex);
    auto invalid = [&]() {
        remove_file(manifest_path);
        return miss;
    };
    JsonValue parsed_manifest;
    const JsonValue* manifest_ptr = nullptr;
    auto manifest_data = read_file_bytes(manifest_path);
    if (!manifest_data) return miss;
    auto parsed = JsonValue::parse(*manifest_data);
    if (!parsed || !parsed->is_object()) return invalid();
    parsed_manifest = std::move(*parsed);
    manifest_ptr = &parsed_manifest;
    const JsonValue& manifest = *manifest_ptr;
    const JsonValue* version = manifest.get("version");
    long long vnum = 0;
    if (!version || !json_to_int64(*version, vnum) || vnum != kPpManifestVersion) {
        return invalid();
    }
    const JsonValue* key_field = manifest.get("key");
    if (!key_field || !key_field->is_string() || key_field->s != mkey) return invalid();
    const JsonValue* tool_field = manifest.get("tool_fingerprint");
    if (!tool_field || !tool_field->is_string() || tool_field->s != tool_fingerprint_) {
        return invalid();
    }
    const JsonValue* complete_field = manifest.get("complete");
    if (!complete_field || !complete_field->is_bool() || !complete_field->b) return invalid();
    const JsonValue* entry_field = manifest.get("entry");
    if (!entry_field || !entry_field->is_string() || !is_hex64(entry_field->s)) {
        return invalid();
    }
    const JsonValue* source_field = manifest.get("source");
    if (!source_field || !source_field->is_array() || source_field->arr.size() != 3) {
        return invalid();
    }
    const std::vector<JsonValue>& src = source_field->arr;
    if (!src[0].is_string() || !is_abs_path(src[0].s)) return invalid();
    if (normcase_path(src[0].s) != source_norm) return invalid();
    long long src_mtime = 0;
    long long src_size = 0;
    if (!json_to_int64(src[1], src_mtime) || !json_to_int64(src[2], src_size)) {
        return invalid();
    }
    FileStat sst = stat_file(source_abs);
    if (!sst.ok || sst.is_dir || sst.mtime_ns != src_mtime || sst.size != src_size) {
        return invalid();
    }
    const JsonValue* deps = manifest.get("deps");
    if (!deps || !deps->is_array()) return invalid();
    std::vector<std::string> dep_paths;
    dep_paths.reserve(deps->arr.size());
    for (const JsonValue& dep : deps->arr) {
        if (!dep.is_array() || dep.arr.size() != 3) return invalid();
        if (!dep.arr[0].is_string() || !is_abs_path(dep.arr[0].s)) return invalid();
        long long dep_mtime = 0;
        long long dep_size = 0;
        if (!json_to_int64(dep.arr[1], dep_mtime) || !json_to_int64(dep.arr[2], dep_size)) {
            return invalid();
        }
        FileStat dst = stat_file(dep.arr[0].s);
        if (!dst.ok || dst.is_dir || dst.mtime_ns != dep_mtime || dst.size != dep_size) {
            return invalid();
        }
        dep_paths.push_back(dep.arr[0].s);
    }
    const JsonValue* size_field = manifest.get("size");
    long long expected_size = -1;
    if (!size_field || !json_to_int64(*size_field, expected_size) || expected_size <= 0) {
        return invalid();
    }
    std::string entry_dir = join_path(root_, entry_field->s);
    std::string object_path = join_path(entry_dir, kObjCacheObject);
    FileStat ost = stat_file(object_path);
    if (!ost.ok || ost.is_dir || ost.size <= 0 || ost.size != expected_size) {
        return invalid();
    }
    const JsonValue* obj_sha = manifest.get("object_sha256");
    if (obj_sha && obj_sha->is_string()) {
        if (sha256_file_hex(object_path) != obj_sha->s) return invalid();
    }
    std::vector<std::string> notes;
    const JsonValue* notes_field = manifest.get("include_notes");
    if (notes_field) {
        if (!notes_field->is_array()) return invalid();
        for (const JsonValue& n : notes_field->arr) {
            if (!n.is_string()) return invalid();
            notes.push_back(n.s);
        }
    }
    Hit hit;
    hit.hit = true;
    hit.object_path = object_path;
    hit.include_notes = std::move(notes);
    hit.deps = std::move(dep_paths);
    hit.manifest_path = manifest_path;
    return hit;
}

void ObjectCacheHook::store_manifest_locked(const std::string& source, const std::string& kind,
                                            const std::string& obj_key, long long obj_size,
                                            const std::string& obj_sha256,
                                            const std::vector<Dep>& deps,
                                            const std::vector<std::string>& notes) {
    if (!pp_enabled_) return;
    std::string source_abs = absolute_path(source);
    FileStat sst = stat_file(source_abs);
    if (!sst.ok || sst.is_dir) return;
    std::string mkey = manifest_key(source, kind);
    JsonValue manifest = JsonValue::make_object();
    manifest.set("version", JsonValue::make_int(kPpManifestVersion));
    manifest.set("key", JsonValue::make_string(mkey));
    manifest.set("entry", JsonValue::make_string(obj_key));
    manifest.set("complete", JsonValue::make_bool(true));
    manifest.set("tool_fingerprint", JsonValue::make_string(tool_fingerprint_));
    JsonValue src = JsonValue::make_array();
    src.push(JsonValue::make_string(source_abs));
    src.push(JsonValue::make_int(sst.mtime_ns));
    src.push(JsonValue::make_int(sst.size));
    manifest.set("source", std::move(src));
    JsonValue deps_json = JsonValue::make_array();
    for (const Dep& dep : deps) {
        JsonValue d = JsonValue::make_array();
        d.push(JsonValue::make_string(dep.path));
        d.push(JsonValue::make_int(dep.mtime_ns));
        d.push(JsonValue::make_int(dep.size));
        deps_json.push(std::move(d));
    }
    manifest.set("deps", std::move(deps_json));
    manifest.set("size", JsonValue::make_int(obj_size));
    manifest.set("object_sha256", JsonValue::make_string(obj_sha256));
    JsonValue notes_json = JsonValue::make_array();
    for (const std::string& note : notes) notes_json.push(JsonValue::make_string(note));
    manifest.set("include_notes", std::move(notes_json));
    manifest.set("created_ns", JsonValue::make_int(time_ns()));
    create_dirs(pp_root_);
    unsigned long long seq = g_temp_seq.fetch_add(1);
    std::string tmp = join_path(
        pp_root_, ".m" + std::to_string(static_cast<unsigned long>(GetCurrentProcessId())) + "." +
                       std::to_string(seq) + ".tmp");
    if (!write_file_bytes(tmp, manifest.dump(true))) {
        remove_file(tmp);
        return;
    }
    std::string dst_path = join_path(pp_root_, mkey + ".json");
    std::wstring wtmp = wide_path(tmp);
    std::wstring wdst = wide_path(dst_path);
    if (!MoveFileExW(wtmp.c_str(), wdst.c_str(), MOVEFILE_REPLACE_EXISTING)) {
        remove_file(tmp);
        return;
    }
}

bool ObjectCacheHook::has_cache_hit(const std::string& source, const std::string& kind) {
    if (!enabled_) return false;
    if (pp_enabled_) {
        Hit hit = lookup_manifest(source, kind);
        if (hit.hit) return true;
    }
    Hit hit = lookup(source, kind);
    return hit.hit;
}

bool ObjectCacheHook::restore(const Hit& hit, const std::string& obj_abs) {
    if (!hit.hit) return false;
    std::string out_dir = dirname(obj_abs);
    if (out_dir.empty()) out_dir = ".";
    if (!create_dirs(out_dir)) return false;
    std::lock_guard<std::mutex> lock(g_obj_cache_mutex);
    if (!file_exists(hit.object_path)) return false;
    std::string tmp;
    for (int attempt = 0; attempt < 100; ++attempt) {
        unsigned long long seq = g_temp_seq.fetch_add(1);
        tmp = join_path(out_dir, ".objcache_" +
                                     std::to_string(static_cast<unsigned long>(GetCurrentProcessId())) +
                                     "_" + std::to_string(seq));
        if (!file_exists(tmp)) break;
        tmp.clear();
    }
    if (tmp.empty()) return false;
    if (!copy_file_bytes(hit.object_path, tmp)) {
        remove_file(tmp);
        return false;
    }
    std::wstring wtmp = wide_path(tmp);
    std::wstring wobj = wide_path(obj_abs);
    if (!MoveFileExW(wtmp.c_str(), wobj.c_str(), MOVEFILE_REPLACE_EXISTING)) {
        remove_file(tmp);
        return false;
    }
    return true;
}

ObjCacheHit ObjectCacheHook::lookup_restore(const std::string& source, const std::string& kind,
                                            const std::string& obj_abs,
                                            const std::vector<std::string>& normalized_flags,
                                            bool show_includes) {
    (void)normalized_flags;
    (void)show_includes;
    ObjCacheHit out;
    if (!enabled_) return out;
    if (pp_enabled_) {
        Hit hit = lookup_manifest(source, kind);
        if (hit.hit) {
            if (restore(hit, obj_abs)) {
                touch_dir_mtime(dirname(hit.object_path));
                out.hit = true;
                out.include_notes = hit.include_notes;
                out.deps = hit.deps;
                return out;
            }
            {
                std::lock_guard<std::mutex> lock(g_obj_cache_mutex);
                remove_file(hit.manifest_path);
            }
        }
    }
    Hit hit = lookup(source, kind);
    if (!hit.hit) return out;
    if (!restore(hit, obj_abs)) return out;
    out.hit = true;
    out.include_notes = hit.include_notes;
    out.deps = hit.deps;
    return out;
}

void ObjectCacheHook::store(const std::string& source, const std::string& kind,
                            const std::string& obj_abs, const std::string& pre_path,
                            const std::string& include_log, const std::string& pch_digest,
                            const std::vector<std::string>& normalized_flags,
                            bool show_includes) {
    (void)normalized_flags;
    (void)show_includes;
    if (!enabled_) return;
    if (pre_path.empty() || !file_exists(pre_path)) return;
    long long obj_size = file_size(obj_abs);
    if (obj_size <= 0 || obj_size > limit_bytes_) return;
    std::string key = lookup_key(source, kind);
    std::string source_sha = sha256_file_hex(source);
    std::string pre_sha = sha256_file_hex(pre_path);
    bool deps_complete = false;
    std::vector<Dep> deps = pre_sha.empty()
                                ? std::vector<Dep>{}
                                : deps_from_pre(pre_path, source, include_log, &deps_complete);
    std::vector<std::string> notes;
    if (!include_log.empty()) notes = show_includes_lines(include_log);
    std::string full_src;
    full_src += key;
    full_src += pre_sha;
    full_src += pch_digest;
    for (const Dep& dep : deps) {
        full_src += dep.path + "|" + std::to_string(dep.mtime_ns) + "|" +
                    std::to_string(dep.size) + "|" + dep.sha256 + "|";
    }
    std::string full_key = sha256_hex(full_src);
    std::string entry_dir = join_path(root_, key);
    std::string object_path = join_path(entry_dir, kObjCacheObject);

    JsonValue manifest = JsonValue::make_object();
    manifest.set("version", JsonValue::make_int(kObjCacheVersion));
    manifest.set("key", JsonValue::make_string(key));
    manifest.set("full_key", JsonValue::make_string(full_key));
    manifest.set("object", JsonValue::make_string(kObjCacheObject));
    manifest.set("object_path", JsonValue::make_string(object_path));
    manifest.set("size", JsonValue::make_int(obj_size));
    manifest.set("output_size", JsonValue::make_int(obj_size));
    const std::string obj_sha = sha256_file_hex(obj_abs);
    manifest.set("object_sha256", JsonValue::make_string(obj_sha));
    manifest.set("source", JsonValue::make_string(absolute_path(source)));
    manifest.set("source_sha256", JsonValue::make_string(source_sha));
    manifest.set("preprocessed_sha256", JsonValue::make_string(pre_sha));
    JsonValue flags_json = JsonValue::make_array();
    for (const std::string& flag : flags_) flags_json.push(JsonValue::make_string(flag));
    manifest.set("flags", std::move(flags_json));
    manifest.set("kind", JsonValue::make_string(kind));
    manifest.set("pch_digest", JsonValue::make_string(pch_digest));
    manifest.set("tool_fingerprint", JsonValue::make_string(tool_fingerprint_));
    JsonValue deps_json = JsonValue::make_array();
    for (const Dep& dep : deps) {
        JsonValue d = JsonValue::make_array();
        d.push(JsonValue::make_string(dep.path));
        d.push(JsonValue::make_int(dep.mtime_ns));
        d.push(JsonValue::make_int(dep.size));
        d.push(JsonValue::make_string(dep.sha256));
        deps_json.push(std::move(d));
    }
    manifest.set("deps", std::move(deps_json));
    JsonValue notes_json = JsonValue::make_array();
    for (const std::string& note : notes) notes_json.push(JsonValue::make_string(note));
    manifest.set("include_notes", std::move(notes_json));
    manifest.set("created_ns", JsonValue::make_int(time_ns()));

    std::lock_guard<std::mutex> lock(g_obj_cache_mutex);
    create_dirs(root_);
    create_dirs(entry_dir);
    unsigned long long seq = g_temp_seq.fetch_add(1);
    std::string suffix = std::to_string(static_cast<unsigned long>(GetCurrentProcessId())) + "." +
                         std::to_string(seq);
    // Keep temp names short: the cache entry directory already includes a 64-char
    // content key, and paths near MAX_PATH (260) must still fit during publish.
    std::string tmp_obj = join_path(entry_dir, ".o" + suffix + ".tmp");
    std::string tmp_manifest = join_path(entry_dir, ".m" + suffix + ".tmp");
    bool ok = true;
    if (!copy_file_bytes(obj_abs, tmp_obj)) ok = false;
    if (ok) {
        std::wstring wtmp = wide_path(tmp_obj);
        std::wstring wobj = wide_path(object_path);
        if (!MoveFileExW(wtmp.c_str(), wobj.c_str(), MOVEFILE_REPLACE_EXISTING)) ok = false;
    }
    if (ok) {
        if (!write_file_bytes(tmp_manifest, manifest.dump(true))) {
            ok = false;
        } else {
            std::wstring wtmp = wide_path(tmp_manifest);
            std::wstring wman = wide_path(join_path(entry_dir, kObjCacheManifest));
            if (!MoveFileExW(wtmp.c_str(), wman.c_str(), MOVEFILE_REPLACE_EXISTING)) ok = false;
        }
    }
    if (file_exists(tmp_obj)) remove_file(tmp_obj);
    if (file_exists(tmp_manifest)) remove_file(tmp_manifest);
    if (ok) {
        evict_locked();
        if (!pre_sha.empty() && deps_complete && file_exists(object_path)) {
            store_manifest_locked(source, kind, key, obj_size, obj_sha, deps, notes);
        }
    }
}

void ObjectCacheHook::evict_locked() {
    if (!dir_exists(root_)) return;
    struct Entry {
        long long mtime_ns = 0;
        long long size = 0;
        std::string path;
    };
    std::vector<Entry> entries;
    long long total = 0;
    std::error_code ec;
    fs::directory_iterator it(upath(root_), ec);
    if (ec) return;
    for (const auto& de : it) {
        std::error_code st_ec;
        if (!de.is_directory(st_ec) || st_ec) continue;
        long long size = 0;
        std::error_code walk_ec;
        fs::recursive_directory_iterator walk(de.path(), walk_ec);
        if (!walk_ec) {
            for (const auto& item : walk) {
                std::error_code fec;
                if (item.is_regular_file(fec) && !fec) {
                    auto fsz = fs::file_size(item.path(), fec);
                    if (!fec) size += static_cast<long long>(fsz);
                }
            }
        }
        FileStat st = stat_file(path_utf8(de.path()));
        Entry e;
        e.mtime_ns = st.ok ? st.mtime_ns : 0;
        e.size = size;
        e.path = path_utf8(de.path());
        entries.push_back(e);
        total += size;
    }
    if (total <= limit_bytes_) return;
    std::sort(entries.begin(), entries.end(), [](const Entry& a, const Entry& b) {
        if (a.mtime_ns != b.mtime_ns) return a.mtime_ns < b.mtime_ns;
        if (a.size != b.size) return a.size < b.size;
        return a.path < b.path;
    });
    for (const Entry& e : entries) {
        if (total <= limit_bytes_) break;
        remove_tree(e.path);
        total -= e.size;
    }
}

}  // namespace drv
