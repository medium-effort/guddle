#include "doctest.h"
#include "tool_env.h"

#include <algorithm>
#include <cstdlib>
#include <string>
#include <vector>

using namespace drv::tool_env;

namespace {

struct EnvGuard {
    struct Saved {
        std::string name;
        bool existed = false;
        std::string value;
    };
    std::vector<Saved> saved;

    void remember(const std::string& name) {
        for (const Saved& entry : saved) {
            if (entry.name == name) return;
        }
        const char* raw = std::getenv(name.c_str());
        saved.push_back(Saved{name, raw != nullptr, raw ? raw : ""});
    }
    void set(const std::string& name, const std::string& value) {
        remember(name);
        (void)_putenv_s(name.c_str(), value.c_str());
    }
    void clear(const std::string& name) {
        remember(name);
        (void)_putenv_s(name.c_str(), "");
    }
    void clear_all(EnvVar var) {
        for (const std::string& name : env_names(var)) clear(name);
    }
    ~EnvGuard() {
        for (auto it = saved.rbegin(); it != saved.rend(); ++it) {
            (void)_putenv_s(it->name.c_str(), it->existed ? it->value.c_str() : "");
        }
    }
};

}  // namespace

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

TEST_CASE("env prefix precedence uses bootstrap over legacy over default") {
    EnvGuard guard;
    const std::string bootstrap = drv::tool_env::generated::kToolNameEnv;
    const std::vector<std::string> legacy_tool = legacy_names(EnvVar::TOOL_NAME);
    REQUIRE(!legacy_tool.empty());
    const std::string legacy_name = legacy_tool.front();
    guard.clear(bootstrap);
    guard.clear(legacy_name);

    CHECK(tool_name() == default_tool_name());
    CHECK(env_prefix() == canonical_prefix(default_tool_name()));

    guard.set(legacy_name, "legacy-tool");
    CHECK(tool_name() == "legacy-tool");
    CHECK(env_prefix() == canonical_prefix("legacy-tool"));
    CHECK(env_name(EnvVar::ROOT) ==
          canonical_prefix("legacy-tool") + std::string(info(EnvVar::ROOT).suffix));

    guard.set(bootstrap, "  my-tool  ");
    CHECK(tool_name() == "my-tool");
    CHECK(env_prefix() == canonical_prefix("my-tool"));
    CHECK(env_name(EnvVar::ROOT) ==
          canonical_prefix("my-tool") + std::string(info(EnvVar::ROOT).suffix));
}

TEST_CASE("env contract lookup prefers canonical over legacy values") {
    EnvGuard guard;
    guard.set(drv::tool_env::generated::kToolNameEnv, "my-tool");
    const std::vector<std::string> names = env_names(EnvVar::ROOT);
    REQUIRE(names.size() >= 2);
    for (const std::string& name : names) guard.clear(name);
    CHECK_FALSE(env_is_set(EnvVar::ROOT));
    CHECK_FALSE(get_env(EnvVar::ROOT).has_value());

    const std::vector<std::string> legacy = legacy_names(EnvVar::ROOT);
    REQUIRE(!legacy.empty());
    const std::string canonical = names.front();
    const std::string legacy_name = legacy.front();
    REQUIRE(canonical != legacy_name);

    guard.set(legacy_name, "legacy-root");
    const auto legacy_value = get_env(EnvVar::ROOT);
    REQUIRE(legacy_value.has_value());
    CHECK(*legacy_value == "legacy-root");
    CHECK(get_string(EnvVar::ROOT) == "legacy-root");

    guard.set(canonical, "canonical-root");
    const auto canonical_value = get_env(EnvVar::ROOT);
    REQUIRE(canonical_value.has_value());
    CHECK(*canonical_value == "canonical-root");
    CHECK(get_string(EnvVar::ROOT) == "canonical-root");

    guard.clear(canonical);
    CHECK(get_string(EnvVar::ROOT) == "legacy-root");
}

TEST_CASE("env contract normalizes cache-key values") {
    EnvGuard guard;
    guard.clear(drv::tool_env::generated::kToolNameEnv);
    for (const std::string& legacy : legacy_names(EnvVar::TOOL_NAME)) {
        guard.clear(legacy);
    }
    guard.clear_all(EnvVar::DIRECT_IR);

    CHECK_FALSE(get_bool(EnvVar::DIRECT_IR));
    CHECK(normalized_env_value(EnvVar::DIRECT_IR) == "0");

    const std::string canonical = env_name(EnvVar::DIRECT_IR);
    guard.set(canonical, "off");
    CHECK_FALSE(get_bool(EnvVar::DIRECT_IR));
    CHECK(normalized_env_value(EnvVar::DIRECT_IR) == "0");

    guard.set(canonical, "YES");
    CHECK(get_bool(EnvVar::DIRECT_IR));
    CHECK(normalized_env_value(EnvVar::DIRECT_IR) == "1");

    bool found = false;
    for (const auto& pair : cache_key_env_pairs()) {
        if (pair.first == info(EnvVar::DIRECT_IR).suffix) {
            found = true;
            CHECK(pair.second == "1");
        }
    }
    CHECK(found);

    const auto parsed_int = parse_int_value(" 42 ");
    REQUIRE(parsed_int.has_value());
    CHECK(*parsed_int == 42);
    CHECK_FALSE(parse_int_value("not-a-number").has_value());
}
