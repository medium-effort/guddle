#include "state.h"

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <algorithm>
#include <cctype>
#include <cerrno>
#include <charconv>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <functional>
#include <map>
#include <utility>

#include "util.h"

namespace drv {

JsonValue JsonValue::make_null() { return JsonValue(); }
JsonValue JsonValue::make_bool(bool v) {
    JsonValue j;
    j.type = Type::Bool;
    j.b = v;
    return j;
}
JsonValue JsonValue::make_int(long long v) {
    JsonValue j;
    j.type = Type::Int;
    j.i = v;
    return j;
}
JsonValue JsonValue::make_number(double v) {
    JsonValue j;
    j.type = Type::Double;
    j.d = v;
    return j;
}
JsonValue JsonValue::make_string(std::string v) {
    JsonValue j;
    j.type = Type::String;
    j.s = std::move(v);
    return j;
}
JsonValue JsonValue::make_array() {
    JsonValue j;
    j.type = Type::Array;
    return j;
}
JsonValue JsonValue::make_object() {
    JsonValue j;
    j.type = Type::Object;
    return j;
}

const JsonValue* JsonValue::get(const std::string& key) const {
    if (type != Type::Object) return nullptr;
    auto it = obj.find(key);
    if (it == obj.end()) return nullptr;
    return &it->second;
}

JsonValue* JsonValue::find(const std::string& key) {
    if (type != Type::Object) return nullptr;
    auto it = obj.find(key);
    if (it == obj.end()) return nullptr;
    return &it->second;
}

JsonValue& JsonValue::set(const std::string& key, JsonValue value) {
    if (type != Type::Object) {
        type = Type::Object;
        obj.clear();
    }
    obj[key] = std::move(value);
    return *this;
}

void JsonValue::push(JsonValue value) {
    if (type != Type::Array) {
        type = Type::Array;
        arr.clear();
    }
    arr.push_back(std::move(value));
}

std::string json_python_float(double v) {
    if (std::isnan(v)) return "NaN";
    if (std::isinf(v)) return v < 0 ? "-Infinity" : "Infinity";
    char buf[64];
    auto res = std::to_chars(buf, buf + sizeof(buf), v);
    std::string s;
    if (res.ec == std::errc()) {
        s.assign(buf, res.ptr);
    } else {
        std::snprintf(buf, sizeof(buf), "%.17g", v);
        s = buf;
    }
    if (s.find('.') == std::string::npos && s.find('e') == std::string::npos &&
        s.find('E') == std::string::npos && s.find("inf") == std::string::npos &&
        s.find("nan") == std::string::npos) {
        s += ".0";
    }
    return s;
}

static void append_json_string(std::string& out, const std::string& s) {
    static const char* hex = "0123456789abcdef";
    out.push_back('"');
    size_t i = 0;
    size_t n = s.size();
    while (i < n) {
        unsigned char c = static_cast<unsigned char>(s[i]);
        if (c < 0x80) {
            unsigned int cp = c;
            ++i;
            if (cp == '"') out += "\\\"";
            else if (cp == '\\') out += "\\\\";
            else if (cp == '\b') out += "\\b";
            else if (cp == '\f') out += "\\f";
            else if (cp == '\n') out += "\\n";
            else if (cp == '\r') out += "\\r";
            else if (cp == '\t') out += "\\t";
            else if (cp < 0x20) {
                out += "\\u00";
                out.push_back(hex[(cp >> 4) & 0xf]);
                out.push_back(hex[cp & 0xf]);
            } else {
                out.push_back(static_cast<char>(cp));
            }
            continue;
        }
        // Decode UTF-8; invalid sequences become U+FFFD like errors="replace".
        size_t need = 0;
        unsigned int cp = 0;
        if ((c & 0xE0) == 0xC0) {
            need = 2;
            cp = c & 0x1F;
        } else if ((c & 0xF0) == 0xE0) {
            need = 3;
            cp = c & 0x0F;
        } else if ((c & 0xF8) == 0xF0) {
            need = 4;
            cp = c & 0x07;
        }
        bool ok = need != 0 && i + need <= n;
        if (ok) {
            for (size_t k = 1; k < need; ++k) {
                unsigned char cc = static_cast<unsigned char>(s[i + k]);
                if ((cc & 0xC0) != 0x80) {
                    ok = false;
                    break;
                }
                cp = (cp << 6) | (cc & 0x3F);
            }
        }
        if (ok) {
            if ((need == 2 && cp < 0x80) || (need == 3 && cp < 0x800) ||
                (need == 4 && (cp < 0x10000 || cp > 0x10FFFF)) ||
                (cp >= 0xD800 && cp <= 0xDFFF)) {
                ok = false;
            }
        }
        if (!ok) {
            out += "\\ufffd";
            ++i;
            continue;
        }
        i += need;
        if (cp <= 0xFFFF) {
            out += "\\u";
            for (int shift = 12; shift >= 0; shift -= 4) out.push_back(hex[(cp >> shift) & 0xf]);
        } else {
            unsigned int v = cp - 0x10000;
            unsigned int hi = 0xD800 + (v >> 10);
            unsigned int lo = 0xDC00 + (v & 0x3FF);
            out += "\\u";
            for (int shift = 12; shift >= 0; shift -= 4) out.push_back(hex[(hi >> shift) & 0xf]);
            out += "\\u";
            for (int shift = 12; shift >= 0; shift -= 4) out.push_back(hex[(lo >> shift) & 0xf]);
        }
    }
    out.push_back('"');
}

static void dump_value(std::string& out, const JsonValue& v, bool compact) {
    switch (v.type) {
        case JsonValue::Type::Null:
            out += "null";
            break;
        case JsonValue::Type::Bool:
            out += v.b ? "true" : "false";
            break;
        case JsonValue::Type::Int:
            out += std::to_string(v.i);
            break;
        case JsonValue::Type::Double:
            out += json_python_float(v.d);
            break;
        case JsonValue::Type::String:
            append_json_string(out, v.s);
            break;
        case JsonValue::Type::Array: {
            out.push_back('[');
            for (size_t i = 0; i < v.arr.size(); ++i) {
                if (i > 0) out += compact ? "," : ", ";
                dump_value(out, v.arr[i], compact);
            }
            out.push_back(']');
            break;
        }
        case JsonValue::Type::Object: {
            out.push_back('{');
            bool first = true;
            for (const auto& kv : v.obj) {
                if (!first) out += compact ? "," : ", ";
                first = false;
                append_json_string(out, kv.first);
                out += compact ? ":" : ": ";
                dump_value(out, kv.second, compact);
            }
            out.push_back('}');
            break;
        }
    }
}

std::string JsonValue::dump(bool compact) const {
    std::string out;
    dump_value(out, *this, compact);
    return out;
}

namespace {

struct JsonParser {
    const std::string& s;
    size_t pos = 0;

