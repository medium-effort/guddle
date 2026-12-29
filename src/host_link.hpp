#pragma once
#include <string>
#include <vector>

// Turns COFF objects into a Windows program with Microsoft's link.exe.
namespace host_link {

struct Toolchain {
    std::string linker;                 // full path of link.exe
    std::vector<std::string> lib_dirs;  // C runtime, Universal CRT and Windows SDK import libraries
    std::string error;                  // set if something is missing
};

// Finds the newest Visual Studio (or Build Tools) and Windows SDK. Works without a developer prompt.
Toolchain find_toolchain();

struct Options {
    std::vector<std::string> inputs;    // objects and libraries
    std::vector<std::string> flags;     // GCC-style: -l, -L, -shared, -mwindows, -Wl,...
    std::string output;
    std::string runtime_lib;            // gpu2exe's own runtime functions; may be empty
    std::string response_file;          // temporary file for the linker's arguments
};

// Returns the exit code of link.exe, or 1 after printing an error.
int link(const Toolchain& tc, const Options& opt);

}
