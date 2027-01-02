#include "doctest.h"
#include "options.h"
#include "util.h"
#include <string>
#include <vector>

TEST_CASE("parse_name_list basic") {
    using drv::parse_name_list;
    auto names = parse_name_list("a,b,c");
    CHECK(names.size() >= 1);
}

TEST_CASE("normalize_cl_flags keeps flags") {
    using drv::normalize_cl_flags;
    std::vector<std::string> flags = {"/nologo", "/std:c++20"};
    auto out = normalize_cl_flags(flags, true);
    CHECK(out.size() >= 1);
}