#include "tool_env.h"

// This translation unit compiles the generated contract alongside the runtime
// header so build scripts verify both sides stay in sync.
static_assert(drv::tool_env::generated::kVarCount > 0,
              "env contract must declare at least one variable");
static_assert(drv::tool_env::generated::kFixedEnvCount > 0,
              "env contract must declare fixed environment variables");

namespace drv {
namespace tool_env {

const char* compiled_default_tool_name() {
    return generated::kDefaultToolName;
}

}  // namespace tool_env
}  // namespace drv
