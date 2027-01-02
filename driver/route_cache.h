#pragma once

#include <memory>
#include <string>
#include <vector>

#include "options.h"
#include "process.h"

namespace drv {

class BinaryHashCache;

// Native port of NegativeRouteCache from scripts/compiler_driver.py
// (perf/simd-batch-failure 562a4a9). Content-keyed cache for deterministic
// GPU route rejections (gpu2exe_unsupported_simd, gpu2exe_limit) stored under
// <work_dir>/gpu2exe_route_cache; a hit still runs the normal cl.exe fallback.
// Key and entry JSON layout stay byte-compatible with the Python driver.
class NegativeRouteCache {
public:
    NegativeRouteCache(const Options& opts, const Tools& tools,
                       const std::vector<std::string>& normalized_flags,
                       bool show_includes, BinaryHashCache* binary = nullptr);
    ~NegativeRouteCache();

    bool enabled() const { return enabled_; }
    std::string lookup(const std::string& source, const std::string& kind);
    bool record(const std::string& source, const std::string& kind,
                const std::string& reason);
    std::string key(const std::string& source, const std::string& kind) const;

    const std::string& root() const { return root_; }
    const std::string& tool_fingerprint() const { return tool_fingerprint_; }

private:
    struct EntryKey {
        std::string key;
        std::string source_sha;
    };

    EntryKey build_key(const std::string& source, const std::string& kind) const;
    std::string path_for(const std::string& key) const;

    Options opts_;
    Tools tools_;
    std::vector<std::string> flags_;
    bool show_includes_ = false;
    bool enabled_ = false;
    std::string root_;
    std::string tool_fingerprint_;
    std::unique_ptr<BinaryHashCache> owned_binary_;
    BinaryHashCache* binary_ = nullptr;
};

}  // namespace drv
