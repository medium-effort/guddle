#include "pch.h"

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <algorithm>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <map>
#include <set>

#include "process.h"
#include "util.h"

namespace drv {

static bool is_inert_ws(unsigned char c) {
    return c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\f' || c == '\v';
}

static bool is_name_char(unsigned char c) {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
           c == '_';
}

static uint32_t read_le32(const std::string& s, size_t off) {
    return static_cast<uint32_t>(static_cast<unsigned char>(s[off])) |
           (static_cast<uint32_t>(static_cast<unsigned char>(s[off + 1])) << 8) |
           (static_cast<uint32_t>(static_cast<unsigned char>(s[off + 2])) << 16) |
           (static_cast<uint32_t>(static_cast<unsigned char>(s[off + 3])) << 24);
}

static uint64_t read_le64(const std::string& s, size_t off) {
    uint64_t v = 0;
    for (int i = 7; i >= 0; --i) {
        v = (v << 8) | static_cast<unsigned char>(s[off + static_cast<size_t>(i)]);
    }
    return v;
}

bool pch_cache_file_valid(const std::string& path) {
    long long size = file_size(path);
    if (size < 0) return false;
    auto blob_opt = read_prefix_bytes(path, 168, 0);
    if (!blob_opt) return false;
    const std::string& blob = *blob_opt;
    if (size < 168 || blob.size() < 168) return false;
    if (blob.compare(0, 8, kPchMagic) != 0) return false;
    uint32_t version = read_le32(blob, 8);
    uint32_t endian = read_le32(blob, 12);
    if (version != 1 || endian != 0x01020304u) return false;
    uint64_t payload_size = read_le64(blob, 52);
    uint32_t nseg = read_le32(blob, 164);
    uint64_t payload_at = 168ULL + 12ULL * static_cast<uint64_t>(nseg);
    if (payload_at > static_cast<uint64_t>(size)) return false;
    if (payload_size > UINT64_MAX - payload_at) return false;
    return payload_at + payload_size == static_cast<uint64_t>(size);
}

std::string pch_front_fingerprint(const std::string& front_path) {
    std::string magic(kPchMagic, 8);
    std::ifstream f(upath(front_path), std::ios::binary);
    if (!f) {
        std::string fallback = absolute_path(front_path);
        return sha256_hex(magic + fallback);
    }
    // Stream the executable into SHA-256 without loading it whole.
    std::string content;
    std::vector<char> buf(1 << 16);
    while (f) {
        f.read(buf.data(), static_cast<std::streamsize>(buf.size()));
        std::streamsize got = f.gcount();
        if (got > 0) content.append(buf.data(), static_cast<size_t>(got));
    }
    if (!f.eof() && f.fail()) {
        std::string fallback = absolute_path(front_path);
        return sha256_hex(magic + fallback);
    }
    return sha256_hex(magic + content);
}

static std::string utf8_replace(const std::string& raw) {
    std::string out;
    size_t i = 0;
    size_t n = raw.size();
    while (i < n) {
        unsigned char c = static_cast<unsigned char>(raw[i]);
        if (c < 0x80) {
            out.push_back(static_cast<char>(c));
            ++i;
            continue;
        }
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
                unsigned char cc = static_cast<unsigned char>(raw[i + k]);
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
        if (ok) {
            out.append(raw, i, need);
            i += need;
        } else {
            out.append("\xEF\xBF\xBD");
            ++i;
        }
    }
    return out;
}

static std::vector<std::string> split_lines_keepends(const std::string& data) {
    std::vector<std::string> lines;
    size_t i = 0;
    size_t n = data.size();
    while (i < n) {
        size_t start = i;
        while (i < n && data[i] != '\n' && data[i] != '\r') ++i;
        if (i < n) {
            if (data[i] == '\r' && i + 1 < n && data[i + 1] == '\n') i += 2;
            else i += 1;
        }
        lines.push_back(data.substr(start, i - start));
    }
    return lines;
}

std::vector<PchMarker> pch_marker_offsets(const std::string& path) {
    std::vector<PchMarker> result;
    auto data_opt = read_file_bytes(path);
    if (!data_opt) return result;
    const std::string& data = *data_opt;
    uint64_t cur = 0;
    for (const std::string& raw_line : split_lines_keepends(data)) {
        if (starts_with(raw_line, "#line ")) {
            size_t q1 = raw_line.find('"');
            size_t q2 = raw_line.rfind('"');
            if (q1 != std::string::npos && q2 != std::string::npos && q2 > q1) {
                PchMarker marker;
                marker.offset = cur;
                marker.path = utf8_replace(raw_line.substr(q1 + 1, q2 - q1 - 1));
                result.push_back(marker);
            }
        }
        cur += raw_line.size();
    }
    return result;
}

std::pair<std::optional<std::string>, std::vector<uint64_t>> pch_common_anchor_from_markers(
    const std::vector<std::vector<PchMarker>>& marker_lists) {
    std::vector<uint64_t> zeros(marker_lists.size(), 0);
    if (marker_lists.empty()) return {std::nullopt, zeros};
    for (const auto& ml : marker_lists) {
        if (ml.empty()) return {std::nullopt, zeros};
    }
    std::set<std::string> common;
    for (const auto& m : marker_lists[0]) common.insert(m.path);
    for (size_t i = 1; i < marker_lists.size(); ++i) {
        std::set<std::string> present;
        for (const auto& m : marker_lists[i]) present.insert(m.path);
        for (auto it = common.begin(); it != common.end();) {
            if (present.find(*it) == present.end()) {
                it = common.erase(it);
            } else {
                ++it;
            }
        }
    }
    if (common.empty()) return {std::nullopt, zeros};
    std::optional<std::string> best_anchor;
    bool have_best = false;
    uint64_t best_max_offset = 0;
    std::vector<uint64_t> best_offsets;
    for (const std::string& anchor : common) {
        std::vector<uint64_t> offsets;
        bool ok = true;
        for (const auto& ml : marker_lists) {
            bool found = false;
            for (const auto& m : ml) {
                if (m.path == anchor) {
                    offsets.push_back(m.offset);
                    found = true;
                    break;
                }
            }
            if (!found) {
                ok = false;
                break;
            }
        }
        if (!ok) continue;
        uint64_t max_offset = 0;
        for (uint64_t off : offsets) max_offset = std::max(max_offset, off);
        if (!have_best || max_offset < best_max_offset) {
            have_best = true;
            best_max_offset = max_offset;
            best_anchor = anchor;
            best_offsets = offsets;
        }
    }
    if (!have_best) return {std::nullopt, zeros};
    return {best_anchor, best_offsets};
}

uint64_t longest_common_prefix_len(const std::vector<std::string>& paths,
                                   const std::vector<uint64_t>& skips) {
    std::vector<std::ifstream> handles;
    handles.reserve(paths.size());
    for (const std::string& p : paths) {
        handles.emplace_back(upath(p), std::ios::binary);
        if (!handles.back()) return 0;
    }
    for (size_t i = 0; i < handles.size(); ++i) {
        if (i < skips.size() && skips[i]) {
            handles[i].seekg(static_cast<std::streamoff>(skips[i]), std::ios::beg);
        }
    }
    uint64_t total = 0;
    size_t chunk = 1u << 16;
    while (!handles.empty()) {
        std::vector<std::string> blocks;
        blocks.reserve(handles.size());
        bool any_empty = false;
        for (auto& f : handles) {
            std::string block(chunk, '\0');
            f.read(&block[0], static_cast<std::streamsize>(chunk));
            std::streamsize got = f.gcount();
            if (got <= 0) {
                any_empty = true;
                break;
            }
            block.resize(static_cast<size_t>(got));
            blocks.push_back(std::move(block));
        }
        if (any_empty) break;
        const std::string& base = blocks[0];
        size_t diff = base.size();
        for (size_t k = 1; k < blocks.size(); ++k) {
            const std::string& b = blocks[k];
            if (b != base) {
                size_t n = std::min(std::min(base.size(), b.size()), diff);
                size_t j = 0;
                while (j < n && base[j] == b[j]) ++j;
                if (j < diff) diff = j;
            }
        }
        total += diff;
        if (diff < base.size()) break;
        if (chunk < (1u << 20)) chunk *= 2;
    }
    return total;
}

bool pch_leading_is_inert_bytes(const std::string& data) {
    size_t i = 0;
    size_t n = data.size();
    auto find_from = [&](const char* needle, size_t start) -> size_t {
        return data.find(needle, start);
    };
    while (i < n) {
        unsigned char c = static_cast<unsigned char>(data[i]);
        if (is_inert_ws(c)) {
            ++i;
            continue;
        }
        if (i + 1 < n && data[i] == '/' && data[i + 1] == '/') {
            size_t e = data.find('\n', i);
            i = (e == std::string::npos) ? n : e + 1;
            continue;
        }
        if (i + 1 < n && data[i] == '/' && data[i + 1] == '*') {
            size_t e = find_from("*/", i + 2);
            if (e == std::string::npos) return false;
            i = e + 2;
            continue;
        }
        if (c == '#') {
            size_t e = data.find('\n', i);
            size_t end = (e == std::string::npos) ? n : e;
            std::string line = data.substr(i + 1, end - (i + 1));
            // lstrip(b" \t")
            size_t a = 0;
            while (a < line.size() && (line[a] == ' ' || line[a] == '\t')) ++a;
            line = line.substr(a);
            if (starts_with(line, "pragma")) {
                std::string rest = line.substr(6);
                if (rest.empty() || !is_name_char(static_cast<unsigned char>(rest[0]))) {
                    size_t r = 0;
                    while (r < rest.size() && (rest[r] == ' ' || rest[r] == '\t')) ++r;
                    rest = rest.substr(r);
                    if (starts_with(rest, "pack") &&
                        (rest.size() == 4 || !is_name_char(static_cast<unsigned char>(rest[4])))) {
                        return false;
                    }
                }
            }
            i = (e == std::string::npos) ? n : e + 1;
            continue;
        }
        return false;
    }
    return true;
}

bool pch_prelude_is_inert(const std::string& path, uint64_t limit) {
    if (limit == 0) return true;
    auto data = read_prefix_bytes(path, limit, 0);
    return data.has_value() && pch_leading_is_inert_bytes(*data);
}

std::string pch_prefix_skip_reason(const std::string& prefix) {
    if (prefix.empty()) return "empty prefix";
    if (prefix.size() < 8) return "prefix shorter than 8 bytes";
    if (prefix.back() != '\n') return "prefix does not end at a complete line";
    size_t nonws = 0;
    for (char ch : prefix) {
        if (!is_inert_ws(static_cast<unsigned char>(ch))) ++nonws;
    }
    if (nonws < 8) return "prefix has too few non-whitespace bytes";
    for (const std::string& raw_line : split_lines(prefix)) {
        std::string line = trim_copy(raw_line);
        if (line.empty() || line[0] == '#' || starts_with(line, "//") ||
            starts_with(line, "/*") || line[0] == '*') {
            continue;
        }
        return "";
    }
    return "prefix has no declaration-like lines";
}

bool pch_prefix_is_meaningful(const std::string& prefix) {
    return pch_prefix_skip_reason(prefix).empty();
}

std::vector<PchPlan> pch_plan_groups(
    const std::vector<std::string>& files,
    const std::optional<std::vector<std::vector<PchMarker>>>& marker_lists_opt) {
    if (files.size() < 2) return {};
    std::vector<std::vector<PchMarker>> marker_lists;
    if (marker_lists_opt.has_value()) {
        marker_lists = *marker_lists_opt;
    } else {
        marker_lists.reserve(files.size());
        for (const std::string& p : files) marker_lists.push_back(pch_marker_offsets(p));
    }
    // anchor path -> (file index -> offset)
    std::map<std::string, std::map<size_t, uint64_t>> anchor_offsets;
    for (size_t idx = 0; idx < marker_lists.size(); ++idx) {
        std::set<std::string> seen;
        const auto& ml = marker_lists[idx];
        size_t limit = std::min(ml.size(), kPchMarkerScan);
        for (size_t k = 0; k < limit; ++k) {
            const auto& m = ml[k];
            if (seen.find(m.path) != seen.end()) continue;
            seen.insert(m.path);
            anchor_offsets[m.path][idx] = m.offset;
        }
    }
    std::vector<std::string> paths;
    for (const auto& kv : anchor_offsets) {
        if (kv.second.size() >= 2) paths.push_back(kv.first);
    }
    auto min_offset = [&](const std::string& p) {
        uint64_t best = UINT64_MAX;
        for (const auto& kv : anchor_offsets[p]) best = std::min(best, kv.second);
        return best;
    };
    std::vector<std::string> by_count = paths;
    std::sort(by_count.begin(), by_count.end(), [&](const std::string& a, const std::string& b) {
        size_t ca = anchor_offsets[a].size();
        size_t cb = anchor_offsets[b].size();
        if (ca != cb) return ca > cb;
        uint64_t oa = min_offset(a);
        uint64_t ob = min_offset(b);
        if (oa != ob) return oa < ob;
        return a < b;
    });
    if (by_count.size() > kPchCandidateLimit) by_count.resize(kPchCandidateLimit);
    std::vector<std::string> by_offset = paths;
    std::sort(by_offset.begin(), by_offset.end(), [&](const std::string& a, const std::string& b) {
        uint64_t oa = min_offset(a);
        uint64_t ob = min_offset(b);
        if (oa != ob) return oa < ob;
        size_t ca = anchor_offsets[a].size();
        size_t cb = anchor_offsets[b].size();
        if (ca != cb) return ca > cb;
        return a < b;
    });
    if (by_offset.size() > kPchCandidateLimit) by_offset.resize(kPchCandidateLimit);
    std::vector<std::optional<std::string>> ordered;
    auto add_ordered = [&](const std::optional<std::string>& anchor) {
        for (const auto& existing : ordered) {
            if (existing == anchor) return;
        }
        ordered.push_back(anchor);
    };
    for (const auto& p : by_count) add_ordered(p);
    for (const auto& p : by_offset) add_ordered(p);
    bool any_empty = false;
    for (const auto& ml : marker_lists) {
        if (ml.empty()) {
            any_empty = true;
            break;
        }
    }
    if (any_empty || ordered.empty()) add_ordered(std::nullopt);

    struct ScoredPlan {
        PchPlan plan;
        uint64_t score = 0;
    };
    std::map<std::string, ScoredPlan> best_by_digest;
    std::vector<std::string> digest_order;
    for (const auto& anchor_opt : ordered) {
        std::vector<size_t> idxs;
        std::vector<uint64_t> offsets;
        if (!anchor_opt.has_value()) {
            for (size_t i = 0; i < files.size(); ++i) {
                idxs.push_back(i);
                offsets.push_back(0);
            }
        } else {
            const auto& offsets_by_idx = anchor_offsets[*anchor_opt];
            for (const auto& kv : offsets_by_idx) {
                idxs.push_back(kv.first);
                offsets.push_back(kv.second);
            }
        }
        std::vector<std::string> group_paths;
        for (size_t i : idxs) group_paths.push_back(files[i]);
        uint64_t common = longest_common_prefix_len(group_paths, offsets);
        if (common == 0) continue;
        auto data = read_prefix_bytes(group_paths[0], common, offsets[0]);
        if (!data || data->empty()) continue;
        size_t cut = data->rfind('\n');
        cut = (cut == std::string::npos) ? 0 : cut + 1;
        if (cut == 0) continue;
        std::string prefix = data->substr(0, cut);
        if (!pch_prefix_skip_reason(prefix).empty()) continue;
        std::string digest = sha256_raw(prefix);
        ScoredPlan sp;
        sp.plan.anchor = anchor_opt;
        sp.plan.idxs = idxs;
        sp.plan.offsets = offsets;
        sp.plan.prefix = prefix;
        sp.plan.common = common;
        sp.score = static_cast<uint64_t>(prefix.size()) * static_cast<uint64_t>(idxs.size());
        auto it = best_by_digest.find(digest);
        if (it == best_by_digest.end()) {
            best_by_digest[digest] = sp;
            digest_order.push_back(digest);
        } else if (sp.score > it->second.score) {
            it->second = sp;
        }
    }
    std::vector<ScoredPlan> lists;
    for (const std::string& digest : digest_order) lists.push_back(best_by_digest[digest]);
    std::stable_sort(lists.begin(), lists.end(), [](const ScoredPlan& a, const ScoredPlan& b) {
        const PchPlan& pa = a.plan;
        const PchPlan& pb = b.plan;
        if (pa.prefix.size() != pb.prefix.size()) return pa.prefix.size() > pb.prefix.size();
        if (a.score != b.score) return a.score > b.score;
        if (pa.idxs.size() != pb.idxs.size()) return pa.idxs.size() < pb.idxs.size();
        std::string aa = pa.anchor.value_or("");
        std::string ab = pb.anchor.value_or("");
        return aa < ab;
    });
    std::vector<PchPlan> out;
    out.reserve(lists.size());
    for (const auto& sp : lists) out.push_back(sp.plan);
    return out;
}

std::string pch_cache_digest(const std::string& prefix_bytes,
                             const std::string& front_fingerprint_hex) {
    std::string key(kPchMagic, 8);
    key += sha256_raw(prefix_bytes);
    key += front_fingerprint_hex;
    return sha256_hex(key);
}

std::string pch_cache_path(const Options& opts, const std::string& digest) {
    std::string base = opts.work_dir.has_value() ? *opts.work_dir : temp_dir();
    std::string dir = join_path(base, "gpu2exe_pch_cache");
    return join_path(dir, "pch_" + digest.substr(0, 32) + ".pch");
}

PchBuildOutcome CachedPchEmitter::emit(const std::string& prefix_bytes,
                                       const std::string& front_path, const Options& opts,
                                       const std::string& tmp_root, bool verbose, PchMeta& meta) {
    PchBuildOutcome outcome;
    std::string skip_reason = pch_prefix_skip_reason(prefix_bytes);
    if (!skip_reason.empty()) {
        if (verbose) {
            std::fprintf(stderr, "gpu2exe-driver: PCH skipped: %s (%d bytes prefix)\n",
                         skip_reason.c_str(), static_cast<int>(prefix_bytes.size()));
        }
        return outcome;
    }
    std::string front_fp = pch_front_fingerprint(front_path);
    std::string digest = pch_cache_digest(prefix_bytes, front_fp);
    std::string base_dir = opts.work_dir.has_value() ? *opts.work_dir : temp_dir();
    std::string cache_dir = join_path(base_dir, "gpu2exe_pch_cache");
    if (!create_dirs(cache_dir)) {
        if (verbose) {
            std::fprintf(stderr,
                         "gpu2exe-driver: PCH skipped: cannot create cache directory (%d bytes prefix)\n",
                         static_cast<int>(prefix_bytes.size()));
        }
        return outcome;
    }
    std::string cache_path = join_path(cache_dir, "pch_" + digest.substr(0, 32) + ".pch");
    if (pch_cache_file_valid(cache_path)) {
        meta.cache_hit = true;
        meta.digest = digest;
        if (verbose) {
            std::fprintf(stderr, "gpu2exe-driver: PCH cache hit %s (%d bytes prefix)\n",
                         cache_path.c_str(), static_cast<int>(prefix_bytes.size()));
        }
        outcome.ok = true;
        outcome.path = cache_path;
        return outcome;
    }
    if (front_path.empty()) {
        if (verbose) {
            std::fprintf(stderr,
                         "gpu2exe-driver: PCH skipped: frontend path unavailable (%d bytes prefix)\n",
                         static_cast<int>(prefix_bytes.size()));
        }
        return outcome;
    }
    if (!create_dirs(tmp_root)) {
        if (verbose) {
            std::fprintf(stderr,
                         "gpu2exe-driver: PCH skipped: cannot create temporary directory (%d bytes prefix)\n",
                         static_cast<int>(prefix_bytes.size()));
        }
        return outcome;
    }
    std::string prefix_path = join_path(tmp_root, "prefix_" + digest.substr(0, 16) + ".i");
    std::string tmp_pch =
        join_path(tmp_root, "pch_" + digest.substr(0, 16) + ".tmp." +
                                std::to_string(static_cast<unsigned long>(GetCurrentProcessId())));
    RunResult result;
    bool have_result = false;
    try {
        if (write_file_bytes(prefix_path, prefix_bytes)) {
            std::vector<std::string> cmd = tool_command(front_path);
            cmd.push_back("--cpu");
            cmd.push_back("--emit-pch");
            cmd.push_back(tmp_pch);
            cmd.push_back(prefix_path);
            result = run_tool(cmd, *opts.front_timeout);
            have_result = true;
            bool good = file_exists(tmp_pch) && file_size(tmp_pch) >= 8;
            if (good) {
                auto magic = read_prefix_bytes(tmp_pch, 8, 0);
                good = magic && magic->size() == 8 && magic->compare(0, 8, kPchMagic) == 0;
            }
            if (result.rc == 0 && !result.timed_out && good) {
                std::wstring wtmp = wide_from_utf8(tmp_pch);
                std::wstring wdst = wide_from_utf8(cache_path);
                if (MoveFileExW(wtmp.c_str(), wdst.c_str(), MOVEFILE_REPLACE_EXISTING)) {
                    meta.cache_hit = false;
                    meta.digest = digest;
                    if (verbose) {
                        std::fprintf(stderr, "gpu2exe-driver: PCH built %s (%d bytes prefix)\n",
                                     cache_path.c_str(), static_cast<int>(prefix_bytes.size()));
                    }
                    outcome.ok = true;
                    outcome.path = cache_path;
                }
            }
        }
    } catch (...) {
    }
    remove_file(tmp_pch);
    remove_file(prefix_path);
    if (outcome.ok) return outcome;
    if (verbose) {
        std::string detail;
        if (have_result) {
            detail = " rc=" + std::to_string(result.rc);
            if (result.timed_out) detail += " timeout";
            std::vector<std::string> log_lines;
            for (const std::string& raw : split_lines(result.log)) {
                std::string line = trim_copy(raw);
                if (!line.empty()) log_lines.push_back(line);
            }
            if (!log_lines.empty()) {
                std::string last = log_lines.back();
                if (last.size() > 200) last.resize(200);
                detail += ": " + last;
            }
        }
        std::fprintf(stderr,
                     "gpu2exe-driver: PCH emit failed%s; using normal frontend path (%d bytes prefix)\n",
                     detail.c_str(), static_cast<int>(prefix_bytes.size()));
    }
    return outcome;
}

}  // namespace drv
