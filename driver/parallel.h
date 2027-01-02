#pragma once

#include <string>
#include <vector>

#include "compile.h"
#include "options.h"
#include "pch.h"
#include "process.h"

namespace drv {

// Port of compile_many_parallel from scripts/compiler_driver.py (main 6e272e9):
// thread pool (jobs), GPU batch queue/waves, work-steal/CPU-steal, memory slots,
// per-TU object cache hook, and PCH prepass/emit via PchEmitter.
int compile_many_parallel(const std::vector<std::string>& sources, const ClInfo& cl_info,
                          const Options& opts, const Tools& tools, const std::string& root,
                          ObjCacheHook* cache, PchEmitter* pch_emitter = nullptr);
int compile_many_targets(const std::vector<BatchTarget>& targets, const ClInfo& cl_info,
                         const Options& opts, const Tools& tools, const std::string& root,
                         ObjCacheHook* cache, PchEmitter* pch_emitter = nullptr);

}  // namespace drv