    explicit JsonParser(const std::string& text) : s(text) {}

    void skip_ws() {
        while (pos < s.size()) {
            char c = s[pos];
            if (c == ' ' || c == '\t' || c == '\n' || c == '\r') ++pos;
            else break;
        }
    }

    bool consume(char c) {
        if (pos < s.size() && s[pos] == c) {
            ++pos;
            return true;
        }
        return false;
    }

    bool parse_hex4(unsigned int& out) {
        if (pos + 4 > s.size()) return false;
        out = 0;
        for (int k = 0; k < 4; ++k) {
            char c = s[pos++];
            out <<= 4;
            if (c >= '0' && c <= '9') out |= static_cast<unsigned int>(c - '0');
            else if (c >= 'a' && c <= 'f') out |= static_cast<unsigned int>(c - 'a' + 10);
            else if (c >= 'A' && c <= 'F') out |= static_cast<unsigned int>(c - 'A' + 10);
            else return false;
        }
        return true;
    }

    static void append_utf8(std::string& out, unsigned int cp) {
        if (cp <= 0x7F) out.push_back(static_cast<char>(cp));
        else if (cp <= 0x7FF) {
            out.push_back(static_cast<char>(0xC0 | (cp >> 6)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else if (cp <= 0xFFFF) {
            out.push_back(static_cast<char>(0xE0 | (cp >> 12)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else {
            out.push_back(static_cast<char>(0xF0 | (cp >> 18)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        }
    }

    bool parse_string(std::string& out) {
        if (!consume('"')) return false;
        while (pos < s.size()) {
            char c = s[pos++];
            if (c == '"') return true;
            if (c == '\\') {
                if (pos >= s.size()) return false;
                char e = s[pos++];
                switch (e) {
                    case '"': out.push_back('"'); break;
                    case '\\': out.push_back('\\'); break;
                    case '/': out.push_back('/'); break;
                    case 'b': out.push_back('\b'); break;
                    case 'f': out.push_back('\f'); break;
                    case 'n': out.push_back('\n'); break;
                    case 'r': out.push_back('\r'); break;
                    case 't': out.push_back('\t'); break;
                    case 'u': {
                        unsigned int cp = 0;
                        if (!parse_hex4(cp)) return false;
                        if (cp >= 0xD800 && cp <= 0xDBFF) {
                            if (pos + 2 <= s.size() && s[pos] == '\\' && s[pos + 1] == 'u') {
                                pos += 2;
                                unsigned int lo = 0;
                                if (!parse_hex4(lo)) return false;
                                cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                            }
                        }
                        append_utf8(out, cp);
                        break;
                    }
                    default:
                        return false;
                }
            } else {
                out.push_back(c);
            }
        }
        return false;
    }

    bool parse_number(JsonValue& out) {
        size_t start = pos;
        if (pos < s.size() && s[pos] == '-') ++pos;
        while (pos < s.size() && std::isdigit(static_cast<unsigned char>(s[pos]))) ++pos;
        bool is_float = false;
        if (pos < s.size() && s[pos] == '.') {
            is_float = true;
            ++pos;
            while (pos < s.size() && std::isdigit(static_cast<unsigned char>(s[pos]))) ++pos;
        }
        if (pos < s.size() && (s[pos] == 'e' || s[pos] == 'E')) {
            is_float = true;
            ++pos;
            if (pos < s.size() && (s[pos] == '+' || s[pos] == '-')) ++pos;
            while (pos < s.size() && std::isdigit(static_cast<unsigned char>(s[pos]))) ++pos;
        }
        std::string text = s.substr(start, pos - start);
        if (text.empty()) return false;
        if (is_float) {
            bool ok = false;
            double v = json_to_double(JsonValue::make_string(text), ok);
            if (!ok) return false;
            out = JsonValue::make_number(v);
            return true;
        }
        errno = 0;
        char* endp = nullptr;
        long long v = std::strtoll(text.c_str(), &endp, 10);
        if (errno == ERANGE || endp == text.c_str() || *endp != '\0') {
            double dv = std::strtod(text.c_str(), nullptr);
            out = JsonValue::make_number(dv);
            return true;
        }
        out = JsonValue::make_int(v);
        return true;
    }

    bool parse_value(JsonValue& out, int depth = 0) {
        if (depth > 64) return false;
        skip_ws();
        if (pos >= s.size()) return false;
        char c = s[pos];
        if (c == '"') {
            std::string str;
            if (!parse_string(str)) return false;
            out = JsonValue::make_string(std::move(str));
            return true;
        }
        if (c == '{') {
            ++pos;
            out = JsonValue::make_object();
            skip_ws();
            if (consume('}')) return true;
            while (true) {
                skip_ws();
                std::string key;
                if (!parse_string(key)) return false;
                skip_ws();
                if (!consume(':')) return false;
                JsonValue value;
                if (!parse_value(value, depth + 1)) return false;
                out.obj[key] = std::move(value);
                skip_ws();
                if (consume(',')) continue;
                if (consume('}')) return true;
                return false;
            }
        }
        if (c == '[') {
            ++pos;
            out = JsonValue::make_array();
            skip_ws();
            if (consume(']')) return true;
            while (true) {
                JsonValue value;
                if (!parse_value(value, depth + 1)) return false;
                out.arr.push_back(std::move(value));
                skip_ws();
                if (consume(',')) continue;
                if (consume(']')) return true;
                return false;
            }
        }
        if (c == 't' && s.compare(pos, 4, "true") == 0) {
            pos += 4;
            out = JsonValue::make_bool(true);
            return true;
        }
        if (c == 'f' && s.compare(pos, 5, "false") == 0) {
            pos += 5;
            out = JsonValue::make_bool(false);
            return true;
        }
        if (c == 'n' && s.compare(pos, 4, "null") == 0) {
            pos += 4;
            out = JsonValue::make_null();
            return true;
        }
        return parse_number(out);
    }
};

}  // namespace

std::optional<JsonValue> JsonValue::parse(const std::string& text) {
    JsonParser parser(text);
    JsonValue out;
    if (!parser.parse_value(out)) return std::nullopt;
    parser.skip_ws();
    if (parser.pos != text.size()) return std::nullopt;
    return out;
}

bool json_truthy(const JsonValue& v) {
    switch (v.type) {
        case JsonValue::Type::Null: return false;
        case JsonValue::Type::Bool: return v.b;
        case JsonValue::Type::Int: return v.i != 0;
        case JsonValue::Type::Double: return v.d != 0.0;
        case JsonValue::Type::String: return !v.s.empty();
        case JsonValue::Type::Array: return !v.arr.empty();
        case JsonValue::Type::Object: return !v.obj.empty();
    }
    return false;
}

double json_to_double(const JsonValue& v, bool& ok) {
    ok = true;
    switch (v.type) {
        case JsonValue::Type::Int: return static_cast<double>(v.i);
        case JsonValue::Type::Double: return v.d;
        case JsonValue::Type::Bool: return v.b ? 1.0 : 0.0;
        case JsonValue::Type::String: {
            std::string s = trim_copy(v.s);
            if (s.empty()) {
                ok = false;
                return 0.0;
            }
            char* endp = nullptr;
            double d = std::strtod(s.c_str(), &endp);
            if (endp == s.c_str() || *endp != '\0') {
                ok = false;
                return 0.0;
            }
            return d;
        }
        default:
            ok = false;
            return 0.0;
    }
}

std::string json_to_display_string(const JsonValue& v) {
    switch (v.type) {
        case JsonValue::Type::String: return v.s;
        case JsonValue::Type::Int: return std::to_string(v.i);
        case JsonValue::Type::Double: return json_python_float(v.d);
        case JsonValue::Type::Bool: return v.b ? "True" : "False";
        case JsonValue::Type::Null: return "None";
        default: return v.dump();
    }
}

static bool with_state_lock(const std::string& state_file,
                            const std::function<bool()>& fn) {
    std::string parent = dirname(state_file);
    if (!parent.empty()) create_dirs(parent);
    std::string lock_path = state_file + ".lock";
    std::wstring wlock = wide_path(lock_path);
    HANDLE lock_handle = CreateFileW(wlock.c_str(), GENERIC_READ | GENERIC_WRITE,
                                     FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                                     nullptr, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (lock_handle == INVALID_HANDLE_VALUE) return false;
    LARGE_INTEGER sz;
    ZeroMemory(&sz, sizeof(sz));
    if (GetFileSizeEx(lock_handle, &sz) && sz.QuadPart == 0) {
        DWORD written = 0;
        WriteFile(lock_handle, "\0", 1, &written, nullptr);
        FlushFileBuffers(lock_handle);
    }
    OVERLAPPED ov;
    ZeroMemory(&ov, sizeof(ov));
    if (!LockFileEx(lock_handle, LOCKFILE_EXCLUSIVE_LOCK, 0, 1, 0, &ov)) {
        CloseHandle(lock_handle);
        return false;
    }
    bool ok = fn();
    UnlockFileEx(lock_handle, 0, 1, 0, &ov);
    CloseHandle(lock_handle);
    return ok;
}

void append_record(const std::string& state_file, const JsonValue& record) {
    std::string line = record.dump(false) + "\n";
    with_state_lock(state_file, [&]() -> bool {
        std::wstring wstate = wide_path(state_file);
        HANDLE state_handle =
            CreateFileW(wstate.c_str(), FILE_APPEND_DATA,
                        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
                        OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
        if (state_handle == INVALID_HANDLE_VALUE) return false;
        DWORD written = 0;
        WriteFile(state_handle, line.data(), static_cast<DWORD>(line.size()), &written, nullptr);
        CloseHandle(state_handle);
        return true;
    });
}

bool reset_state(const std::string& state_file) {
    return with_state_lock(state_file, [&]() -> bool {
        std::wstring wpath = wide_path(state_file);
        HANDLE h = CreateFileW(wpath.c_str(), GENERIC_WRITE,
                               FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
                               CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
        if (h == INVALID_HANDLE_VALUE) return false;
        CloseHandle(h);
        return true;
    });
}

std::map<std::string, JsonValue> load_records(const std::string& state_file) {
    std::map<std::string, JsonValue> records;
    auto data = read_file_bytes(state_file);
    if (!data) return records;
    for (const std::string& raw_line : split_lines(*data)) {
        std::string line = trim_copy(raw_line);
        if (line.empty()) continue;
        auto rec = JsonValue::parse(line);
        if (!rec || !rec->is_object()) continue;
        std::string key;
        const JsonValue* key_field = rec->get("key");
        if (key_field && json_truthy(*key_field)) {
            key = json_to_display_string(*key_field);
        } else {
            const JsonValue* tu_field = rec->get("tu");
            if (tu_field && json_truthy(*tu_field)) {
                key = json_to_display_string(*tu_field);
            } else {
                key = std::to_string(records.size());
            }
        }
        records[key] = *rec;
    }
    return records;
}

static std::string get_str(const JsonValue& rec, const std::string& key,
                           const std::string& fallback) {
    const JsonValue* v = rec.get(key);
    if (v && v->is_string()) return v->s;
    return fallback;
}

static std::string join_names(const std::vector<std::string>& names, size_t limit = 12) {
    std::string out;
    size_t n = std::min(names.size(), limit);
    for (size_t i = 0; i < n; ++i) {
        if (i > 0) out += ", ";
        out += names[i];
    }
    if (names.size() > limit) {
        out += " (+" + std::to_string(names.size() - limit) + " more)";
    }
    return out;
}

int print_summary(const std::string& state_file, bool verbose, std::ostream& out) {
    auto records = load_records(state_file);
    if (records.empty()) {
        out << "gpu2exe hybrid driver summary: no TUs recorded\n";
        return 0;
    }
    std::map<std::string, long long> counts;
    double total_seconds = 0.0;
    double gpu_seconds = 0.0;
    double cl_seconds = 0.0;
    for (const auto& kv : records) {
        const JsonValue& rec = kv.second;
        std::string route = get_str(rec, "route", "failed");
        counts[route] += 1;
        if (const JsonValue* seconds = rec.get("seconds")) {
            if (seconds->is_object()) {
                auto read_seconds = [&](const char* name) {
                    const JsonValue* v = seconds->get(name);
                    if (!v) return 0.0;
                    bool ok = false;
                    double d = json_to_double(*v, ok);
                    return ok ? d : 0.0;
                };
                total_seconds += read_seconds("total");
                gpu_seconds += read_seconds("gpu");
                cl_seconds += read_seconds("cl");
            }
        }
    }
    long long gpu_c = counts["gpu_c"];
    long long gpu_cpp = counts["gpu_cpp"];
    long long gpu_dir = counts["gpu_direct_ir"];
    long long gpu_total = gpu_c + gpu_cpp + gpu_dir;
    long long cpu_o2 = counts["cpu_o2"];
    long long cpu_steal = counts["cpu_steal"] + counts["cpu_steal_directir_fallback"];
    long long cached = counts["cached_obj"];
    long long fallback = counts["msvc_fallback"];
    long long failed = counts["failed"];
    std::string steal_text =
        cpu_steal ? (" | CPU-steal " + std::to_string(cpu_steal)) : std::string();
    char header[1024];
    std::snprintf(
        header, sizeof(header),
        "gpu2exe hybrid driver summary: %lld TUs | GPU %lld (C %lld, C++ %lld, direct-IR %lld) | "
        "CPU-O2 %lld%s | cached %lld | MSVC fallback %lld | failed %lld | total %.2fs (GPU %.2fs, CPU %.2fs)",
        static_cast<long long>(records.size()), gpu_total, gpu_c, gpu_cpp, gpu_dir, cpu_o2,
        steal_text.c_str(), cached, fallback, failed, total_seconds, gpu_seconds, cl_seconds);
    out << header << "\n";
    std::map<std::string, long long> fb_reasons;
    for (const auto& kv : records) {
        const JsonValue& rec = kv.second;
        if (get_str(rec, "route", "failed") == "msvc_fallback") {
            fb_reasons[get_str(rec, "reason", "unknown")] += 1;
        }
    }
    std::string reason_text;
    if (fb_reasons.empty()) {
        reason_text = "none";
    } else {
        std::vector<std::pair<std::string, long long>> items(fb_reasons.begin(), fb_reasons.end());
        std::sort(items.begin(), items.end(), [](const auto& a, const auto& b) {
            if (a.second != b.second) return a.second > b.second;
            return a.first < b.first;
        });
        for (size_t i = 0; i < items.size(); ++i) {
            if (i > 0) reason_text += ", ";
            reason_text += items[i].first + "=" + std::to_string(items[i].second);
        }
    }
    out << "  fallback reasons: " << reason_text << "\n";
    auto collect_tus = [&](const std::string& route) {
        std::vector<std::string> names;
        for (const auto& kv : records) {
            const JsonValue& rec = kv.second;
            if (get_str(rec, "route", "failed") == route) {
                names.push_back(get_str(rec, "tu", "?"));
            }
        }
        std::sort(names.begin(), names.end());
        return names;
    };
    auto fb_tus = collect_tus("msvc_fallback");
    if (!fb_tus.empty()) out << "  fallback TUs: " << join_names(fb_tus) << "\n";
    auto o2_tus = collect_tus("cpu_o2");
    if (!o2_tus.empty()) out << "  CPU-O2 TUs: " << join_names(o2_tus) << "\n";
    auto steal_tus = collect_tus("cpu_steal");
    auto steal_dir_tus = collect_tus("cpu_steal_directir_fallback");
    if (!steal_dir_tus.empty()) {
        steal_tus.insert(steal_tus.end(), steal_dir_tus.begin(), steal_dir_tus.end());
        std::sort(steal_tus.begin(), steal_tus.end());
    }
    if (!steal_tus.empty()) out << "  CPU-steal TUs: " << join_names(steal_tus) << "\n";
    auto cached_tus = collect_tus("cached_obj");
    if (!cached_tus.empty()) out << "  cached TUs: " << join_names(cached_tus) << "\n";
    std::vector<std::string> failed_tus;
    for (const auto& kv : records) {
        const JsonValue& rec = kv.second;
        if (get_str(rec, "route", "failed") == "failed") {
            failed_tus.push_back(get_str(rec, "tu", "?") + " (" +
                                 get_str(rec, "reason", "unknown") + ")");
        }
    }
    std::sort(failed_tus.begin(), failed_tus.end());
    if (!failed_tus.empty()) out << "  failed TUs: " << join_names(failed_tus) << "\n";
    if (verbose) {
        std::vector<std::pair<std::string, const JsonValue*>> ordered;
        for (const auto& kv : records) {
            const JsonValue& rec = kv.second;
            ordered.emplace_back(get_str(rec, "tu", ""), &rec);
        }
        std::sort(ordered.begin(), ordered.end(),
                  [](const auto& a, const auto& b) { return a.first < b.first; });
        for (const auto& entry : ordered) {
            const JsonValue& rec = *entry.second;
            std::string route = get_str(rec, "route", "?");
            std::string tu = get_str(rec, "tu", "?");
            std::string reason_suffix;
            const JsonValue* reason = rec.get("reason");
            if (reason && json_truthy(*reason)) {
                reason_suffix = " reason=" + json_to_display_string(*reason);
            }
            auto read_seconds = [&](const char* name) {
                const JsonValue* seconds = rec.get("seconds");
                if (!seconds || !seconds->is_object()) return 0.0;
                const JsonValue* v = seconds->get(name);
                if (!v) return 0.0;
                bool ok = false;
                double d = json_to_double(*v, ok);
                return ok ? d : 0.0;
            };
            char line[2048];
            std::snprintf(line, sizeof(line), "  [%s] %s%s total=%.2fs gpu=%.2fs cpu=%.2fs",
                          route.c_str(), tu.c_str(), reason_suffix.c_str(), read_seconds("total"),
                          read_seconds("gpu"), read_seconds("cl"));
            out << line << "\n";
        }
    }
    return 0;
}

}  // namespace drv
