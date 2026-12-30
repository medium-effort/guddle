#include "host_info.hpp"
#include "host_link.hpp"
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <cuda_runtime_api.h>
#include <cstdio>
#include <filesystem>
#include <string>

#pragma comment(lib, "advapi32.lib")

namespace host_info {
namespace {

// The driver's own libraries are loaded by hand, so that this also works on a computer without an NVIDIA driver.
HMODULE driver_library(const char* name) { return LoadLibraryExA(name, nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32); }

template <class F> F* function(HMODULE lib, const char* name) { return lib ? (F*)GetProcAddress(lib, name) : nullptr; }

std::string dotted(int major, int minor) { return std::to_string(major) + "." + std::to_string(minor); }

std::string gigabytes(unsigned long long bytes) {
    char s[32];
    snprintf(s, sizeof(s), "%.0f GB", (double)bytes / (1ull << 30));
    return s;
}

std::string registry(const char* key, const char* value) {
    char s[256] = "";
    DWORD size = sizeof(s);
    if (RegGetValueA(HKEY_LOCAL_MACHINE, key, value, RRF_RT_REG_SZ, nullptr, s, &size) != ERROR_SUCCESS) return "unknown";
    std::string r = s;
    while (!r.empty() && r.back() == ' ') r.pop_back();
    return r;
}

void line(const char* name, const std::string& text) { printf("%-15s %s\n", name, text.c_str()); }

// The cards in CUDA's order: gpu2exe uses the first one.
void print_cards() {
    const HMODULE cuda = driver_library("nvcuda.dll");
    const auto init = function<int(unsigned)>(cuda, "cuInit");
    const auto count = function<int(int*)>(cuda, "cuDeviceGetCount");
    const auto get = function<int(int*, int)>(cuda, "cuDeviceGet");
    const auto name = function<int(char*, int, int)>(cuda, "cuDeviceGetName");
    const auto memory = function<int(size_t*, int)>(cuda, "cuDeviceTotalMem_v2");
    const auto attribute = function<int(int*, int, int)>(cuda, "cuDeviceGetAttribute");
    if (!init || !count || !get || !name || !memory || !attribute) return line("Graphics card", "no NVIDIA driver found");
    int n = 0, error = init(0);
    if (!error) error = count(&n);
    if (error || n == 0) {
        return line("Graphics card", error == 0 || error == 100 ? "no NVIDIA card that CUDA can use"
                                                                : "CUDA does not start, error " + std::to_string(error));
    }
    for (int i = 0; i < n; i++) {
        int card = 0, major = 0, minor = 0;
        size_t bytes = 0;
        char s[256] = "unknown";
        if (get(&card, i)) continue;
        name(s, sizeof(s), card);
        memory(&bytes, card);
        attribute(&major, 75, card); // CU_DEVICE_ATTRIBUTE_COMPUTE_CAPABILITY_MAJOR
        attribute(&minor, 76, card); // and _MINOR
        line("Graphics card", s + (", " + gigabytes(bytes)) + ", sm_" + std::to_string(major) + std::to_string(minor) +
                                  (i ? " (not used)" : ""));
    }
}

void print_driver() {
    const HMODULE nvml = driver_library("nvml.dll");
    const auto init = function<int()>(nvml, "nvmlInit_v2");
    const auto get = function<int(char*, unsigned)>(nvml, "nvmlSystemGetDriverVersion");
    const auto shutdown = function<int()>(nvml, "nvmlShutdown");
    char s[96] = "";
    if (init && get && shutdown && init() == 0) {
        if (get(s, sizeof(s)) != 0) s[0] = 0;
        shutdown();
    }
    std::string text = s[0] ? s : "unknown";
    int v = 0;
    const auto cuda = function<int(int*)>(driver_library("nvcuda.dll"), "cuDriverGetVersion");
    if (cuda && cuda(&v) == 0) text += ", for CUDA up to " + dotted(v / 1000, v % 1000 / 10);
    line("Driver", text);
}

void print_visual_studio() {
    const host_link::Toolchain tc = host_link::find_toolchain();
    if (!tc.error.empty()) return line("Visual Studio", tc.error);
    // Only the version numbers: ...\MSVC\<version>\bin\Hostx64\x64\link.exe and ...\Lib\<version>\ucrt\x64
    std::filesystem::path tools = tc.linker, sdk = tc.lib_dirs.at(1);
    for (int i = 0; i < 4; i++) tools = tools.parent_path();
    for (int i = 0; i < 2; i++) sdk = sdk.parent_path();
    line("Visual Studio", "C++ tools " + tools.filename().string() + ", Windows SDK " + sdk.filename().string());
}

void print_windows() {
    const char* key = "SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion";
    // The registry still calls Windows 11 "Windows 10"; the build number tells them apart.
    const std::string build = registry(key, "CurrentBuildNumber");
    const std::string server = registry(key, "InstallationType") == "Server" ? "Server, " : atoi(build.c_str()) >= 22000 ? "11, " : "10, ";
    line("Windows", server + registry(key, "DisplayVersion") + ", build " + build);
}

void print_processor() {
    MEMORYSTATUSEX m{};
    m.dwLength = sizeof(m);
    GlobalMemoryStatusEx(&m);
    line("Processor", registry("HARDWARE\\DESCRIPTION\\System\\CentralProcessor\\0", "ProcessorNameString") + ", " +
                          std::to_string(GetActiveProcessorCount(ALL_PROCESSOR_GROUPS)) + " threads, " +
                          (IsProcessorFeaturePresent(40 /* PF_AVX2_INSTRUCTIONS_AVAILABLE */) ? "AVX2" : "no AVX2") +
                          ", " + gigabytes(m.ullTotalPhys) + " memory");
}

// The generations of cards this program was built for, such as sm_75/sm_86. The build script sets it, because CUDA's own
// __CUDA_ARCH_LIST__ leaves out sm_120 when that is made from the general code for sm_86.
#ifndef GPU2EXE_BUILT_FOR
#define GPU2EXE_BUILT_FOR unknown cards
#endif
#define TEXT_OF(x) #x
#define VALUE_OF(x) TEXT_OF(x)

} // namespace

int print(const char* version) {
    line("gpu2exe", std::string(version) + ", built with CUDA " + dotted(CUDART_VERSION / 1000, CUDART_VERSION % 1000 / 10) +
                        " for " VALUE_OF(GPU2EXE_BUILT_FOR));
    print_cards();
    print_driver();
    print_visual_studio();
    print_windows();
    print_processor();
    return 0;
}

}
