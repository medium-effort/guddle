#include "options.h"

#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#endif

#include <cctype>
#include <cerrno>
#include <climits>
#include <cmath>
#include <cstdlib>
#include <cwchar>

#include "state.h"
#include "tool_env.h"
#include "util.h"

namespace drv {

static const char* kDefaultCpuO2Tus[] = {
    "bler_conditioner.cpp",
    "gdeflate_compress_avx2_msvc.c",
    "GDeflateCompress.cpp",
};

static const char* kValueOptions[] = {
    "--cpu-o2-list", "--front", "--front-gpu", "--gpu2exe", "--cl",
    "--state-file", "--batch-manifest", "--depfile", "--timeout", "--preprocess-timeout", "--front-timeout",
    "--gpu-timeout", "--cl-timeout", "--work-dir", "--obj-cache-dir", "--jobs",
    "--gpu-batch-size", "--from-ir-batch-max", "--from-ir-batch-wait-ms",
    "--max-gpu-c-bytes", "--max-gpu-preprocessed-bytes",
    "--steal-min-bytes", "--obj-cache-limit-mb", "--obj-cache-limit-bytes",
    "--clear-env-prefix", "--set-env",
};

static const char* kBoolOptions[] = {
    "--fallback-msvc", "--strict", "--no-fallback", "--direct-ir", "--gpu-front",
    "--summary", "--reset-summary", "--verbose", "-v", "--keep-temp",
    "--no-abi-normalize", "--no-default-cpu-o2", "--no-guard", "--guard",
    "--work-steal", "--cpu-steal", "--pch", "--no-obj-cache", "--help", "-h",
};

template <size_t N>
static bool in_list(const char* const (&items)[N], const std::string& value) {
    for (size_t i = 0; i < N; ++i) {
        if (value == items[i]) return true;
    }
    return false;
}

std::string python_repr_string(const std::string& value) {
    bool has_single = value.find('\'') != std::string::npos;
    bool has_double = value.find('"') != std::string::npos;
    char quote = (has_single && !has_double) ? '"' : '\'';
    std::string out;
    out.push_back(quote);
    for (char c : value) {
        if (c == '\\') out += "\\\\";
        else if (c == quote) out += (quote == '\'' ? "\\'" : "\\\"");
        else if (c == '\n') out += "\\n";
        else if (c == '\r') out += "\\r";
        else if (c == '\t') out += "\\t";
        else out.push_back(c);
    }
    out.push_back(quote);
    return out;
}

std::pair<std::string, std::string> parse_env_assignment(const std::string& raw) {
    size_t eq = raw.find('=');
    if (eq == std::string::npos || eq == 0) {
        throw DriverError("option --set-env needs KEY=VALUE, got " + python_repr_string(raw));
    }
    std::string key = raw.substr(0, eq);
    std::string value = raw.substr(eq + 1);
    if (key.find('\0') != std::string::npos || value.find('\0') != std::string::npos) {
        throw DriverError("option --set-env contains an embedded NUL character");
    }
    return {key, value};
}

void apply_env_overrides(const std::vector<std::string>& clear_prefixes,
                         const std::vector<std::pair<std::string, std::string>>& set_env) {
#ifdef _WIN32
    auto unset_both = [](const std::wstring& wkey) {
        SetEnvironmentVariableW(wkey.c_str(), nullptr);
        _wputenv_s(wkey.c_str(), L"");
    };
    auto set_both = [](const std::wstring& wkey, const std::wstring& wval) {
        if (wval.empty()) {
            SetEnvironmentVariableW(wkey.c_str(), nullptr);
            _wputenv_s(wkey.c_str(), L"");
            return;
        }
        SetEnvironmentVariableW(wkey.c_str(), wval.c_str());
        _wputenv_s(wkey.c_str(), wval.c_str());
    };
    if (!clear_prefixes.empty()) {
        std::vector<std::wstring> wprefixes;
        wprefixes.reserve(clear_prefixes.size());
        for (const std::string& prefix : clear_prefixes) {
            if (!prefix.empty()) wprefixes.push_back(wide_from_utf8(prefix));
        }
        if (!wprefixes.empty()) {
            std::vector<std::wstring> to_clear;
            LPWCH block = GetEnvironmentStringsW();
            if (block != nullptr) {
                for (LPCWSTR entry = block; *entry != L'\0'; entry += std::wcslen(entry) + 1) {
                    const wchar_t* eq = std::wcschr(entry, L'=');
                    if (eq == nullptr || eq == entry) continue;
                    size_t name_len = static_cast<size_t>(eq - entry);
                    for (const std::wstring& wp : wprefixes) {
                        if (name_len >= wp.size() &&
                            _wcsnicmp(entry, wp.c_str(), wp.size()) == 0) {
                            to_clear.emplace_back(entry, name_len);
                            break;
                        }
                    }
                }
                FreeEnvironmentStringsW(block);
            }
            for (const std::wstring& wkey : to_clear) unset_both(wkey);
        }
    }
    for (const auto& kv : set_env) {
        set_both(wide_from_utf8(kv.first), wide_from_utf8(kv.second));
    }
#else
    (void)clear_prefixes;
    (void)set_env;
#endif
}

void collect_env_override_args(const std::vector<std::string>& argv,
                               std::vector<std::string>& clear_prefixes,
                               std::vector<std::pair<std::string, std::string>>& set_env) {
    std::vector<std::string> args = expand_response_files(argv);
    size_t i = 0;
    while (i < args.size()) {
        const std::string& arg = args[i];
        if (arg == "--") break;
        if (arg == "--clear-env-prefix") {
            if (i + 1 >= args.size()) {
                throw DriverError("option --clear-env-prefix needs a value");
            }
            const std::string& value = args[i + 1];
            if (value.empty()) {
                throw DriverError("option --clear-env-prefix needs a non-empty prefix");
            }
            clear_prefixes.push_back(value);
            i += 2;
            continue;
        }
        if (arg == "--set-env") {
            if (i + 1 >= args.size()) {
                throw DriverError("option --set-env needs a value");
            }
            set_env.push_back(parse_env_assignment(args[i + 1]));
            i += 2;
            continue;
        }
        if (in_list(kValueOptions, arg)) {
            if (i + 1 >= args.size()) break;
            i += 2;
            continue;
        }
        i += 1;
    }
}

std::vector<std::string> parse_name_list(const std::string& value) {
    if (value.empty()) return {};
    std::string candidate = trim_copy(value);
    if (candidate.empty()) return {};
    std::optional<std::string> file_candidate;
    if (candidate.size() > 1 && candidate[0] == '@') {
        file_candidate = candidate.substr(1);
    } else if (file_exists(candidate)) {
        std::string ext = extension_lower(candidate);
        if (ext == ".txt" || ext == ".list" || ext == ".names" || ext == ".rsp") {
            file_candidate = candidate;
        }
    }
    if (file_candidate) {
        auto text = read_file_bytes(*file_candidate);
        std::vector<std::string> names;
        if (text) {
            for (const std::string& raw : split_lines(*text)) {
                std::string line = trim_copy(raw);
                if (!line.empty() && line[0] != '#') names.push_back(line);
            }
        }
        return names;
    }
    std::vector<std::string> names;
    size_t i = 0;
    while (i < candidate.size()) {
        while (i < candidate.size() &&
               (candidate[i] == ',' || candidate[i] == ';' || candidate[i] == ' ' ||
                candidate[i] == '\t' || candidate[i] == '\n' || candidate[i] == '\r' ||
                candidate[i] == '\f' || candidate[i] == '\v')) {
            ++i;
        }
        size_t start = i;
        while (i < candidate.size() && candidate[i] != ',' && candidate[i] != ';' &&
               candidate[i] != ' ' && candidate[i] != '\t' && candidate[i] != '\n' &&
               candidate[i] != '\r' && candidate[i] != '\f' && candidate[i] != '\v') {
            ++i;
        }
        if (i > start) names.push_back(candidate.substr(start, i - start));
    }
    return names;
}

// Python shlex.split(line, posix=False) with whitespace_split and escape disabled.
static bool shlex_split_nonposix(const std::string& line, std::vector<std::string>& tokens) {
    std::string cur;
    bool in_token = false;
    char quote = 0;
    for (char c : line) {
        if (quote != 0) {
            cur.push_back(c);
            if (c == quote) quote = 0;
            in_token = true;
            continue;
        }
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\f' || c == '\v') {
            if (in_token) {
                tokens.push_back(cur);
                cur.clear();
                in_token = false;
            }
            continue;
        }
        if (c == '"' || c == '\'') {
            quote = c;
            cur.push_back(c);
            in_token = true;
            continue;
        }
        cur.push_back(c);
        in_token = true;
    }
    if (quote != 0) return false;  // No closing quotation -> ValueError in shlex.
    if (in_token) tokens.push_back(cur);
    return true;
}

