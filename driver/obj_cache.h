#pragma once

#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

#include "compile.h"
#include "options.h"
#include "process.h"

namespace drv {

// Sidecar cache for cached_binary_hash(path):
// {"<normcase abs path>": [size, mtime_ns, sha256]}. When persist is false the
// cache stays in memory and never creates or updates the sidecar file.
class BinaryHashCache {
public:
    explicit BinaryHashCache(std::string sidecar_path, bool persist = true);
    std::string hash(const std::string& path);

private:
    struct SidecarEntry {
        long long size = 0;
        long long mtime_ns = 0;
        std::string sha256;
    };

    static bool to_int64(const JsonValue& v, long long& out);
    void ensure_sidecar_loaded_locked();
    void save_sidecar_locked();

    std::string sidecar_path_;
    bool persist_ = true;
    std::mutex mu_;
    bool loaded_ = false;
    std::map<std::string, std::string> memory_;
    std::map<std::string, SidecarEntry> sidecar_;
};

// Native port of ObjectCache from scripts/compiler_driver.py (main 6e272e9).
// Adds a stat-keyed sidecar cache for binary/dependency SHA-256 values so a fresh
// per-TU invocation does not re-read and hash the 24 MB toolchain binaries or all
// included headers on every warm object-cache hit. Key semantics and manifest
// layout stay byte-compatible with the Python driver.
class ObjectCacheHook : public ObjCacheHook {
public:
    ObjectCacheHook(const Options& opts, const Tools& tools,
                    const std::vector<std::string>& normalized_flags, bool show_includes);
    ~ObjectCacheHook() override;

    bool enabled() const override;
    // Validate that a warm hit exists without restoring the object or writing state.
    bool has_cache_hit(const std::string& source, const std::string& kind);
    ObjCacheHit lookup_restore(const std::string& source, const std::string& kind,
                               const std::string& obj_abs,
                               const std::vector<std::string>& normalized_flags,
                               bool show_includes) override;
    void store(const std::string& source, const std::string& kind, const std::string& obj_abs,
               const std::string& pre_path, const std::string& include_log,
               const std::string& pch_digest,
               const std::vector<std::string>& normalized_flags, bool show_includes) override;
    BinaryHashCache* binary_hash_cache() const override { return binary_.get(); }

    // Diagnostics used by tests/measurement.
    const std::string& root() const { return root_; }
    const std::string& tool_fingerprint() const { return tool_fingerprint_; }
    std::string lookup_key(const std::string& source, const std::string& kind) const;

private:
    struct Hit {
        bool hit = false;
        std::string object_path;
        std::vector<std::string> include_notes;
        std::vector<std::string> deps;
        std::string manifest_path;
    };

    struct Dep {
        std::string path;
        long long mtime_ns = 0;
        long long size = 0;
        std::string sha256;
    };

    Hit lookup(const std::string& source, const std::string& kind);
    Hit lookup_manifest(const std::string& source, const std::string& kind);
    bool restore(const Hit& hit, const std::string& obj_abs);
    std::vector<Dep> deps_from_pre(const std::string& pre_path, const std::string& source,
                                   const std::string& include_log,
                                   bool* all_resolved = nullptr);
    void store_manifest_locked(const std::string& source, const std::string& kind,
                               const std::string& obj_key, long long obj_size,
                               const std::string& obj_sha256,
                               const std::vector<Dep>& deps,
                               const std::vector<std::string>& notes);
    void evict_locked();
    std::string hash_provider_hash(const std::string& path);
    std::string manifest_key(const std::string& source, const std::string& kind) const;

    Options opts_;
    Tools tools_;
    std::vector<std::string> flags_;
    std::vector<std::string> include_dirs_;
    bool show_includes_ = false;
    long long limit_bytes_ = 0;
    bool enabled_ = false;
    bool pp_enabled_ = false;
    bool pp_env_disabled_ = false;
    std::string root_;
    std::string pp_root_;
    std::string tool_fingerprint_;
    std::shared_ptr<BinaryHashCache> binary_;
};

}  // namespace drv
