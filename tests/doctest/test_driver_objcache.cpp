#include "doctest.h"
#include "obj_cache.h"
#include "state.h"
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

TEST_CASE("object cache stores manifest and reloads cached object") {
    TempDir temp("g2e_doctest_objcache_");
    REQUIRE(!temp.path.empty());

    const std::string source = drv::join_path(temp.path, "sample.cpp");
    const std::string pre = drv::join_path(temp.path, "sample.i");
    const std::string obj = drv::join_path(temp.path, "sample.obj");
    const std::string restored = drv::join_path(temp.path, "restored.obj");
    const std::string source_text = "int sample() { return 1; }\n";
    const std::string pre_text = "int sample() { return 1; }\n";
    const std::string obj_bytes = "COFF-SAMPLE-001";

    REQUIRE(drv::write_file_bytes(source, source_text));
    REQUIRE(drv::write_file_bytes(pre, pre_text));
    REQUIRE(drv::write_file_bytes(obj, obj_bytes));

    drv::Options opts;
    opts.obj_cache_dir = temp.path;
    const std::vector<std::string> flags = {"/std:c++20"};
    drv::ObjectCacheHook hook(opts, drv::Tools{}, flags, false);
    REQUIRE(hook.enabled());

    hook.store(source, "cpp", obj, pre, std::string(), std::string(), flags, false);

    const std::string key = hook.lookup_key(source, "cpp");
    CHECK(key.size() == 64);
    const std::string entry_dir = drv::join_path(hook.root(), key);
    const std::string manifest_path = drv::join_path(entry_dir, "manifest.json");
    const std::string cached_obj_path = drv::join_path(entry_dir, "object.obj");

    auto manifest_bytes = drv::read_file_bytes(manifest_path);
    REQUIRE(manifest_bytes.has_value());
    auto parsed = drv::JsonValue::parse(*manifest_bytes);
    REQUIRE(parsed.has_value());
    REQUIRE(parsed->is_object());

    const drv::JsonValue* version = parsed->get("version");
    REQUIRE(version != nullptr);
    CHECK(version->is_int());
    CHECK(version->i == 1);

    const drv::JsonValue* key_field = parsed->get("key");
    REQUIRE(key_field != nullptr);
    REQUIRE(key_field->is_string());
    CHECK(key_field->s == key);

    const drv::JsonValue* object_field = parsed->get("object");
    REQUIRE(object_field != nullptr);
    REQUIRE(object_field->is_string());
    CHECK(object_field->s == "object.obj");

    const drv::JsonValue* size_field = parsed->get("size");
    REQUIRE(size_field != nullptr);
    CHECK_FALSE(size_field->is_string());
    CHECK(size_field->i == static_cast<long long>(obj_bytes.size()));

    const drv::JsonValue* object_sha = parsed->get("object_sha256");
    REQUIRE(object_sha != nullptr);
    REQUIRE(object_sha->is_string());
    CHECK(object_sha->s == drv::sha256_hex(obj_bytes));
    CHECK(object_sha->s.size() == 64);

    const drv::JsonValue* source_sha = parsed->get("source_sha256");
    REQUIRE(source_sha != nullptr);
    REQUIRE(source_sha->is_string());
    CHECK(source_sha->s == drv::sha256_file_hex(source));
    CHECK(source_sha->s.size() == 64);

    const drv::JsonValue* pre_sha = parsed->get("preprocessed_sha256");
    REQUIRE(pre_sha != nullptr);
    REQUIRE(pre_sha->is_string());
    CHECK(pre_sha->s == drv::sha256_file_hex(pre));

    const drv::JsonValue* tool_fp = parsed->get("tool_fingerprint");
    REQUIRE(tool_fp != nullptr);
    REQUIRE(tool_fp->is_string());
    CHECK(tool_fp->s == hook.tool_fingerprint());

    const drv::JsonValue* flags_field = parsed->get("flags");
    REQUIRE(flags_field != nullptr);
    REQUIRE(flags_field->is_array());
    REQUIRE(flags_field->arr.size() == 1);
    CHECK(flags_field->arr[0].s == "/std:c++20");

    const drv::JsonValue* deps_field = parsed->get("deps");
    REQUIRE(deps_field != nullptr);
    REQUIRE(deps_field->is_array());
    CHECK(deps_field->arr.empty());

    auto cached_bytes = drv::read_file_bytes(cached_obj_path);
    REQUIRE(cached_bytes.has_value());
    CHECK(*cached_bytes == obj_bytes);

    // Force the object-manifest path rather than the preprocess-manifest shortcut.
    const std::string pp_root =
        drv::join_path(drv::dirname(hook.root()), "gpu2exe_preprocess_cache");
    drv::remove_tree(pp_root);

    drv::ObjectCacheHook reloaded(opts, drv::Tools{}, flags, false);
    REQUIRE(reloaded.enabled());
    CHECK(reloaded.has_cache_hit(source, "cpp"));
    drv::ObjCacheHit hit =
        reloaded.lookup_restore(source, "cpp", restored, flags, false);
    CHECK(hit.hit);
    CHECK(hit.include_notes.empty());
    auto restored_bytes = drv::read_file_bytes(restored);
    REQUIRE(restored_bytes.has_value());
    CHECK(*restored_bytes == obj_bytes);

    // Same-size object tampering must fail the manifest object_sha256 check.
    std::string tampered = obj_bytes;
    tampered[tampered.size() - 1] = 'Z';
    REQUIRE(drv::write_file_bytes(cached_obj_path, tampered));

    drv::ObjectCacheHook tampered_hook(opts, drv::Tools{}, flags, false);
    CHECK_FALSE(tampered_hook.has_cache_hit(source, "cpp"));
    const std::string restore_miss = drv::join_path(temp.path, "restore_miss.obj");
    drv::ObjCacheHit miss =
        tampered_hook.lookup_restore(source, "cpp", restore_miss, flags, false);
    CHECK_FALSE(miss.hit);
    CHECK_FALSE(drv::file_exists(restore_miss));

    // A manifest parse error must also be rejected as a miss.
    REQUIRE(drv::write_file_bytes(manifest_path, "{not valid json"));
    drv::ObjectCacheHook corrupt_hook(opts, drv::Tools{}, flags, false);
    CHECK_FALSE(corrupt_hook.has_cache_hit(source, "cpp"));
    drv::ObjCacheHit corrupt_miss =
        corrupt_hook.lookup_restore(source, "cpp", restore_miss, flags, false);
    CHECK_FALSE(corrupt_miss.hit);
    CHECK_FALSE(drv::file_exists(restore_miss));
}