static std::vector<std::string> parse_rsp_text(const std::string& text) {
    std::vector<std::string> tokens;
    for (const std::string& raw : split_lines(text)) {
        std::string line = trim_copy(raw);
        if (line.empty() || line[0] == '#') continue;
        std::vector<std::string> line_tokens;
        if (shlex_split_nonposix(line, line_tokens)) {
            for (std::string tok : line_tokens) {
                if (tok.size() >= 2 && tok.front() == '"' && tok.back() == '"') {
                    tok = tok.substr(1, tok.size() - 2);
                }
                tokens.push_back(tok);
            }
        } else {
            // Python falls back to line.split() on shlex ValueError.
            size_t i = 0;
            while (i < line.size()) {
                while (i < line.size() && std::isspace(static_cast<unsigned char>(line[i]))) ++i;
                size_t start = i;
                while (i < line.size() && !std::isspace(static_cast<unsigned char>(line[i]))) ++i;
                if (i > start) tokens.push_back(line.substr(start, i - start));
            }
        }
    }
    return tokens;
}

static void expand_response_files_rec(const std::vector<std::string>& args,
                                      std::vector<std::string>& out) {
    for (const std::string& token : args) {
        if (token.size() > 1 && token[0] == '@' && file_exists(token.substr(1))) {
            auto text = read_file_bytes(token.substr(1));
            if (!text) {
                out.push_back(token);
                continue;
            }
            auto inner = parse_rsp_text(*text);
            expand_response_files_rec(inner, out);
        } else {
            out.push_back(token);
        }
    }
}

