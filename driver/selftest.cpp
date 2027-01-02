#include <cstdio>
#include <iostream>
#include <string>
#include <vector>

#include "coff.h"
#include "compile.h"
#include "options.h"
#include "pch.h"
#include "process.h"
#include "state.h"
#include "util.h"

using namespace drv;

static int fail_json(const std::string& message) {
    JsonValue obj = JsonValue::make_object();
    obj.set("error", JsonValue::make_string(message));
    std::cout << obj.dump() << "\n";
    return 2;
}

static JsonValue opt_string_or_null(const std::optional<std::string>& v) {
    return v.has_value() ? JsonValue::make_string(*v) : JsonValue::make_null();
}

static JsonValue opt_number_or_null(const std::optional<double>& v) {
    return v.has_value() ? JsonValue::make_number(*v) : JsonValue::make_null();
}

static JsonValue string_array(const std::vector<std::string>& items) {
    JsonValue arr = JsonValue::make_array();
    for (const std::string& s : items) arr.push(JsonValue::make_string(s));
    return arr;
}

static JsonValue options_json(const Options& opts) {
    JsonValue o = JsonValue::make_object();
    o.set("fallback", JsonValue::make_bool(opts.fallback));
    o.set("direct_ir", JsonValue::make_bool(opts.direct_ir));
    o.set("gpu_front", JsonValue::make_bool(opts.gpu_front));
    o.set("cpu_o2", string_array(opts.cpu_o2));
    o.set("cpu_o2_no_default", JsonValue::make_bool(opts.cpu_o2_no_default));
    o.set("front", opt_string_or_null(opts.front));
    o.set("front_gpu", opt_string_or_null(opts.front_gpu));
    o.set("gpu2exe", opt_string_or_null(opts.gpu2exe));
    o.set("cl", opt_string_or_null(opts.cl));
    o.set("state_file", opt_string_or_null(opts.state_file));
    o.set("work_dir", opt_string_or_null(opts.work_dir));
    o.set("obj_cache_dir", opt_string_or_null(opts.obj_cache_dir));
    o.set("timeout", opt_number_or_null(opts.timeout));
    o.set("preprocess_timeout", opt_number_or_null(opts.preprocess_timeout));
    o.set("front_timeout", opt_number_or_null(opts.front_timeout));
    o.set("gpu_timeout", opt_number_or_null(opts.gpu_timeout));
    o.set("cl_timeout", opt_number_or_null(opts.cl_timeout));
    o.set("keep_temp", JsonValue::make_bool(opts.keep_temp));
    o.set("verbose", JsonValue::make_bool(opts.verbose));
    o.set("normalize_abi", JsonValue::make_bool(opts.normalize_abi));
    o.set("summary", JsonValue::make_bool(opts.summary));
    o.set("reset_summary", JsonValue::make_bool(opts.reset_summary));
    o.set("help", JsonValue::make_bool(opts.help));
    o.set("guard", JsonValue::make_bool(opts.guard));
    o.set("jobs", JsonValue::make_int(opts.jobs));
    o.set("gpu_batch_size", JsonValue::make_int(opts.gpu_batch_size));
    o.set("from_ir_batch_max", JsonValue::make_int(opts.from_ir_batch_max));
    o.set("from_ir_batch_wait_ms", JsonValue::make_int(opts.from_ir_batch_wait_ms));
    o.set("max_gpu_c_bytes", JsonValue::make_int(opts.max_gpu_c_bytes));
    o.set("max_gpu_preprocessed_bytes", JsonValue::make_int(opts.max_gpu_preprocessed_bytes));
    o.set("work_steal", JsonValue::make_bool(opts.work_steal));
    o.set("steal_min_bytes", JsonValue::make_int(opts.steal_min_bytes));
    o.set("pch", JsonValue::make_bool(opts.pch));
    o.set("obj_cache", JsonValue::make_bool(opts.obj_cache));
    o.set("obj_cache_limit_mb", opt_number_or_null(opts.obj_cache_limit_mb));
    o.set("obj_cache_limit_bytes", opt_number_or_null(opts.obj_cache_limit_bytes));
    return o;
}

