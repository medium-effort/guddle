#include "depfile.h"

#include <map>
#include <optional>

#include "util.h"

namespace drv {

std::string depfile_escape_path(const std::string& path) {
    std::string out;
    out.reserve(path.size() + 16);
    size_t i = 0;
    while (i < path.size()) {
        char c = path[i];
        if (c == '\\') {
            size_t start = i;
            while (i < path.size() && path[i] == '\\') ++i;
            size_t n = i - start;
            char next = i < path.size() ? path[i] : '\0';
            if (next == ' ') {
                out.append(2 * n + 1, '\\');
                out.push_back(' ');
                ++i;
            } else if (next == '#' || next == ':') {
                out.append(n + 1, '\\');
                out.push_back(next);
                ++i;
            } else if (next == '$') {
                out.append(n, '\\');
                out += "$$";
                ++i;
            } else {
                out.append(n, '\\');
            }
            continue;
        }
        if (c == ' ') {
            out += "\\ ";
        } else if (c == '#') {
            out += "\\#";
        } else if (c == '$') {
            out += "$$";
        } else if (c == ':') {
            if (i + 1 < path.size()) out += "\\:";
            else out.push_back(':');
        } else {
            out.push_back(c);
        }
        ++i;
    }
    return out;
}

std::string format_depfile(const std::string& obj, const std::string& source,
                           const std::vector<std::string>& deps) {
    std::string out = depfile_escape_path(obj);
    out += ": ";
    out += depfile_escape_path(source);
    std::map<std::string, bool> seen;
    seen[normcase_path(source)] = true;
    for (const std::string& dep : deps) {
        if (dep.empty()) continue;
        std::string key = normcase_path(dep);
        if (seen.find(key) != seen.end()) continue;
        seen[key] = true;
        out.push_back(' ');
        out += depfile_escape_path(dep);
    }
    out.push_back('\n');
    return out;
}

bool write_depfile(const std::string& path, const std::string& obj,
                   const std::string& source, const std::vector<std::string>& deps) {
    if (path.empty()) return false;
    std::string parent = dirname(path);
    if (!parent.empty() && !create_dirs(parent)) return false;
    return write_file_bytes(path, format_depfile(obj, source, deps));
}

namespace {

std::vector<std::string> include_dirs_from_flags(const std::vector<std::string>& flags) {
    std::vector<std::string> dirs;
    size_t i = 0;
    while (i < flags.size()) {
        const std::string& flag = flags[i];
        if ((flag == "/I" || flag == "-I") && i + 1 < flags.size()) {
            dirs.push_back(flags[i + 1]);
            i += 2;
            continue;
        }
        if (flag.size() > 2) {
            std::string head = lower_ascii(flag.substr(0, 2));
            if (head == "/i" || head == "-i") dirs.push_back(flag.substr(2));
        }
        i += 1;
    }
    return dirs;
}

std::optional<std::string> resolve_dep_path(const std::string& raw_path,
                                            const std::string& source,
                                            const std::vector<std::string>& include_dirs,
                                            const std::string& cwd) {
    if (raw_path.empty()) return std::nullopt;
    std::string clean = replace_all(raw_path, "\\\\", "\\");
    std::vector<std::string> candidates;
    if (is_abs_path(clean)) candidates.push_back(clean);
    if (!is_abs_path(clean)) {
        candidates.push_back(join_path(cwd, clean));
        for (const std::string& inc : include_dirs) candidates.push_back(join_path(inc, clean));
        candidates.push_back(join_path(dirname(absolute_path(source)), clean));
    }
    std::string source_abs = normcase_path(absolute_path(source));
    for (const std::string& candidate : candidates) {
        std::string abs_path = absolute_path(candidate);
        if (normcase_path(abs_path) == source_abs) continue;
        if (file_exists(abs_path)) return abs_path;
    }
    return std::nullopt;
}

void add_dep_path(std::map<std::string, std::string>& deps, const std::string& raw_path,
                  const std::string& source, const std::vector<std::string>& include_dirs,
                  const std::string& cwd) {
    auto resolved = resolve_dep_path(raw_path, source, include_dirs, cwd);
    if (!resolved) return;
    deps[normcase_path(*resolved)] = *resolved;
}

}  // namespace

std::vector<std::string> collect_dep_paths(const std::string& pre_path,
                                           const std::string& source,
                                           const std::string& include_log,
                                           const std::vector<std::string>& flags) {
    std::map<std::string, std::string> deps;
    std::vector<std::string> include_dirs = include_dirs_from_flags(flags);
    std::string cwd = current_dir();
    if (!pre_path.empty()) {
        auto data = read_file_bytes(pre_path);
        if (data) {
            const std::string& text = *data;
            size_t start = 0;
            while (start < text.size()) {
                size_t nl = text.find('\n', start);
                size_t end = (nl == std::string::npos) ? text.size() : nl + 1;
                std::string raw = text.substr(start, end - start);
                start = end;
                if (!(starts_with(raw, "#line ") || starts_with(raw, "# "))) continue;
                size_t q1 = raw.find('"');
                size_t q2 = raw.rfind('"');
                if (q1 == std::string::npos || q2 == std::string::npos || q2 <= q1) continue;
                add_dep_path(deps, raw.substr(q1 + 1, q2 - q1 - 1), source, include_dirs, cwd);
            }
        }
    }
    for (const std::string& raw_line : split_lines(include_log)) {
        std::string low = lower_ascii(raw_line);
        size_t pos = low.find("including file:");
        if (pos == std::string::npos) continue;
        std::string raw_path =
            trim_copy(raw_line.substr(pos + std::string("including file:").size()));
        add_dep_path(deps, raw_path, source, include_dirs, cwd);
    }
    std::vector<std::string> out;
    out.reserve(deps.size());
    for (const auto& kv : deps) out.push_back(kv.second);
    return out;
}

}  // namespace drv
