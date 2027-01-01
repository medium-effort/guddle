#pragma once

#include <cstdint>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "options.h"

namespace drv {

constexpr const char* kPchMagic = "GXPCH001";
constexpr size_t kPchMaxGroups = 12;
constexpr size_t kPchMarkerScan = 256;
constexpr size_t kPchCandidateLimit = 24;

struct PchMarker {
    uint64_t offset = 0;
    std::string path;
};

struct PchPlan {
    std::optional<std::string> anchor;
    std::vector<size_t> idxs;
    std::vector<uint64_t> offsets;
    std::string prefix;
    uint64_t common = 0;
};

bool pch_cache_file_valid(const std::string& path);
std::string pch_front_fingerprint(const std::string& front_path);
std::vector<PchMarker> pch_marker_offsets(const std::string& path);
std::pair<std::optional<std::string>, std::vector<uint64_t>> pch_common_anchor_from_markers(
    const std::vector<std::vector<PchMarker>>& marker_lists);
uint64_t longest_common_prefix_len(const std::vector<std::string>& paths,
                                   const std::vector<uint64_t>& skips);
bool pch_leading_is_inert_bytes(const std::string& data);
bool pch_prelude_is_inert(const std::string& path, uint64_t limit);
std::string pch_prefix_skip_reason(const std::string& prefix);
bool pch_prefix_is_meaningful(const std::string& prefix);
std::vector<PchPlan> pch_plan_groups(
    const std::vector<std::string>& files,
    const std::optional<std::vector<std::vector<PchMarker>>>& marker_lists = std::nullopt);
std::string pch_cache_digest(const std::string& prefix_bytes,
                             const std::string& front_fingerprint_hex);
std::string pch_cache_path(const Options& opts, const std::string& digest);

struct PchMeta {
    bool cache_hit = false;
    std::string digest;
};

struct PchBuildOutcome {
    bool ok = false;
    std::string path;
};

// Hook boundary for PCH snapshot emission. CachedPchEmitter ports build_cached_pch
// from main 8d560a4 (private attempt directory, full GXPCH001 validation, concurrent
// publish recheck, shared front fingerprint, buffered verbose messages). parallel.cpp
// stages eligible plans, calls emit() from up to four workers, then replays results
// deterministically.
class PchEmitter {
public:
    virtual ~PchEmitter() = default;
    virtual PchBuildOutcome emit(const std::string& prefix_bytes, const std::string& front_path,
                                 const Options& opts, const std::string& tmp_root, bool verbose,
                                 PchMeta& meta, const std::string& front_fingerprint,
                                 std::vector<std::string>& messages) = 0;
};

class CachedPchEmitter : public PchEmitter {
public:
    PchBuildOutcome emit(const std::string& prefix_bytes, const std::string& front_path,
                         const Options& opts, const std::string& tmp_root, bool verbose,
                         PchMeta& meta, const std::string& front_fingerprint,
                         std::vector<std::string>& messages) override;
};

}  // namespace drv
