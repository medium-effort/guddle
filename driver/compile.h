#pragma once

#include <string>
#include <vector>

#include "options.h"
#include "process.h"
#include "state.h"

namespace drv {

class BinaryHashCache;

struct CompileOutcome {
    bool ok = false;
    std::string message;
    int rc = 0;
};

struct ObjCacheHit {
    bool hit = false;
    std::vector<std::string> include_notes;
    std::vector<std::string> deps;
};

// Warm per-TU object cache hook (Agent 03 perf/warm-tu-cache, now on main).
// The native implementation of ObjectCache plugs in here; nullptr means the
// cache is disabled (native scaffold behavior until the hook is wired).
class ObjCacheHook {
public:
    virtual ~ObjCacheHook() = default;
    virtual bool enabled() const = 0;
    // Look up a cached object for source/kind; restore it to obj_abs when hit.
    virtual ObjCacheHit lookup_restore(const std::string& source, const std::string& kind,
                                       const std::string& obj_abs,
                                       const std::vector<std::string>& normalized_flags,
                                       bool show_includes) = 0;
    // Store a freshly produced object (pre_path may be empty for CPU O2 paths).
    virtual void store(const std::string& source, const std::string& kind,
                       const std::string& obj_abs, const std::string& pre_path,
                       const std::string& include_log, const std::string& pch_digest,
                       const std::vector<std::string>& normalized_flags,
                       bool show_includes) = 0;
    // Shared stat-keyed binary hash sidecar when the hook has one.
    virtual BinaryHashCache* binary_hash_cache() const { return nullptr; }
};

CompileOutcome compile_tu(const std::string& source, const std::string& obj,
                          const std::string& kind, const ClInfo& cl_info, const Options& opts,
                          const Tools& tools, const std::string& root,
                          ObjCacheHook* cache = nullptr);

std::string classify_front_failure(const RunResult& result, const std::string& output_path,
                                   bool direct_ir);
std::pair<std::string, std::string> classify_gpu_failure(const RunResult& result,
                                                         const std::string& object_path);

}  // namespace drv
