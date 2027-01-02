#pragma once

#include <string>
#include <vector>

namespace drv {

// Escape one path for a Ninja depfile (deps = gcc parser rules). Preserves
// Windows backslashes, escapes spaces, '#', '$', and non-trailing colons
// (such as drive letters), and handles backslash runs before those characters.
std::string depfile_escape_path(const std::string& path);

// Format "<escaped_obj>: <escaped_src> <escaped_deps...>\n". Dependencies equal
// to the source or repeated (case-insensitive, slash-normalized) are omitted.
std::string format_depfile(const std::string& obj, const std::string& source,
                           const std::vector<std::string>& deps);

// Write a depfile, creating parent directories if needed.
bool write_depfile(const std::string& path, const std::string& obj,
                   const std::string& source, const std::vector<std::string>& deps);

// Collect include dependencies from a cl /P #line file and/or /showIncludes log.
// Paths are resolved to absolute paths, deduplicated, and exclude the source.
std::vector<std::string> collect_dep_paths(const std::string& pre_path,
                                           const std::string& source,
                                           const std::string& include_log,
                                           const std::vector<std::string>& flags);

}  // namespace drv
