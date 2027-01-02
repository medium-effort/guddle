#pragma once

#include <string>

namespace drv {

struct StealEligibility {
    bool stealable = false;
    bool direct_ir_steal = false;
};

// Decide whether a GPU-queued TU is eligible for work-stealing to cl.exe.
// Under --direct-ir:
// - Only C++ TUs are eligible (C TUs stay on the GPU path).
// - Healthy direct-IR bundles (mode == "from_ir") require source_bytes >= steal_min_bytes
//   because shared preprocessed headers inflate tu_bytes equally across all C++ TUs.
// - TUs that already left direct-IR for the normal C fallback path (mode != "from_ir")
//   remain stealable without waiting for front-end CPU tasks to drain.
inline StealEligibility compute_steal_eligibility(bool direct_ir, const std::string& kind,
                                                  const std::string& mode,
                                                  long long source_bytes, long long tu_bytes,
                                                  long long steal_min_bytes, bool steal_retry,
                                                  bool has_cl) {
    StealEligibility out;
    if (steal_retry || !has_cl) return out;
    const long long threshold = steal_min_bytes > 0 ? steal_min_bytes : 0;
    if (direct_ir) {
        if (kind != "cpp") return out;
        const bool direct_ir_failed = (mode != "from_ir");
        const bool source_heavy = source_bytes >= threshold;
        if (direct_ir_failed || source_heavy) {
            out.stealable = true;
            out.direct_ir_steal = !direct_ir_failed;
        }
        return out;
    }
    if (tu_bytes >= threshold) {
        out.stealable = true;
    }
    return out;
}

// Gate stealing at dequeue time: healthy direct-IR bundles wait until all
// front-end CPU tasks have drained so cl.exe does not contend with memory-bound
// preprocessing and front-end workers.
inline bool is_steal_ready(bool stealable, bool direct_ir_steal, int front_cpu_active) {
    if (!stealable) return false;
    if (direct_ir_steal && front_cpu_active > 0) return false;
    return true;
}

}  // namespace drv
