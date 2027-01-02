#include "doctest.h"
#include "options.h"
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

TEST_CASE("batch manifest loads explicit source and object pairs") {
    TempDir temp("g2e_doctest_bm_");
    REQUIRE(!temp.path.empty());
    const std::string manifest = drv::join_path(temp.path, "batch.json");
    const std::string json =
        R"([{"src":"src\\a.cpp","obj":"out\\nested\\a.obj"},)"
        R"({"src":"src/b.cpp","obj":"out/b.obj"}])";
    REQUIRE(drv::write_file_bytes(manifest, json));

    const std::vector<drv::BatchTarget> targets = drv::load_batch_manifest(manifest);
    REQUIRE(targets.size() == 2);
    CHECK(targets[0].source == "src\\a.cpp");
    CHECK(targets[0].obj == "out\\nested\\a.obj");
    CHECK(targets[1].source == "src/b.cpp");
    CHECK(targets[1].obj == "out/b.obj");
}

TEST_CASE("batch manifest accepts a UTF-8 BOM") {
    TempDir temp("g2e_doctest_bm_bom_");
    REQUIRE(!temp.path.empty());
    const std::string manifest = drv::join_path(temp.path, "bom.json");
    const std::string json =
        std::string("\xEF\xBB\xBF", 3) +
        R"([{"src":"src/bom.cpp","obj":"out/bom.obj"}])";
    REQUIRE(drv::write_file_bytes(manifest, json));

    const std::vector<drv::BatchTarget> targets = drv::load_batch_manifest(manifest);
    REQUIRE(targets.size() == 1);
    CHECK(targets[0].source == "src/bom.cpp");
    CHECK(targets[0].obj == "out/bom.obj");
}

TEST_CASE("batch manifest rejects missing and malformed input") {
    TempDir temp("g2e_doctest_bm_bad_");
    REQUIRE(!temp.path.empty());

    bool missing_threw = false;
    std::string missing_msg;
    try {
        (void)drv::load_batch_manifest(drv::join_path(temp.path, "missing.json"));
    } catch (const drv::DriverError& exc) {
        missing_threw = true;
        missing_msg = exc.what();
    }
    CHECK(missing_threw);
    CHECK(missing_msg.find("cannot read batch manifest") != std::string::npos);

    struct BadCase {
        const char* text;
        const char* needle;
    };
    const BadCase cases[] = {
        {"{not valid json", "batch manifest"},
        {"{}", "must be a JSON array"},
        {"[]", "contains no targets"},
        {"[1]", "must be an object"},
        {R"([{"obj":"a.obj"}])", "non-empty src"},
        {R"([{"src":"","obj":"a.obj"}])", "non-empty src"},
        {R"([{"src":"a.cpp"}])", "non-empty obj"},
        {R"([{"src":"a.cpp","obj":7}])", "non-empty obj"},
    };
    const std::string bad_path = drv::join_path(temp.path, "bad.json");
    for (const BadCase& bad : cases) {
        REQUIRE(drv::write_file_bytes(bad_path, bad.text));
        bool threw = false;
        std::string message;
        try {
            (void)drv::load_batch_manifest(bad_path);
        } catch (const drv::DriverError& exc) {
            threw = true;
            message = exc.what();
        }
        CHECK(threw);
        CHECK(message.find(bad.needle) != std::string::npos);
    }
}

TEST_CASE("parse_driver_args accepts --batch-manifest") {
    const auto parsed = drv::parse_driver_args({"--batch-manifest", "pairs.json", "/c"});
    REQUIRE(parsed.first.batch_manifest.has_value());
    CHECK(*parsed.first.batch_manifest == "pairs.json");
    REQUIRE(parsed.second.size() == 1);
    CHECK(parsed.second[0] == "/c");

    bool missing_value_threw = false;
    try {
        (void)drv::parse_driver_args({"--batch-manifest"});
    } catch (const drv::DriverError&) {
        missing_value_threw = true;
    }
    CHECK(missing_value_threw);
}

TEST_CASE("parse_driver_args accepts --depfile") {
    const auto parsed =
        drv::parse_driver_args({"--depfile", "out\\a.d", "/c", "src\\a.cpp", "/Foout\\a.obj"});
    REQUIRE(parsed.first.depfile.has_value());
    CHECK(*parsed.first.depfile == "out\\a.d");
    CHECK(parsed.second.size() == 3);
    CHECK(parsed.second[0] == "/c");
    CHECK(parsed.second[1] == "src\\a.cpp");

    bool missing_value_threw = false;
    try {
        (void)drv::parse_driver_args({"--depfile"});
    } catch (const drv::DriverError&) {
        missing_value_threw = true;
    }
    CHECK(missing_value_threw);

    bool empty_value_threw = false;
    try {
        (void)drv::parse_driver_args({"--depfile", "", "/c", "a.cpp"});
    } catch (const drv::DriverError&) {
        empty_value_threw = true;
    }
    CHECK(empty_value_threw);
}

TEST_CASE("batch manifest loads optional depfile per target") {
    TempDir temp("g2e_doctest_bm_dep_");
    REQUIRE(!temp.path.empty());
    const std::string manifest = drv::join_path(temp.path, "batch.json");
    const std::string json =
        R"([{"src":"src\\a.cpp","obj":"out\\a.obj","depfile":"out\\a.d"},)"
        R"({"src":"src/b.cpp","obj":"out\\b.obj"}])";
    REQUIRE(drv::write_file_bytes(manifest, json));

    const std::vector<drv::BatchTarget> targets = drv::load_batch_manifest(manifest);
    REQUIRE(targets.size() == 2);
    REQUIRE(targets[0].depfile.has_value());
    CHECK(*targets[0].depfile == "out\\a.d");
    CHECK_FALSE(targets[1].depfile.has_value());

    const std::string bad_manifest = drv::join_path(temp.path, "bad_dep.json");
    for (const char* bad : {
             R"([{"src":"a.cpp","obj":"a.obj","depfile":7}])",
             R"([{"src":"a.cpp","obj":"a.obj","depfile":""}])",
         }) {
        REQUIRE(drv::write_file_bytes(bad_manifest, bad));
        bool threw = false;
        std::string message;
        try {
            (void)drv::load_batch_manifest(bad_manifest);
        } catch (const drv::DriverError& exc) {
            threw = true;
            message = exc.what();
        }
        CHECK(threw);
        CHECK(message.find("non-empty string") != std::string::npos);
    }
}