std::vector<std::string> expand_response_files(const std::vector<std::string>& args) {
    std::vector<std::string> out;
    expand_response_files_rec(args, out);
    return out;
}

static int parse_python_int(const std::string& raw, bool& ok) {
    ok = false;
    size_t a = 0;
    size_t b = raw.size();
    while (a < b && std::isspace(static_cast<unsigned char>(raw[a]))) ++a;
    while (b > a && std::isspace(static_cast<unsigned char>(raw[b - 1]))) --b;
    std::string s = raw.substr(a, b - a);
    if (s.empty()) return 0;
    // Python int() accepts underscores between digits.
    std::string clean;
    for (size_t i = 0; i < s.size(); ++i) {
        if (s[i] == '_') {
            if (i == 0 || i + 1 >= s.size()) return 0;
            if (!std::isdigit(static_cast<unsigned char>(s[i - 1])) ||
                !std::isdigit(static_cast<unsigned char>(s[i + 1]))) {
                return 0;
            }
            continue;
        }
        clean.push_back(s[i]);
    }
    errno = 0;
    char* endp = nullptr;
    long long v = std::strtoll(clean.c_str(), &endp, 10);
    if (errno == ERANGE || endp == clean.c_str() || *endp != '\0') return 0;
    if (v > INT_MAX) v = INT_MAX;
    if (v < INT_MIN) v = INT_MIN;
    ok = true;
    return static_cast<int>(v);
}