static int cmd_args(const std::vector<std::string>& rest) {
    std::pair<Options, std::vector<std::string>> parsed;
    try {
        parsed = parse_driver_args(rest);
    } catch (const DriverError& exc) {
        return fail_json(exc.what());
    }
    const Options& opts = parsed.first;
    const std::vector<std::string>& cl_args = parsed.second;
    ClInfo cl_info = parse_cl_args(cl_args);
    JsonValue out = JsonValue::make_object();
    out.set("opts", options_json(opts));

    JsonValue cl = JsonValue::make_object();
    cl.set("sources", string_array(cl_info.sources));
    cl.set("flags", string_array(cl_info.flags));
    cl.set("out_spec", opt_string_or_null(cl_info.out_spec));
    cl.set("show_includes", JsonValue::make_bool(cl_info.show_includes));
    cl.set("is_compile", JsonValue::make_bool(cl_info.is_compile));
    cl.set("force_cpp", JsonValue::make_bool(cl_info.force_cpp));
    cl.set("force_c", JsonValue::make_bool(cl_info.force_c));
    out.set("cl_info", cl);
    out.set("normalized_flags",
            string_array(normalize_cl_flags(cl_info.flags, opts.normalize_abi)));
    out.set("force_o2_flags", string_array(force_o2(normalize_cl_flags(cl_info.flags, opts.normalize_abi))));
    out.set("gpu_c_flags", string_array(translate_gpu_c_flags(cl_info.flags)));

    JsonValue items = JsonValue::make_array();
    for (const std::string& source : cl_info.sources) {
        JsonValue item = JsonValue::make_object();
        item.set("source", JsonValue::make_string(source));
        item.set("kind", JsonValue::make_string(source_kind(source, cl_info)));
        item.set("obj", JsonValue::make_string(
                             output_path_for(source, cl_info.out_spec, cl_info.sources.size())));
        item.set("display", JsonValue::make_string(display_tu(source)));
        item.set("cpu_o2", JsonValue::make_bool(is_cpu_o2(source, opts.cpu_o2)));
        items.push(item);
    }
    out.set("items", items);
    std::cout << out.dump() << "\n";
    return 0;
}

static int cmd_pch_validate(const std::vector<std::string>& rest) {
    if (rest.empty()) return fail_json("pch-validate needs a path");
    JsonValue out = JsonValue::make_object();
    out.set("valid", JsonValue::make_bool(pch_cache_file_valid(rest[0])));
    std::cout << out.dump() << "\n";
    return 0;
}

static int cmd_pch_front_fp(const std::vector<std::string>& rest) {
    if (rest.empty()) return fail_json("pch-front-fp needs a path");
    JsonValue out = JsonValue::make_object();
    out.set("sha256", JsonValue::make_string(pch_front_fingerprint(rest[0])));
    std::cout << out.dump() << "\n";
    return 0;
}

static int cmd_pch_markers(const std::vector<std::string>& rest) {
    if (rest.empty()) return fail_json("pch-markers needs a path");
    auto markers = pch_marker_offsets(rest[0]);
    JsonValue arr = JsonValue::make_array();
    for (const auto& m : markers) {
        JsonValue pair = JsonValue::make_array();
        pair.push(JsonValue::make_int(static_cast<long long>(m.offset)));
        pair.push(JsonValue::make_string(m.path));
        arr.push(pair);
    }
    JsonValue out = JsonValue::make_object();
    out.set("markers", arr);
    std::cout << out.dump() << "\n";
    return 0;
}

static int cmd_pch_common_anchor(const std::vector<std::string>& rest) {
    std::vector<std::vector<PchMarker>> lists;
    for (const std::string& p : rest) lists.push_back(pch_marker_offsets(p));
    auto result = pch_common_anchor_from_markers(lists);
    JsonValue out = JsonValue::make_object();
    out.set("anchor", result.first.has_value() ? JsonValue::make_string(*result.first)
                                               : JsonValue::make_null());
    JsonValue offsets = JsonValue::make_array();
    for (uint64_t off : result.second) offsets.push(JsonValue::make_int(static_cast<long long>(off)));
    out.set("offsets", offsets);
    std::cout << out.dump() << "\n";
    return 0;
}

static int cmd_pch_prefix_info(const std::vector<std::string>& rest) {
    if (rest.empty()) return fail_json("pch-prefix-info needs a path");
    auto data = read_file_bytes(rest[0]);
    if (!data) return fail_json("pch-prefix-info: cannot read file");
    JsonValue out = JsonValue::make_object();
    std::string reason = pch_prefix_skip_reason(*data);
    out.set("reason", JsonValue::make_string(reason));
    out.set("meaningful", JsonValue::make_bool(reason.empty()));
    std::cout << out.dump() << "\n";
    return 0;
}

static int cmd_pch_leading_inert(const std::vector<std::string>& rest) {
    if (rest.size() < 2) return fail_json("pch-leading-inert needs path and limit");
    bool ok = false;
    uint64_t limit = 0;
    try {
        limit = std::stoull(rest[1]);
        ok = true;
    } catch (...) {
        ok = false;
    }
    if (!ok) return fail_json("pch-leading-inert: bad limit");
    JsonValue out = JsonValue::make_object();
    out.set("inert", JsonValue::make_bool(pch_prelude_is_inert(rest[0], limit)));
    std::cout << out.dump() << "\n";
    return 0;
}

