#define DOCTEST_CONFIG_IMPLEMENT_WITH_MAIN
#include "doctest.h"
#include "util.h"
#include "options.h"
#include <string>

TEST_CASE("lower_ascii") {
    using drv::lower_ascii;
    CHECK(lower_ascii("ABC") == "abc");
    CHECK(lower_ascii("aBc123") == "abc123");
}

TEST_CASE("trim_copy") {
    using drv::trim_copy;
    CHECK(trim_copy("  x  ") == "x");
    CHECK(trim_copy("\t\n") == "");
}

TEST_CASE("starts_with/ends_with") {
    using drv::starts_with;
    using drv::ends_with;
    CHECK(starts_with("abc", "ab"));
    CHECK(ends_with("abc", "bc"));
}