static double parse_python_float(const std::string& raw, bool& ok) {
    ok = false;
    size_t a = 0;
    size_t b = raw.size();
    while (a < b && std::isspace(static_cast<unsigned char>(raw[a]))) ++a;
    while (b > a && std::isspace(static_cast<unsigned char>(raw[b - 1]))) --b;
    std::string s = raw.substr(a, b - a);
    if (s.empty()) return 0.0;
    char* endp = nullptr;
    errno = 0;
    double v = std::strtod(s.c_str(), &endp);
    if (endp == s.c_str() || *endp != '\0') return 0.0;
    ok = true;
    return v;
}

std::pair<Options, std::vector<std::string>> parse_driver_args(
    const std::vector<std::string>& argv) {
    Options opts;
    std::vector<std::string> cl_args;
    std::vector<std::string> args = expand_response_files(argv);
    size_t i = 0;
    while (i < args.size()) {
        const std::string& arg = args[i];
        if (arg == "--") {
            cl_args.insert(cl_args.end(), args.begin() + static_cast<std::ptrdiff_t>(i) + 1,
                           args.end());
            break;
        }
        if (in_list(kValueOptions, arg)) {
            if (i + 1 >= args.size()) {
                throw DriverError("option " + arg + " needs a value");
            }
            std::string value = args[i + 1];
            i += 2;
            if (arg == "--cpu-o2-list") {
                auto names = parse_name_list(value);
                opts.cpu_o2.insert(opts.cpu_o2.end(), names.begin(), names.end());
            } else if (arg == "--front") {
                opts.front = value;
            } else if (arg == "--front-gpu") {
                opts.front_gpu = value;
            } else if (arg == "--gpu2exe") {
                opts.gpu2exe = value;
            } else if (arg == "--cl") {
                opts.cl = value;
            } else if (arg == "--state-file") {
                opts.state_file = value;
            } else if (arg == "--batch-manifest") {
                opts.batch_manifest = value;
            } else if (arg == "--depfile") {
                if (value.empty()) {
                    throw DriverError("option --depfile needs a non-empty path");
                }
                opts.depfile = value;
            } else if (arg == "--clear-env-prefix") {
                if (value.empty()) {
                    throw DriverError("option --clear-env-prefix needs a non-empty prefix");
                }
                opts.clear_env_prefixes.push_back(value);
            } else if (arg == "--set-env") {
                opts.set_env.push_back(parse_env_assignment(value));
            } else if (arg == "--work-dir") {
                opts.work_dir = value;
            } else if (arg == "--obj-cache-dir") {
                opts.obj_cache_dir = value;
            } else if (arg == "--jobs" || arg == "--gpu-batch-size") {
                bool ok = false;
                int v = parse_python_int(value, ok);
                if (!ok) {
                    throw DriverError("option " + arg + " needs an integer, got " +
                                      python_repr_string(value));
                }
                int clamped = v < 1 ? 1 : v;
                if (arg == "--jobs") opts.jobs = clamped;
                else opts.gpu_batch_size = clamped;
            } else if (arg == "--max-gpu-c-bytes" || arg == "--max-gpu-preprocessed-bytes" ||
                       arg == "--steal-min-bytes" || arg == "--from-ir-batch-max" ||
                       arg == "--from-ir-batch-wait-ms") {
                bool ok = false;
                int v = parse_python_int(value, ok);
                if (!ok) {
                    throw DriverError("option " + arg + " needs an integer, got " +
                                      python_repr_string(value));
                }
                long long clamped = v < 0 ? 0 : static_cast<long long>(v);
                if (arg == "--max-gpu-c-bytes") opts.max_gpu_c_bytes = clamped;
                else if (arg == "--max-gpu-preprocessed-bytes") opts.max_gpu_preprocessed_bytes = clamped;
                else if (arg == "--steal-min-bytes") opts.steal_min_bytes = clamped;
                else if (arg == "--from-ir-batch-max") opts.from_ir_batch_max = static_cast<int>(clamped);
                else opts.from_ir_batch_wait_ms = static_cast<int>(clamped);
            } else if (arg == "--obj-cache-limit-mb" || arg == "--obj-cache-limit-bytes") {
                bool ok = false;
                double v = parse_python_float(value, ok);
                if (!ok) {
                    throw DriverError("option " + arg + " needs a number, got " +
                                      python_repr_string(value));
                }
                double clamped = v < 0.0 ? 0.0 : v;
                if (arg == "--obj-cache-limit-mb") opts.obj_cache_limit_mb = clamped;
                else opts.obj_cache_limit_bytes = clamped;
            } else {
                // Timeout options: --timeout, --preprocess-timeout, --front-timeout,
                // --gpu-timeout, --cl-timeout.
                bool ok = false;
                double seconds = parse_python_float(value, ok);
                if (!ok) {
                    throw DriverError("option " + arg + " needs a number, got " +
                                      python_repr_string(value));
                }
                if (arg == "--timeout") opts.timeout = seconds;
                else if (arg == "--preprocess-timeout") opts.preprocess_timeout = seconds;
                else if (arg == "--front-timeout") opts.front_timeout = seconds;
                else if (arg == "--gpu-timeout") opts.gpu_timeout = seconds;
                else if (arg == "--cl-timeout") opts.cl_timeout = seconds;
            }
            continue;
        }
        if (in_list(kBoolOptions, arg)) {
            i += 1;
            if (arg == "--fallback-msvc") opts.fallback = true;
            else if (arg == "--strict" || arg == "--no-fallback") opts.fallback = false;
            else if (arg == "--direct-ir") opts.direct_ir = true;
            else if (arg == "--gpu-front") opts.gpu_front = true;
            else if (arg == "--summary") opts.summary = true;
            else if (arg == "--reset-summary") opts.reset_summary = true;
            else if (arg == "--verbose" || arg == "-v") opts.verbose = true;
            else if (arg == "--keep-temp") opts.keep_temp = true;
            else if (arg == "--no-abi-normalize") opts.normalize_abi = false;
            else if (arg == "--no-default-cpu-o2") opts.cpu_o2_no_default = true;
            else if (arg == "--no-guard") opts.guard = false;
            else if (arg == "--guard") opts.guard = true;
            else if (arg == "--work-steal" || arg == "--cpu-steal") opts.work_steal = true;
            else if (arg == "--pch") opts.pch = true;
            else if (arg == "--no-obj-cache") opts.obj_cache = false;
            else if (arg == "--help" || arg == "-h") opts.help = true;
            continue;
        }
        if (starts_with(arg, "--")) {
            throw DriverError("unknown driver option: " + arg);
        }
        cl_args.push_back(arg);
        i += 1;
    }

    if (opts.timeout.has_value()) {
        if (!opts.preprocess_timeout.has_value()) opts.preprocess_timeout = opts.timeout;
        if (!opts.front_timeout.has_value()) opts.front_timeout = opts.timeout;
        if (!opts.gpu_timeout.has_value()) opts.gpu_timeout = opts.timeout;
        if (!opts.cl_timeout.has_value()) opts.cl_timeout = opts.timeout;
    }
    if (!opts.preprocess_timeout.has_value()) opts.preprocess_timeout = 60.0;
    if (!opts.front_timeout.has_value()) opts.front_timeout = 60.0;
    if (!opts.gpu_timeout.has_value()) opts.gpu_timeout = 120.0;
    if (!opts.cl_timeout.has_value()) opts.cl_timeout = 120.0;

    std::vector<std::string> names;
    if (!opts.cpu_o2_no_default) {
        for (const char* name : kDefaultCpuO2Tus) names.push_back(name);
    }
    for (const std::string& env_name :
         tool_env::env_names(tool_env::EnvVar::CPU_O2_TUS)) {
        std::string env_value = getenv_str(env_name.c_str());
        if (!env_value.empty()) {
            auto parsed = parse_name_list(env_value);
            names.insert(names.end(), parsed.begin(), parsed.end());
        }
    }
    names.insert(names.end(), opts.cpu_o2.begin(), opts.cpu_o2.end());
    std::vector<std::string> unique;
    std::vector<std::string> seen;
    for (const std::string& name : names) {
        std::string key = normalize_match(name);
        bool present = false;
        for (const std::string& s : seen) {
            if (s == key) {
                present = true;
                break;
            }
        }
        if (!present) {
            seen.push_back(key);
            unique.push_back(name);
        }
    }
    opts.cpu_o2 = unique;
    return {opts, cl_args};
}

