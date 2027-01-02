#pragma once

#include <cstddef>
#include <cstdlib>
#include <cstring>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "tool_env_generated.h"

namespace drv {
namespace tool_env {

using EnvVar = generated::Var;
using Var = generated::Var;

inline const generated::VarInfo& info(EnvVar var) {
    return generated::kVarInfos[static_cast<size_t>(var)];
}

inline const char* default_tool_name() {
    return generated::kDefaultToolName;
}

inline std::string ascii_upper(const std::string& s) {
    std::string out;
    out.reserve(s.size());
    for (unsigned char c : s) {
        if (c >= 'a' && c <= 'z') out.push_back(static_cast<char>(c - 'a' + 'A'));
        else out.push_back(static_cast<char>(c));
    }
    return out;
}

inline std::string ascii_lower(const std::string& s) {
    std::string out;
    out.reserve(s.size());
    for (unsigned char c : s) {
        if (c >= 'A' && c <= 'Z') out.push_back(static_cast<char>(c - 'A' + 'a'));
        else out.push_back(static_cast<char>(c));
    }
    return out;
}

inline std::string trim(const std::string& s) {
    size_t b = 0;
    size_t e = s.size();
    while (b < e && (s[b] == ' ' || s[b] == '\t' || s[b] == '\r' || s[b] == '\n')) ++b;
    while (e > b && (s[e - 1] == ' ' || s[e - 1] == '\t' || s[e - 1] == '\r' || s[e - 1] == '\n')) --e;
    return s.substr(b, e - b);
}

inline std::string canonical_prefix(const std::string& name) {
    std::string out;
    bool pending_sep = false;
    for (unsigned char c : name) {
        bool alnum = (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') ||
                     (c >= 'a' && c <= 'z');
        if (alnum) {
            if (pending_sep && !out.empty()) out.push_back('_');
            if (c >= 'a' && c <= 'z') out.push_back(static_cast<char>(c - 'a' + 'A'));
            else out.push_back(static_cast<char>(c));
            pending_sep = false;
        } else {
            pending_sep = true;
        }
    }
    while (!out.empty() && out.front() == '_') out.erase(out.begin());
    while (!out.empty() && out.back() == '_') out.pop_back();
    if (out.empty()) out = "TOOL";
    out.push_back('_');
    return out;
}

inline std::optional<std::string> get_named_optional(const std::string& name) {
    if (name.empty()) return std::nullopt;
    const char* value = std::getenv(name.c_str());
    if (!value || value[0] == '\0') return std::nullopt;
    return std::string(value);
}

inline std::vector<std::string> legacy_names(EnvVar var) {
    const generated::VarInfo& def = info(var);
    std::vector<std::string> out;
    for (size_t i = 0; i < def.legacy_count; ++i) {
        if (!def.legacy || !def.legacy[i]) continue;
        std::string name(def.legacy[i]);
        bool present = false;
        for (const std::string& existing : out) {
            if (existing == name) {
                present = true;
                break;
            }
        }
        if (!present) out.push_back(name);
    }
    return out;
}

inline std::string tool_name() {
    if (auto raw = get_named_optional(generated::kToolNameEnv)) {
        return trim(*raw);
    }
    for (const std::string& alias : legacy_names(EnvVar::TOOL_NAME)) {
        if (auto raw = get_named_optional(alias)) {
            std::string value = trim(*raw);
            if (!value.empty()) return value;
        }
    }
    return generated::kDefaultToolName;
}

inline std::string env_prefix() {
    return canonical_prefix(tool_name());
}

inline std::string env_name(EnvVar var) {
    return env_prefix() + info(var).suffix;
}

inline std::vector<std::string> env_names(EnvVar var) {
    std::vector<std::string> out;
    std::string canonical = env_name(var);
    out.push_back(canonical);
    for (const std::string& alias : legacy_names(var)) {
        if (alias == canonical) continue;
        bool present = false;
        for (const std::string& existing : out) {
            if (existing == alias) {
                present = true;
                break;
            }
        }
        if (!present) out.push_back(alias);
    }
    return out;
}

inline std::optional<std::string> get_env(EnvVar var) {
    for (const std::string& name : env_names(var)) {
        if (auto value = get_named_optional(name)) return value;
    }
    return std::nullopt;
}

inline bool env_is_set(EnvVar var) {
    for (const std::string& name : env_names(var)) {
        if (std::getenv(name.c_str()) != nullptr) return true;
    }
    return false;
}

inline std::string get_string(EnvVar var) {
    if (auto raw = get_env(var)) return *raw;
    const generated::VarInfo& def = info(var);
    if (def.has_default && def.default_value) return std::string(def.default_value);
    return std::string();
}

inline std::string get_path(EnvVar var) {
    return get_string(var);
}

inline bool is_false_token(const std::string& value) {
    std::string low = ascii_lower(trim(value));
    return low == "0" || low == "false" || low == "off" || low == "no" ||
           low == "disable" || low == "disabled";
}

inline bool is_disabled(EnvVar var) {
    auto raw = get_env(var);
    return raw.has_value() && is_false_token(*raw);
}

inline bool get_bool(EnvVar var) {
    if (auto raw = get_env(var)) return !is_false_token(*raw);
    const generated::VarInfo& def = info(var);
    return def.has_default && def.default_value && std::strcmp(def.default_value, "true") == 0;
}

inline std::optional<long long> parse_int_value(const std::string& raw) {
    std::string text = trim(raw);
    if (text.empty()) return std::nullopt;
    char* endp = nullptr;
    long long value = std::strtoll(text.c_str(), &endp, 10);
    if (endp && *endp == '\0') return value;
    endp = nullptr;
    double d = std::strtod(text.c_str(), &endp);
    if (endp && *endp == '\0') return static_cast<long long>(d);
    return std::nullopt;
}

inline long long get_int(EnvVar var) {
    if (auto raw = get_env(var)) {
        if (auto parsed = parse_int_value(*raw)) return *parsed;
    }
    const generated::VarInfo& def = info(var);
    if (def.has_default && def.default_value) {
        if (auto parsed = parse_int_value(def.default_value)) return *parsed;
    }
    return 0;
}

inline std::string normalize_value(EnvVar var, const std::string& raw) {
    const generated::VarInfo& def = info(var);
    std::string type = def.type ? def.type : "string";
    if (raw.empty()) return std::string();
    if (type == "bool") return is_false_token(raw) ? "0" : "1";
    if (type == "int" || type == "uint") {
        if (auto parsed = parse_int_value(raw)) return std::to_string(*parsed);
        return trim(raw);
    }
    return raw;
}

inline std::string normalized_env_value(EnvVar var) {
    const generated::VarInfo& def = info(var);
    std::string type = def.type ? def.type : "string";
    if (type == "bool") return get_bool(var) ? "1" : "0";
    if (type == "int" || type == "uint") {
        if (auto raw = get_env(var)) {
            if (auto parsed = parse_int_value(*raw)) return std::to_string(*parsed);
            return trim(*raw);
        }
        if (def.has_default && def.default_value) return std::string(def.default_value);
        return std::string();
    }
    if (auto raw = get_env(var)) return *raw;
    if (def.has_default && def.default_value) return std::string(def.default_value);
    return std::string();
}

inline std::vector<EnvVar> vars_in_scope(const char* scope) {
    std::vector<EnvVar> out;
    for (size_t i = 0; i < generated::kVarCount; ++i) {
        const generated::VarInfo& def = generated::kVarInfos[i];
        if (scope && def.scope && std::strcmp(def.scope, scope) == 0) {
            out.push_back(def.id);
        }
    }
    return out;
}

inline const std::vector<std::string>& fixed_env_names() {
    static const std::vector<std::string> names = [] {
        std::vector<std::string> out;
        for (size_t i = 0; i < generated::kFixedEnvCount; ++i) {
            if (generated::kFixedEnvNames[i]) out.push_back(generated::kFixedEnvNames[i]);
        }
        return out;
    }();
    return names;
}

inline std::vector<std::string> tool_env_names() {
    std::vector<std::string> out;
    auto add = [&](const std::string& name) {
        if (name.empty()) return;
        for (const std::string& existing : out) {
            if (existing == name) return;
        }
        out.push_back(name);
    };
    add(generated::kToolNameEnv);
    for (size_t i = 0; i < generated::kVarCount; ++i) {
        for (const std::string& name : env_names(generated::kVarInfos[i].id)) add(name);
    }
    return out;
}

inline std::vector<std::string> managed_env_names() {
    std::vector<std::string> out = fixed_env_names();
    for (const std::string& name : tool_env_names()) {
        bool present = false;
        for (const std::string& existing : out) {
            if (existing == name) {
                present = true;
                break;
            }
        }
        if (!present) out.push_back(name);
    }
    return out;
}

struct ForwardedEnvEntry {
    int var = -1;
    bool fixed = false;
    std::string name;
};

inline std::vector<ForwardedEnvEntry> forwarded_env_entries() {
    std::vector<ForwardedEnvEntry> out;
    for (const std::string& name : fixed_env_names()) {
        out.push_back({-1, true, name});
    }
    for (size_t i = 0; i < generated::kVarCount; ++i) {
        const generated::VarInfo& def = generated::kVarInfos[i];
        if (!def.forward_env) continue;
        if (def.scope && std::strcmp(def.scope, "startup") == 0) continue;
        ForwardedEnvEntry entry;
        entry.var = static_cast<int>(i);
        entry.fixed = false;
        entry.name = env_name(def.id);
        out.push_back(std::move(entry));
    }
    return out;
}

inline std::vector<std::string> forwarded_env_names() {
    std::vector<std::string> out;
    for (const ForwardedEnvEntry& entry : forwarded_env_entries()) out.push_back(entry.name);
    return out;
}

inline std::vector<std::pair<std::string, std::string>> forwarded_env_pairs() {
    std::vector<std::pair<std::string, std::string>> out;
    for (const ForwardedEnvEntry& entry : forwarded_env_entries()) {
        std::optional<std::string> value;
        if (entry.fixed) value = get_named_optional(entry.name);
        else value = get_env(static_cast<EnvVar>(entry.var));
        out.emplace_back(entry.name, value ? *value : std::string());
    }
    return out;
}

inline std::vector<std::pair<std::string, std::string>> cache_key_env_pairs() {
    std::vector<std::pair<std::string, std::string>> out;
    for (size_t i = 0; i < generated::kVarCount; ++i) {
        const generated::VarInfo& def = generated::kVarInfos[i];
        if (!def.cache_key) continue;
        out.emplace_back(def.suffix ? def.suffix : "", normalized_env_value(def.id));
    }
    return out;
}

}  // namespace tool_env
}  // namespace drv
