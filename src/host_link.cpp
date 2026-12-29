#include "host_link.hpp"
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>

#pragma comment(lib, "advapi32.lib")

namespace fs = std::filesystem;

namespace host_link {
namespace {

std::string env(const char* name) {
    const char* v = getenv(name);
    return v ? v : "";
}

std::string first_line(const std::string& s) { return s.substr(0, s.find_first_of("\r\n")); }

// Runs a program without a console window. Fills `out` with its standard output, or lets it
// write to ours if `out` is null. Returns its exit code, or -1 if it could not be started.
int run(const std::string& exe, const std::string& args, std::string* out) {
    HANDLE rd = nullptr, wr = nullptr;
    SECURITY_ATTRIBUTES sa{sizeof(sa), nullptr, TRUE};
    if (out && (!CreatePipe(&rd, &wr, &sa, 0) || !SetHandleInformation(rd, HANDLE_FLAG_INHERIT, 0))) return -1;
    STARTUPINFOA si{};
    si.cb = sizeof(si);
    si.dwFlags = STARTF_USESTDHANDLES;
    si.hStdInput = GetStdHandle(STD_INPUT_HANDLE);
    si.hStdOutput = out ? wr : GetStdHandle(STD_OUTPUT_HANDLE);
    si.hStdError = GetStdHandle(STD_ERROR_HANDLE);
    PROCESS_INFORMATION pi{};
    std::string cmd = "\"" + exe + "\" " + args;
    const BOOL ok = CreateProcessA(exe.c_str(), cmd.data(), nullptr, nullptr, TRUE, 0, nullptr, nullptr, &si, &pi);
    if (wr) CloseHandle(wr);
    if (!ok) { if (rd) CloseHandle(rd); return -1; }
    if (out) {
        char buf[4096];
        DWORD n = 0;
        while (ReadFile(rd, buf, sizeof(buf), &n, nullptr) && n > 0) out->append(buf, n);
        CloseHandle(rd);
    }
    WaitForSingleObject(pi.hProcess, INFINITE);
    DWORD code = 1;
    GetExitCodeProcess(pi.hProcess, &code);
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    return (int)code;
}

// Subfolder with the highest version number that contains `must_have`.
fs::path newest_version(const fs::path& dir, const char* must_have) {
    fs::path best;
    std::vector<int> best_v;
    std::error_code ec;
    for (const auto& e : fs::directory_iterator(dir, ec)) {
        std::vector<int> v;
        const std::string name = e.path().filename().string();
        for (size_t i = 0; i < name.size();) {
            v.push_back(atoi(name.c_str() + i));
            const size_t dot = name.find('.', i);
            if (dot == std::string::npos) break;
            i = dot + 1;
        }
        std::error_code ec2;
        if ((best.empty() || v > best_v) && fs::exists(e.path() / must_have, ec2)) { best = e.path(); best_v = v; }
    }
    return best;
}

fs::path find_vc_tools() {
    std::error_code ec;
    const std::string from_env = env("VCToolsInstallDir"); // set in a developer prompt
    if (!from_env.empty() && fs::exists(fs::path(from_env) / "bin/Hostx64/x64/link.exe", ec)) return from_env;

    const fs::path vswhere = fs::path(env("ProgramFiles(x86)")) / "Microsoft Visual Studio/Installer/vswhere.exe";
    if (!fs::exists(vswhere, ec)) return {};
    std::string out;
    run(vswhere.string(), "-latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 "
                          "-property installationPath", &out);
    const std::string vs = first_line(out);
    if (vs.empty()) return {};
    return newest_version(fs::path(vs) / "VC/Tools/MSVC", "bin/Hostx64/x64/link.exe");
}

fs::path find_sdk_libs() {
    char root[MAX_PATH] = "";
    DWORD size = sizeof(root);
    if (RegGetValueA(HKEY_LOCAL_MACHINE, "SOFTWARE\\Microsoft\\Microsoft SDKs\\Windows\\v10.0", "InstallationFolder",
                     RRF_RT_REG_SZ | RRF_SUBKEY_WOW6432KEY, nullptr, root, &size) != ERROR_SUCCESS) return {};
    return newest_version(fs::path(root) / "Lib", "ucrt/x64/libucrt.lib");
}

std::string quoted(std::string s) {
    std::replace(s.begin(), s.end(), '/', '\\');
    return "\"" + s + "\"";
}

bool starts_with(const std::string& s, const char* p) { return s.rfind(p, 0) == 0; }

} // namespace

Toolchain find_toolchain() {
    Toolchain tc;
    const fs::path vc = find_vc_tools();
    if (vc.empty()) {
        tc.error = "Microsoft's linker was not found. Install Visual Studio 2022 or its Build Tools with the "
                   "\"Desktop development with C++\" workload, or use -c to only make object files";
        return tc;
    }
    const fs::path sdk = find_sdk_libs();
    if (sdk.empty()) {
        tc.error = "no Windows SDK was found. Add one in the Visual Studio Installer, or use -c to only make object files";
        return tc;
    }
    tc.linker = (vc / "bin/Hostx64/x64/link.exe").make_preferred().string();
    tc.lib_dirs = {(vc / "lib/x64").string(), (sdk / "ucrt/x64").string(), (sdk / "um/x64").string()};
    return tc;
}

int link(const Toolchain& tc, const Options& opt) {
    if (!tc.error.empty()) { fprintf(stderr, "gpu2exe: error: %s\n", tc.error.c_str()); return 1; }

    std::vector<std::string> user_dirs, user_libs, extra;
    for (const auto& f : opt.flags) {
        if (starts_with(f, "-L")) user_dirs.push_back(f.substr(2));
        else if (starts_with(f, "-l")) user_libs.push_back(f.substr(2));
        else if (f == "-shared") extra.push_back("/DLL");
        else if (f == "-mwindows") extra.push_back("/SUBSYSTEM:WINDOWS");
        else if (f == "-mconsole") extra.push_back("/SUBSYSTEM:CONSOLE");
        else if (starts_with(f, "-Wl,/")) extra.push_back(f.substr(4)); // an option of link.exe itself
        else if (starts_with(f, "-Wl,") || f == "-rdynamic") fprintf(stderr, "gpu2exe: warning: linker option %s is ignored\n", f.c_str());
    }

    std::ofstream rsp(opt.response_file, std::ios::binary);
    rsp << "/NOLOGO /MACHINE:X64 /INCREMENTAL:NO\n/OUT:" << quoted(opt.output) << "\n";
    for (const auto& e : extra) rsp << e << "\n";
    for (const auto& d : user_dirs) rsp << "/LIBPATH:" << quoted(d) << "\n";
    for (const auto& d : tc.lib_dirs) rsp << "/LIBPATH:" << quoted(d) << "\n";
    for (const auto& i : opt.inputs) rsp << quoted(i) << "\n";
    for (const auto& l : user_libs) {
        if (l == "m" || l == "c" || l == "gcc" || l == "mingw32" || l == "msvcrt" || l == "ucrt") continue; // always linked
        std::string name = l + ".lib"; // import libraries of the Windows SDK are found through /LIBPATH
        for (const auto& d : user_dirs) {
            std::error_code ec;
            for (const std::string& n : {l + ".lib", "lib" + l + ".lib", "lib" + l + ".a"})
                if (fs::exists(fs::path(d) / n, ec)) { name = (fs::path(d) / n).string(); break; }
        }
        rsp << quoted(name) << "\n";
    }
    if (!opt.runtime_lib.empty()) rsp << quoted(opt.runtime_lib) << "\n";
    rsp << "libcmt.lib legacy_stdio_definitions.lib oldnames.lib kernel32.lib user32.lib advapi32.lib shell32.lib\n";
    rsp.close();
    if (!rsp) { fprintf(stderr, "gpu2exe: error: cannot write %s\n", opt.response_file.c_str()); return 1; }

    fflush(stdout);
    fflush(stderr);
    const int rc = run(tc.linker, "@" + quoted(opt.response_file), nullptr);
    if (rc == -1) { fprintf(stderr, "gpu2exe: error: cannot start %s\n", tc.linker.c_str()); return 1; }
    return rc == 0 ? 0 : 1; // link.exe has already printed the reason
}

} // namespace host_link