std::vector<BatchTarget> load_batch_manifest(const std::string& path) {
    auto data = read_file_bytes(path);
    if (!data.has_value()) {
        throw DriverError("cannot read batch manifest: " + path);
    }
    std::string text = *data;
    if (text.size() >= 3 && static_cast<unsigned char>(text[0]) == 0xEF &&
        static_cast<unsigned char>(text[1]) == 0xBB &&
        static_cast<unsigned char>(text[2]) == 0xBF) {
        text.erase(0, 3);
    }
    auto parsed = JsonValue::parse(text);
    if (!parsed.has_value() || !parsed->is_array()) {
        throw DriverError("batch manifest must be a JSON array of {src, obj} objects");
    }
    if (parsed->arr.empty()) {
        throw DriverError("batch manifest contains no targets");
    }
    std::vector<BatchTarget> targets;
    targets.reserve(parsed->arr.size());
    for (size_t i = 0; i < parsed->arr.size(); ++i) {
        const JsonValue& entry = parsed->arr[i];
        if (!entry.is_object()) {
            throw DriverError("batch manifest entry " + std::to_string(i) +
                              " must be an object");
        }
        const JsonValue* src = entry.get("src");
        const JsonValue* obj = entry.get("obj");
        if (src == nullptr || !src->is_string() || src->s.empty()) {
            throw DriverError("batch manifest entry " + std::to_string(i) +
                              " needs a non-empty src string");
        }
        if (obj == nullptr || !obj->is_string() || obj->s.empty()) {
            throw DriverError("batch manifest entry " + std::to_string(i) +
                              " needs a non-empty obj string");
        }
        std::optional<std::string> depfile;
        if (const JsonValue* dep = entry.get("depfile")) {
            if (!dep->is_string() || dep->s.empty()) {
                throw DriverError("batch manifest entry " + std::to_string(i) +
                                  " depfile must be a non-empty string");
            }
            depfile = dep->s;
        }
        targets.push_back(BatchTarget{src->s, obj->s, std::move(depfile)});
    }
    return targets;
}

