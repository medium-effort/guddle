#include "doctest.h"
#include "depfile.h"
#include "util.h"

#include <string>
#include <vector>

namespace {

struct TempDir {
    std::string path;
    explicit TempDir(const char* prefix)
        : path(drv::make_temp_dir(prefix, drv::temp_dir())) {}
    ~TempDir() {
        if (!path.empty()) drv::remove_tree(path);
    }
};

}  // namespace

TEST_CASE("depfile escaping handles ninja gcc special characters") {
    using drv::depfile_escape_path;
    CHECK(depfile_escape_path("plain/path.h") == "plain/path.h");
    CHECK(depfile_escape_path("C:\\Program Files\\x.h") ==
          "C\\:\\Program\\ Files\\x.h");
    CHECK(depfile_escape_path("C:\\dir\\a#b$c.h") ==
          "C\\:\\dir\\a\\#b$$c.h");
    CHECK(depfile_escape_path("a b#c$d:e.h") == "a\\ b\\#c$$d\\:e.h");
    CHECK(depfile_escape_path("dir\\ file.h") == "dir\\\\\\ file.h");
}

TEST_CASE("depfile formatting emits escaped target source and dependencies") {
    const std::string text = drv::format_depfile(
        "out\\a.obj", "src\\a.cpp",
        {"C:\\inc\\a.h", "C:\\Program Files\\b.h", "src/a.cpp", "C:\\inc\\a.h", ""});
    CHECK(text == "out\\a.obj: src\\a.cpp C\\:\\inc\\a.h "
                  "C\\:\\Program\\ Files\\b.h\n");
}

TEST_CASE("write_depfile creates parent directories") {
    TempDir temp("g2e_doctest_depfile_");
    REQUIRE(!temp.path.empty());
    const std::string depfile = drv::join_path(drv::join_path(temp.path, "nested"), "a.d");
    REQUIRE(drv::write_depfile(depfile, "out\\a.obj", "src\\a.cpp", {"inc\\a.h"}));
    auto data = drv::read_file_bytes(depfile);
    REQUIRE(data.has_value());
    CHECK(*data == "out\\a.obj: src\\a.cpp inc\\a.h\n");
}

TEST_CASE("collect_dep_paths resolves show includes log and skips source") {
    TempDir temp("g2e_doctest_depdeps_");
    REQUIRE(!temp.path.empty());
    const std::string source = drv::join_path(temp.path, "sample.cpp");
    const std::string header = drv::join_path(temp.path, "sample.h");
    REQUIRE(drv::write_file_bytes(source, "int sample();\n"));
    REQUIRE(drv::write_file_bytes(header, "#pragma once\n"));
    const std::string log = "Note: including file: " + source +
                            "\nNote: including file: " + header + "\n";
    const std::vector<std::string> deps =
        drv::collect_dep_paths("", source, log, {});
    REQUIRE(deps.size() == 1);
    CHECK(drv::normcase_path(deps[0]) == drv::normcase_path(header));
}
