#include "doctest.h"
#include "steal_policy.h"
#include "util.h"
#include <string>

TEST_CASE("replace_all") {
    using drv::replace_all;
    CHECK(replace_all("aXbXc", "X", "Y") == "aYbYc");
}

TEST_CASE("lower_ascii") {
    using drv::lower_ascii;
    CHECK(lower_ascii("ABC") == "abc");
}

TEST_CASE("compute_steal_eligibility gates direct-ir to heavy C++ or failed fallback") {
    using drv::compute_steal_eligibility;

    // Non-direct-ir uses tu_bytes threshold regardless of kind.
    auto normal_c = compute_steal_eligibility(false, "c", "c", 1024, 70000, 65536, false, true);
    CHECK(normal_c.stealable);
    CHECK_FALSE(normal_c.direct_ir_steal);

    auto normal_small =
        compute_steal_eligibility(false, "cpp", "cpp", 1024, 16384, 65536, false, true);
    CHECK_FALSE(normal_small.stealable);

    // Direct-ir never steals C TUs.
    auto dir_c = compute_steal_eligibility(true, "c", "c", 200000, 200000, 65536, false, true);
    CHECK_FALSE(dir_c.stealable);
    CHECK_FALSE(dir_c.direct_ir_steal);

    // Healthy direct-ir C++ bundle uses source_bytes, not header-inflated tu_bytes.
    auto dir_small_src =
        compute_steal_eligibility(true, "cpp", "from_ir", 4096, 500000, 65536, false, true);
    CHECK_FALSE(dir_small_src.stealable);
    CHECK_FALSE(dir_small_src.direct_ir_steal);

    auto dir_heavy_src =
        compute_steal_eligibility(true, "cpp", "from_ir", 70000, 500000, 65536, false, true);
    CHECK(dir_heavy_src.stealable);
    CHECK(dir_heavy_src.direct_ir_steal);

    // Failed direct-ir C++ fallback stays stealable without drained-tail gating.
    auto dir_failed =
        compute_steal_eligibility(true, "cpp", "cpp", 1024, 1024, 65536, false, true);
    CHECK(dir_failed.stealable);
    CHECK_FALSE(dir_failed.direct_ir_steal);

    // Retry and missing cl.exe disable stealing in all modes.
    CHECK_FALSE(
        compute_steal_eligibility(true, "cpp", "from_ir", 200000, 200000, 65536, true, true)
            .stealable);
    CHECK_FALSE(
        compute_steal_eligibility(true, "cpp", "from_ir", 200000, 200000, 65536, false, false)
            .stealable);
}

TEST_CASE("is_steal_ready defers healthy direct-ir until front-end CPU tasks drain") {
    using drv::is_steal_ready;
    CHECK_FALSE(is_steal_ready(false, false, 0));
    CHECK(is_steal_ready(true, false, 2));
    CHECK(is_steal_ready(true, false, 0));
    CHECK_FALSE(is_steal_ready(true, true, 1));
    CHECK(is_steal_ready(true, true, 0));
}