ClInfo parse_cl_args(const std::vector<std::string>& args) {
    ClInfo info;
    auto take_output_value = [&](size_t index, size_t attached_index) {
        std::string value = args[index].substr(attached_index);
        size_t next = index;
        if (!value.empty() && value[0] == ':') value = value.substr(1);
        if (value.empty() && index + 1 < args.size()) {
            value = args[index + 1];
            next = index + 1;
        }
        return std::make_pair(value, next);
    };
    size_t i = 0;
    while (i < args.size()) {
        const std::string& arg = args[i];
        if (arg.empty()) {
            i += 1;
            continue;
        }
        if (arg[0] != '/' && arg[0] != '-') {
            info.sources.push_back(arg);
            i += 1;
            continue;
        }
        std::string low = lower_ascii(arg);
        if (low == "/c" || low == "-c") {
            info.is_compile = true;
            i += 1;
        } else if (low == "/nologo") {
            i += 1;
        } else if (starts_with(low, "/fo")) {
            auto taken = take_output_value(i, 3);
            info.out_spec = taken.first;
            i = taken.second + 1;
        } else if (starts_with(low, "/fe") || starts_with(low, "/fd") || starts_with(low, "/fm")) {
            auto taken = take_output_value(i, 3);
            (void)taken;
            i = taken.second + 1;
        } else if (starts_with(low, "/mp")) {
            i += 1;
        } else if (low == "/showincludes") {
            info.show_includes = true;
            i += 1;
        } else if (starts_with(arg, "/Fi")) {
            // /Fi<file> preprocess output; /FI<header> force include (case matters).
            if (arg.size() > 3) i += 1;
            else i += 2;
        } else if (arg == "/P" || arg == "/E" || arg == "/EP") {
            i += 1;
        } else if (low == "/tp") {
            info.force_cpp = true;
            info.flags.push_back(arg);
            i += 1;
        } else if (low == "/tc") {
            info.force_c = true;
            info.flags.push_back(arg);
            i += 1;
        } else if ((arg == "/D" || arg == "/I" || arg == "/FI") && i + 1 < args.size()) {
            info.flags.push_back(arg);
            info.flags.push_back(args[i + 1]);
            i += 2;
        } else {
            info.flags.push_back(arg);
            i += 1;
        }
    }
    return info;
}

