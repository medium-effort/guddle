#include "doctest.h"
#include "tool_env.h"

#include <algorithm>
#include <string>
#include <vector>

using namespace drv::tool_env;

TEST_CASE("canonical tool prefix derivation") {
    CHECK(canonical_prefix("gpu2exe") == "GPU2EXE_");
    CHECK(canonical_prefix("guddle") == "GUDDLE_");
    CHECK(canonical_prefix("my-tool") == "MY_TOOL_");
    CHECK(canonical_prefix("  my tool  ") == "MY_TOOL_");
}

TEST_CASE("env names derive from contract tool name") {
    const std::string prefix = env_prefix();
    CHECK(env_name(EnvVar::ROOT) == prefix + "ROOT");
    CHECK(env_name(EnvVar::COMDAT_MEMO) == prefix + "COMDAT_MEMO");
    const std::vector<std::string> names = env_names(EnvVar::ROOT);
    CHECK(!names.empty());
    CHECK(names.front() == prefix + "ROOT");
    CHECK(std::find(names.begin(), names.end(), "GPU2EXE_ROOT") != names.end());
}

TEST_CASE("env contract metadata covers forwarding and cache keys") {
    const std::vector<std::string> forwarded = forwarded_env_names();
    const std::string prefix = env_prefix();
    for (const char* suffix : {"COMDAT_MEMO", "COMDAT_MEMO_MB", "COMDAT_MEMO_STATS",
                               "PASSES", "SERVER_MICROBATCH_MS"}) {
        const std::string expected = prefix + suffix;
        CHECK(std::find(forwarded.begin(), forwarded.end(), expected) != forwarded.end());
    }
    const std::vector<std::string> fixed = fixed_env_names();
    CHECK(std::find(fixed.begin(), fixed.end(), "PATH") != fixed.end());
    const auto cache_pairs = cache_key_env_pairs();
    auto has_pair = [&](const std::string& suffix) {
        for (const auto& pair : cache_pairs) {
            if (pair.first == suffix) return true;
        }
        return false;
    };
    CHECK(has_pair("COMDAT_MEMO"));
    CHECK(has_pair("SERVER_MICROBATCH_MS"));
    CHECK(has_pair("PASSES"));
}