static int cmd_pch_plan(const std::vector<std::string>& rest) {
    auto plans = pch_plan_groups(rest);
    JsonValue arr = JsonValue::make_array();
    for (const auto& plan : plans) {
        JsonValue p = JsonValue::make_object();
        p.set("anchor", plan.anchor.has_value() ? JsonValue::make_string(*plan.anchor)
                                                : JsonValue::make_null());
        JsonValue idxs = JsonValue::make_array();
        for (size_t idx : plan.idxs) idxs.push(JsonValue::make_int(static_cast<long long>(idx)));
        p.set("idxs", idxs);
        JsonValue offsets = JsonValue::make_array();
        for (uint64_t off : plan.offsets) {
            offsets.push(JsonValue::make_int(static_cast<long long>(off)));
        }
        p.set("offsets", offsets);
        p.set("prefix_len", JsonValue::make_int(static_cast<long long>(plan.prefix.size())));
        p.set("prefix_sha256", JsonValue::make_string(sha256_hex(plan.prefix)));
        p.set("common", JsonValue::make_int(static_cast<long long>(plan.common)));
        arr.push(p);
    }
    JsonValue out = JsonValue::make_object();
    out.set("plans", arr);
    std::cout << out.dump() << "\n";
    return 0;
}

static int cmd_pch_cache_digest(const std::vector<std::string>& rest) {
    if (rest.size() < 2) return fail_json("pch-cache-digest needs prefix file and front path");
    auto prefix = read_file_bytes(rest[0]);
    if (!prefix) return fail_json("pch-cache-digest: cannot read prefix file");
    std::string fp = pch_front_fingerprint(rest[1]);
    JsonValue out = JsonValue::make_object();
    out.set("digest", JsonValue::make_string(pch_cache_digest(*prefix, fp)));
    out.set("front_fingerprint", JsonValue::make_string(fp));
    std::cout << out.dump() << "\n";
    return 0;
}

static int cmd_coff_check(const std::vector<std::string>& rest) {
    if (rest.empty()) return fail_json("coff-check needs a path");
    CoffCheck cc = coff_check(rest[0]);
    JsonValue out = JsonValue::make_object();
    out.set("ok", JsonValue::make_bool(cc.ok));
    out.set("reason", JsonValue::make_string(cc.reason));
    out.set("size", JsonValue::make_int(cc.size));
    std::cout << out.dump() << "\n";
    return 0;
}

static int hex_nibble(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static int cmd_quote_arg_hex(const std::vector<std::string>& rest) {
    if (rest.size() != 1) return fail_json("quote-arg-hex needs one hex byte string");
    const std::string& hex = rest[0];
    if (hex.size() % 2 != 0) return fail_json("quote-arg-hex: odd hex length");
    std::string raw;
    raw.reserve(hex.size() / 2);
    for (size_t i = 0; i < hex.size(); i += 2) {
        int high = hex_nibble(hex[i]);
        int low = hex_nibble(hex[i + 1]);
        if (high < 0 || low < 0) return fail_json("quote-arg-hex: invalid hex digit");
        raw.push_back(static_cast<char>((high << 4) | low));
    }
    auto quoted = quote_arg_windows(raw);
    JsonValue out = JsonValue::make_object();
    out.set("accepted", JsonValue::make_bool(quoted.has_value()));
    out.set("quoted", quoted.has_value() ? JsonValue::make_string(*quoted)
                                         : JsonValue::make_null());
    std::cout << out.dump() << "\n";
    return 0;
}

static int cmd_classify_gpu(const std::vector<std::string>& rest) {
    if (rest.size() < 2) return fail_json("classify-gpu needs rc and message");
    RunResult result;
    try {
        result.rc = std::stoi(rest[0]);
    } catch (...) {
        return fail_json("classify-gpu: bad rc");
    }
    result.log = rest[1];
    if (rest.size() >= 3 && rest[2] == "timeout") result.timed_out = true;
    auto verdict = classify_gpu_failure(result, "");
    JsonValue out = JsonValue::make_object();
    out.set("reason", JsonValue::make_string(verdict.first));
    out.set("log", JsonValue::make_string(verdict.second));
    std::cout << out.dump() << "\n";
    return 0;
}

int wmain(int argc, wchar_t** wargv) {
    std::vector<std::string> args;
    for (int i = 1; i < argc; ++i) args.push_back(utf8_from_wide(wargv[i]));
    if (args.empty()) return fail_json("missing subcommand");
    std::string command = args[0];
    std::vector<std::string> rest(args.begin() + 1, args.end());
    if (command == "args") return cmd_args(rest);
    if (command == "pch-validate") return cmd_pch_validate(rest);
    if (command == "pch-front-fp") return cmd_pch_front_fp(rest);
    if (command == "pch-markers") return cmd_pch_markers(rest);
    if (command == "pch-common-anchor") return cmd_pch_common_anchor(rest);
    if (command == "pch-prefix-info") return cmd_pch_prefix_info(rest);
    if (command == "pch-leading-inert") return cmd_pch_leading_inert(rest);
    if (command == "pch-plan") return cmd_pch_plan(rest);
    if (command == "pch-cache-digest") return cmd_pch_cache_digest(rest);
    if (command == "coff-check") return cmd_coff_check(rest);
    if (command == "quote-arg-hex") return cmd_quote_arg_hex(rest);
    if (command == "classify-gpu") return cmd_classify_gpu(rest);
    return fail_json("unknown subcommand: " + command);
}