std::vector<std::string> normalize_cl_flags(const std::vector<std::string>& flags,
                                            bool normalize_abi) {
    std::vector<std::string> out;
    bool seen_utf8 = false;
    bool seen_crt = false;
    size_t i = 0;
    while (i < flags.size()) {
        const std::string& arg = flags[i];
        std::string low = lower_ascii(arg);
        if ((arg == "/D" || arg == "/I" || arg == "/FI") && i + 1 < flags.size()) {
            const std::string& value = flags[i + 1];
            std::string value_low = lower_ascii(value);
            if (arg == "/D" && normalize_abi && starts_with(value_low, "_iterator_debug_level=")) {
                i += 2;
                continue;
            }
            if (arg == "/D" && value_low == "_iterator_debug_level") {
                i += 2;
                continue;
            }
            out.push_back(arg);
            out.push_back(value);
            i += 2;
            continue;
        }
        std::string crt;
        if (!low.empty() && (low[0] == '/' || low[0] == '-')) crt = low.substr(1);
        if (normalize_abi &&
            (crt == "md" || crt == "mdd" || crt == "mt" || crt == "mtd" || crt == "ld" ||
             crt == "ldd")) {
            seen_crt = true;
            out.push_back(arg);
            i += 1;
            continue;
        }
        if (normalize_abi && (starts_with(low, "/d_iterator_debug_level") ||
                              starts_with(low, "-d_iterator_debug_level"))) {
            i += 1;
            continue;
        }
        if (low == "/utf-8" || low == "-utf-8") seen_utf8 = true;
        out.push_back(arg);
        i += 1;
    }
    if (normalize_abi) {
        if (!seen_crt) out.push_back("/MD");
        out.push_back("/D_ITERATOR_DEBUG_LEVEL=0");
    }
    if (!seen_utf8) out.push_back("/utf-8");
    return out;
}

std::vector<std::string> force_o2(const std::vector<std::string>& flags) {
    std::vector<std::string> out;
    for (const std::string& arg : flags) {
        if (arg.size() == 3 && arg[0] == '/') {
            std::string rest = lower_ascii(arg.substr(1));
            if (rest == "od" || rest == "o1" || rest == "o2" || rest == "ox" || rest == "os" ||
                rest == "ot") {
                continue;
            }
        }
        out.push_back(arg);
    }
    out.push_back("/O2");
    return out;
}

