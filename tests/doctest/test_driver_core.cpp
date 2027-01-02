#include "doctest.h"
#include "util.h"
#include "options.h"
#include <string>

TEST_CASE("replace_all") {
    using drv::replace_all;
    CHECK(replace_all("aXbXc", "X", "Y") == "aYbYc");
}

TEST_CASE("python_repr_string") {
    using drv::python_repr_string;
    CHECK(python_repr_string("abc") == "'abc'");
}