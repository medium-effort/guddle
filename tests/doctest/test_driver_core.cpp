#include "doctest.h"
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