std::vector<std::string> translate_gpu_c_flags(const std::vector<std::string>& flags) {
    std::vector<std::string> out;
    size_t i = 0;
    while (i < flags.size()) {
        const std::string& arg = flags[i];
        std::string low = lower_ascii(arg);
        if ((arg == "/I" || arg == "/D" || arg == "/FI") && i + 1 < flags.size()) {
            const std::string& value = flags[i + 1];
            if (arg == "/I") {
                out.push_back("-I");
                out.push_back(value);
            } else if (arg == "/D") {
                out.push_back("-D");
                out.push_back(value);
            } else {
                out.push_back("-include");
                out.push_back(value);
            }
            i += 2;
            continue;
        }
        if (starts_with(arg, "/I") && arg.size() > 2) {
            out.push_back("-I");
            out.push_back(arg.substr(2));
        } else if (starts_with(arg, "/D") && arg.size() > 2) {
            out.push_back("-D");
            out.push_back(arg.substr(2));
        } else if (starts_with(arg, "/FI") && arg.size() > 3) {
            out.push_back("-include");
            out.push_back(arg.substr(3));
        } else if (starts_with(low, "/std:")) {
            std::string value = low.substr(5);
            if (value == "c11" || value == "c17" || value == "gnu11" || value == "gnu17") {
                out.push_back("-std=" + value);
            } else if (value == "clatest") {
                out.push_back("-std=c17");
            }
        }
        i += 1;
    }
    return out;
}

std::string source_kind(const std::string& source, const ClInfo& cl_info) {
    if (cl_info.force_cpp) return "cpp";
    if (cl_info.force_c) return "c";
    std::string ext = extension_lower(source);
    if (ext == ".cpp" || ext == ".cxx" || ext == ".cc" || ext == ".c++" || ext == ".cp" ||
        ext == ".cuh") {
        return "cpp";
    }
    return "c";
}

std::string output_path_for(const std::string& source, const std::optional<std::string>& out_spec,
                            size_t source_count) {
    std::string stem_name = stem(source);
    if (out_spec.has_value() && !out_spec->empty()) {
        const std::string& spec = *out_spec;
        char last = spec[spec.size() - 1];
        if (last == '/' || last == '\\' || dir_exists(spec)) {
            return join_path(spec, stem_name + ".obj");
        }
        if (source_count > 1) {
            std::string directory = dirname(spec);
            if (directory.empty()) directory = ".";
            return join_path(directory, stem_name + ".obj");
        }
        return spec;
    }
    return stem_name + ".obj";
}

bool is_cpu_o2(const std::string& source, const std::vector<std::string>& entries) {
    std::string src = normalize_match(absolute_path(source));
    std::string base = basename(src);
    // normalize_match turns backslashes into '/', so basename works on the normalized string.
    size_t slash = src.rfind('/');
    base = slash == std::string::npos ? src : src.substr(slash + 1);
    for (const std::string& entry : entries) {
        std::string match = normalize_match(entry);
        if (match.empty()) continue;
        if (match.find('/') == std::string::npos) {
            if (base == match) return true;
        } else {
            std::string stripped = lstrip_chars(match, "./");
            if (src == match || ends_with(src, "/" + stripped)) return true;
        }
    }
    return false;
}

std::string display_tu(const std::string& source) {
    try {
        std::string cwd = current_dir();
        std::filesystem::path abs = upath(absolute_path(source));
        std::filesystem::path relp = abs.lexically_relative(upath(cwd));
        std::string rel = path_utf8(relp);
        bool absolute_like = !rel.empty() && (rel[0] == '/' || rel[0] == '\\' ||
                                              (rel.size() >= 2 && rel[1] == ':'));
        if (!rel.empty() && !starts_with(rel, "..") && !absolute_like) {
            return replace_all(rel, "\\", "/");
        }
    } catch (...) {
    }
    return basename(source);
}

std::string resolve_state_file(const Options& opts) {
    if (opts.state_file.has_value()) return *opts.state_file;
    std::string env_value = tool_env::get_string(tool_env::EnvVar::DRIVER_STATE);
    if (env_value.empty()) env_value = tool_env::get_string(tool_env::EnvVar::STATE_FILE);
    if (!env_value.empty()) return env_value;
    return join_path(join_path(temp_dir(), tool_env::tool_name() + "_driver"), "state.jsonl");
}

}  // namespace drv
