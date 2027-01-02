#include "compiler_api.hpp"
#include "host_vfs.hpp"
#include "host_info.hpp"
#include "host_install.hpp"
#include "host_link.hpp"
#include "host_server.hpp"
#include "ir_bundle.hpp"
#include <future>
#include <chrono>
#include <filesystem>
#include <fstream>
#include <unordered_map>
#include <thread>
#include <atomic>
#include <functional>
#include <mutex>
#include <set>
#include <errno.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>

namespace te = drv::tool_env;

static std::string self_exe_path() {
#if defined(_WIN32)
    char* p = nullptr;
    if (_get_pgmptr(&p) == 0 && p && p[0]) return p;
    return std::string();
#else
    char exe[4096];
    ssize_t n = ::readlink("/proc/self/exe", exe, sizeof(exe) - 1);
    if (n <= 0) return std::string();
    exe[n] = '\0';
    return exe;
#endif
}

static std::string runtime_lib_path() {
    std::filesystem::path exe(self_exe_path());
    std::string stem = exe.stem().string();
    if (stem.empty()) stem = te::tool_name();
    return (exe.parent_path() / (stem + "_rt.lib")).string();
}

// Windows and C library headers that come with gpu2exe (see mingw/README.md); searched last.
static std::string bundled_headers(const std::string& builtin_inc) {
    std::error_code ec;
    const std::filesystem::path p = std::filesystem::path(builtin_inc).parent_path() / "mingw" / "include";
    if (!std::filesystem::is_directory(p, ec)) return {};
    std::string s = p.string();
    plat_fwd_slashes(s);
    return s;
}

static std::string resolve_builtin_inc() {
    if (auto env_inc = te::get_env(te::EnvVar::INCLUDE_DIR)) {
        if (!env_inc->empty() && std::filesystem::is_directory(*env_inc)) {
            std::string s = *env_inc;
            plat_fwd_slashes(s);
            return s;
        }
    }
    std::string exe = self_exe_path();
    if (!exe.empty()) {
        std::filesystem::path dir = std::filesystem::path(exe).parent_path();
        std::error_code ec;
        std::string r;
        if (std::filesystem::is_directory(dir / "include", ec)) { // unpacked release
            r = (dir / "include").string();
        } else if (std::filesystem::is_directory(dir / ".." / "include", ec)) { // build folder of the repository
            r = std::filesystem::weakly_canonical(dir / ".." / "include", ec).string();
        }
        if (!r.empty()) {
            plat_fwd_slashes(r);
            return r;
        }
    }
    return "include";
}

struct CliOpts {
    std::vector<std::string> inputs;
    std::vector<std::string> link_inputs;
    std::vector<std::string> link_flags;
    std::vector<std::string> inc_dirs;
    std::vector<std::string> after_inc_dirs; // -idirafter: searched after builtin + system dirs
    std::vector<std::string> defines;
    std::vector<std::string> force_includes;
    std::string out_file;
    std::string out_dir;
    std::string emit_archive;
    std::string from_ir;
    std::string from_ir_list;
    std::string from_ir_status;
    std::string builtin_inc = resolve_builtin_inc();
    GpuArchMode arch = ARCH_D_IR_PIPELINE;
    uint32_t batch_size = 96;
    bool profile = false;
    bool compile_only = false;
    bool nostdinc = false;
    bool is_c11 = false;
    bool show_help = false;
    int server_microbatch_ms = -1; // -1: server env/default; 0: disabled
    uint32_t compile_flags = CF_NONE;
};

static inline std::string fast_stem(const std::string& p) {
    size_t slash = p.find_last_of('/');
    size_t start = (slash == std::string::npos) ? 0 : (slash + 1);
    size_t dot = p.find_last_of('.');
    if (dot != std::string::npos && dot > start) {
        return p.substr(start, dot - start);
    }
    return p.substr(start);
}

static inline void make_obj_names(
    const std::string& src, const std::string& out_dir,
    uint32_t idx, bool has_dup_stem,
    std::string& out_full, std::string& out_rel)
{
    std::string stem = fast_stem(src);
    if (has_dup_stem) {
        char buf[32];
        snprintf(buf, sizeof(buf), "%04u_", idx);
        out_rel = std::string(buf) + stem + ".o";
    } else {
        out_rel = stem + ".o";
    }
    if (!out_dir.empty()) {
        out_full.reserve(out_dir.size() + 1 + out_rel.size());
        out_full = out_dir;
        if (out_full.back() != '/') out_full.push_back('/');
        out_full.append(out_rel);
    } else {
        size_t slash = src.find_last_of('/');
        size_t dot = src.find_last_of('.');
        if (dot != std::string::npos && (slash == std::string::npos || dot > slash)) {
            out_full = src.substr(0, dot) + ".o";
        } else {
            out_full = src + ".o";
        }
    }
}

#if __has_include("build_info.h")
#include "build_info.h"
#endif
#ifndef TOOL_VERSION
#define TOOL_VERSION "0.1.1"
#endif
#ifndef TOOL_BUILD_COMMIT
#define TOOL_BUILD_COMMIT "unknown"
#endif
#ifndef TOOL_BUILD_DIRTY
#define TOOL_BUILD_DIRTY 0
#endif
#ifndef TOOL_BUILD_CUDA
#define TOOL_BUILD_CUDA "unknown"
#endif
#ifndef TOOL_BUILD_MSVC
#define TOOL_BUILD_MSVC "unknown"
#endif
#ifndef TOOL_BUILD_ARCH
#define TOOL_BUILD_ARCH "unknown"
#endif
#ifndef GPU2EXE_VERSION
#define GPU2EXE_VERSION TOOL_VERSION
#endif

static std::string current_build_time() {
    std::string t = self_install::running_exe_build_time();
    return t.empty() ? std::string("unknown") : t;
}

static void print_usage(FILE* fp) {
    fprintf(fp,
        "gpu2exe " GPU2EXE_VERSION ": compiles C on an NVIDIA GPU to native Windows x64 programs\n"
        "\n"
        "Usage: gpu2exe [options] file.c [more.c ...] [file.obj ...] [file.lib ...] [@filelist.txt]\n"
        "\n"
        "  -o <file>              Output file (default: the first source file's name with .exe)\n"
        "  -c                     Only compile to object files, do not link\n"
        "  --outdir <dir>         Only compile, and write the object files into <dir>\n"
        "  --from-ir <bundle>     Compile a direct C++ IrOp bundle (opt-in)\n"
        "  --from-ir-list <file>  Compile a GXIRLIST1 manifest of direct C++ IrOp bundles\n"
        "  --from-ir-status <file> Per-item TSV status output for --from-ir-list\n"
        "  -I<dir>, -isystem <d>  Add a header folder\n"
        "  -idirafter <dir>       Add a header folder that is searched last\n"
        "  -D<name[=value]>       Define a macro\n"
        "  -include <header>      Include a header before the source file\n"
        "  -std=c11               Use C11 (default: C99 with GNU extensions)\n"
        "  -nostdinc              Do not use the headers that come with gpu2exe\n"
        "  -l<lib>, -L<dir>       Link a library; add a library folder\n"
        "  -mwindows              Make a program without a console window\n"
        "  -shared                Make a DLL\n"
        "  -Wl,/<option>          Pass an option to Microsoft's linker\n"
        "  --profile              Show how long each step takes\n"
        "  --server-start         Keep gpu2exe ready in the background, which makes every compile faster\n"
        "  --server-microbatch-ms <n> Coalesce server from-IR clients for n ms (0 off; default 10)\n"
        "  --server-stop          Stop that (also happens after 15 minutes without a compile)\n"
        "  --info                 Show the graphics card, driver, Visual Studio and Windows, to add to a report\n"
        "  --version, -h, --help\n"
        "\n"
        "Optimization and warning options such as -O2 and -Wall are accepted and ignored.\n"
    );
}

static bool has_suffix(const std::string& s, const char* suf) {
    size_t n = strlen(suf);
    return s.size() >= n && s.compare(s.size() - n, n, suf) == 0;
}

static bool parse_cli_opts(int argc, char** argv, CliOpts& opt) {
    for (int i = 1; i < argc; i++) {
        std::string a = argv[i];
        if (a == "-h" || a == "--help") { opt.show_help = true; return false; }
        if (a == "--version") {
            std::filesystem::path self(argv[0]);
            const std::string built = current_build_time();
            printf("%s %s (commit %s%s, built %s)\n", self.stem().string().c_str(), GPU2EXE_VERSION,
                   TOOL_BUILD_COMMIT, TOOL_BUILD_DIRTY ? "-dirty" : "", built.c_str());
            self_install::print_running_exe_hash_status();
            exit(0);
        }
        if (a == "-E" || a == "-S" || a == "-M" || a == "-MM" || a == "-m32") {
            fprintf(stderr, "gpu2exe: error: option %s is not supported\n", a.c_str());
            exit(1);
        }
        if (a == "-c") { opt.compile_only = true; }
        else if (a == "-nostdinc") { opt.nostdinc = true; }
        else if (a == "-o" && i + 1 < argc) { opt.out_file = argv[++i]; }
        else if (a == "--outdir" && i + 1 < argc) { opt.out_dir = argv[++i]; }
        else if (a == "--emit-archive" && i + 1 < argc) { opt.emit_archive = argv[++i]; }
        else if (a == "--from-ir" && i + 1 < argc) { opt.from_ir = argv[++i]; }
        else if (a == "--from-ir-list" && i + 1 < argc) { opt.from_ir_list = argv[++i]; }
        else if (a == "--from-ir-status" && i + 1 < argc) { opt.from_ir_status = argv[++i]; }
        else if (a == "--server-microbatch-ms" && i + 1 < argc) {
            char* endp = nullptr;
            const long v = strtol(argv[++i], &endp, 10);
            if (endp && endp != argv[i] && *endp == '\0' && v >= 0) opt.server_microbatch_ms = (int)(v > 1000 ? 1000 : v);
        }
        else if (a == "--batch-size" && i + 1 < argc) { opt.batch_size = (uint32_t)atoi(argv[++i]); if (opt.batch_size < 1) opt.batch_size = 1; }
        else if (a == "--profile") { opt.profile = true; }
#ifndef GPU2EXE_ARCH_D_ONLY
        else if (a == "--arch=A" || a == "--arch=a") { opt.arch = ARCH_A_TU_THREAD; }
        else if (a == "--arch=B" || a == "--arch=b") { opt.arch = ARCH_B_TU_WARP; }
        else if (a == "--arch=C" || a == "--arch=c") { opt.arch = ARCH_C_FUNC_DIRECT; }
#endif
        else if (a == "--arch=D" || a == "--arch=d") { opt.arch = ARCH_D_IR_PIPELINE; }
        else if (a == "-I" && i + 1 < argc) { opt.inc_dirs.push_back(argv[++i]); }
        else if (a.rfind("-I", 0) == 0) { opt.inc_dirs.push_back(a.substr(2)); }
        else if (a == "-isystem" && i + 1 < argc) { opt.inc_dirs.push_back(argv[++i]); }
        else if (a == "-idirafter" && i + 1 < argc) { opt.after_inc_dirs.push_back(argv[++i]); }
        else if (a == "-D" && i + 1 < argc) { opt.defines.push_back(argv[++i]); }
        else if (a.rfind("-D", 0) == 0) { opt.defines.push_back(a.substr(2)); }
        else if ((a == "-include" || a == "-imacros") && i + 1 < argc) { opt.force_includes.push_back(argv[++i]); }
        else if (a == "-mcmodel=kernel" || a == "-fno-PIE" || a == "-fno-pie") { opt.compile_flags |= CF_KERNEL_MODEL; }
        else if (a == "-mno-sse" || a == "-mno-sse2") { opt.compile_flags |= CF_NO_SSE; }
        else if (a == "-funsigned-char") { opt.compile_flags |= CF_UNSIGNED_CHAR; }
        else if (a == "-fsigned-char") { opt.compile_flags &= ~CF_UNSIGNED_CHAR; }
        else if (a == "-std=gnu11" || a == "-std=c11" || a == "-std=gnu17" || a == "-std=c17") { opt.is_c11 = true; }
        else if ((a == "-l" || a == "-L") && i + 1 < argc) { opt.link_flags.push_back(a + argv[++i]); }
        else if (a.rfind("-l", 0) == 0 || a.rfind("-L", 0) == 0 || a.rfind("-Wl,", 0) == 0 ||
                 a == "-pthread" || a == "-static" || a == "-shared" || a == "-rdynamic" ||
                 a == "-mwindows" || a == "-mconsole") {
            opt.link_flags.push_back(a);
        }
        else if ((a == "-MF" || a == "-MT" || a == "-MQ" || a == "-x") && i + 1 < argc) { i++; }
        else if (a.size() > 1 && a[0] == '@') {
            std::ifstream ifs(a.substr(1));
            std::string line;
            while (std::getline(ifs, line)) {
                while (!line.empty() && (line.back() == '\r' || line.back() == '\n' || line.back() == ' ')) line.pop_back();
                if (!line.empty()) opt.inputs.push_back(line);
            }
        } else if (a[0] == '-') {
            // Accept standard GCC/Clang flags cleanly
        } else if (has_suffix(a, ".o") || has_suffix(a, ".a") || has_suffix(a, ".obj") || has_suffix(a, ".lib") || has_suffix(a, ".res")) {
            opt.link_inputs.push_back(a);
        } else {
            opt.inputs.push_back(a);
        }
    }
#if defined(_WIN32)
    // The host VFS, object naming and the GPU include resolver are '/'-based.
    for (auto* v : {&opt.inputs, &opt.link_inputs, &opt.inc_dirs, &opt.after_inc_dirs, &opt.force_includes})
        for (auto& s : *v) plat_fwd_slashes(s);
    plat_fwd_slashes(opt.out_file);
    plat_fwd_slashes(opt.out_dir);
    plat_fwd_slashes(opt.emit_archive);
    plat_fwd_slashes(opt.from_ir);
    plat_fwd_slashes(opt.from_ir_list);
    plat_fwd_slashes(opt.from_ir_status);
#endif
    return !opt.from_ir.empty() || !opt.from_ir_list.empty() || !opt.from_ir_status.empty() ||
           !opt.inputs.empty() || (!opt.link_inputs.empty() && !opt.compile_only);
}

// ============================================================
// Persistent GPU + Host State for Resident Daemon Mode
// ============================================================
struct DaemonState {
    DaemonVfsCache    vfs_cache;
    PersistentVfsSlab vfs_slab;
    DaemonVfsSnapshot vfs_snap;
    GpuPchContext     cached_pch;
    uint64_t          cached_pch_sig_lo = 0;
    uint64_t          cached_pch_sig_hi = 0;
    bool              cached_pch_valid = false;
    TokenStreamSoA    ts{};
    TuDesc*           d_tus = nullptr;
    size_t            d_tus_cap = 0;
    int8_t*           d_tu_pch_id = nullptr;
    size_t            d_pch_id_cap = 0;
    uint8_t*          h_pinned[2] = {nullptr, nullptr};
    size_t            h_pinned_cap = 0;
    size_t            last_big_tus = 0;
    IrBundleWorkspace ir_workspace;
    IrBundleMemo      comdat_memo;

    void invalidate_vram_caches() {
        vfs_snap.invalidate();
        if (cached_pch_valid) {
            gpu_release_multi_pch(cached_pch);
            cached_pch_valid = false;
            cached_pch_sig_lo = 0;
            cached_pch_sig_hi = 0;
        }
    }

    void release_transient_vram() {
        if (ts.d_src) { cudaFree(ts.d_src); gpu_vram_track_release(ts.src_cap); }
        if (ts.d_kind) {
            cudaFree(ts.d_kind); cudaFree(ts.d_off); cudaFree(ts.d_len); cudaFree(ts.d_val);
            cudaFree(ts.d_flags); cudaFree(ts.d_match); cudaFree(ts.d_depth);
            if (ts.d_line) cudaFree(ts.d_line);
            gpu_vram_track_release((size_t)ts.cap_tokens * 27ULL);
        }
        ts = {}; // zero ALL pointers cleanly (never double-cudaFree!)
        invalidate_vram_caches();
        vfs_slab.release();
        gpu_arch_d_release_pool();
        gpu_frontend_release_cache();
    }

    void init_once() {
        cudaFree(0);
        CUDA_CHECK(cudaDeviceSetLimit(cudaLimitStackSize, 49152));
        (void)gpu_dev_info();
        bool high_vram = (gpu_dev_info().vram_bytes >= (20ULL << 30));
        h_pinned_cap = high_vram ? (160ULL * 1024 * 1024) : (64ULL * 1024 * 1024);
        CUDA_CHECK(cudaMallocHost(&h_pinned[0], h_pinned_cap));
        CUDA_CHECK(cudaMallocHost(&h_pinned[1], h_pinned_cap));
        // Pre-allocate pinned host upload buffer (64MB) for 24 GB/s VFS H2D!
        vfs_cache.ensure_pinned_upload(64ULL * 1024 * 1024);
        // Pre-warm host VFS thread pool
        global_vfs_pool().parallel_for(16, [](size_t){}, 1);
    }

    void release_big_gpu_pools_if_low_vram(size_t num_tus) {
        size_t free_b = 0, total_b = 0;
        if (cudaMemGetInfo(&free_b, &total_b) != cudaSuccess) return;
        bool pressure = gpu_vram_under_pressure();
        bool switching_giant = (num_tus >= 256 && last_big_tus >= 256 && num_tus != last_big_tus && pressure);
        if (pressure || switching_giant) {
            release_transient_vram();
        }
        if (num_tus >= 256) last_big_tus = num_tus;
    }

    void prepare_from_ir() {
        // Direct-IR uses its own GPU path and does not need the VFS/PCH caches.
        // On low-VRAM cards release the daemon's cached buffers first so bundle
        // compilation has room; keep the high-water IR workspace unless memory
        // is still under pressure after the cache release.
        if (gpu_low_vram() || gpu_vram_under_pressure()) {
            release_transient_vram();
            if (gpu_vram_under_pressure()) ir_workspace.release();
        }
    }

    TuDesc* ensure_d_tus(size_t n) {
        if (n > d_tus_cap) {
            if (d_tus) CUDA_CHECK(cudaFree(d_tus));
            CUDA_CHECK(cudaMalloc(&d_tus, sizeof(TuDesc) * n));
            d_tus_cap = n;
        }
        return d_tus;
    }

    int8_t* ensure_d_pch_id(size_t n) {
        if (n > d_pch_id_cap) {
            if (d_tu_pch_id) CUDA_CHECK(cudaFree(d_tu_pch_id));
            CUDA_CHECK(cudaMalloc(&d_tu_pch_id, n));
            d_pch_id_cap = n;
        }
        return d_tu_pch_id;
    }
};

struct WriteJob {
    const uint8_t* base_ptr = nullptr;
    std::vector<uint8_t> fallback_buf;
    std::vector<uint32_t> tu_off;
    std::vector<uint32_t> tu_size;
    OutputSink sink;
    bool append_archive = false;
    bool precreated = false;
};

static void write_all_parallel(const WriteJob& j, bool& err) {
    if (!j.sink.archive_path.empty()) {
        size_t n = j.tu_off.size();
        std::vector<const uint8_t*> ptrs(n);
        std::vector<size_t> sizes(n);
        for (size_t i = 0; i < n; i++) {
            ptrs[i] = j.base_ptr + j.tu_off[i];
            sizes[i] = j.tu_size[i];
        }
#if GPU2EXE_WIN64
        std::vector<std::vector<uint8_t>> coff(n);
        for (size_t i = 0; i < n; i++) {
            std::string cerr;
            if (!host_coff::elf_to_coff(ptrs[i], sizes[i], coff[i], cerr)) {
                fprintf(stderr, "gpu2exe: %s: %s\n", j.sink.rel_names[i].c_str(), cerr.c_str());
                err = true;
                return;
            }
            ptrs[i] = coff[i].data(); sizes[i] = coff[i].size();
        }
#endif
        if (!write_gnu_ar_archive(j.sink.archive_path, j.sink.rel_names, ptrs, sizes, j.append_archive)) {
            err = true;
        }
        return;
    }

    const bool fast_notrunc = (j.precreated && j.sink.dir_fd >= 0);
    auto write_one = [&](size_t i) -> bool {
        int fd = -1;
        if (fast_notrunc && i < j.sink.rel_names.size()) {
            fd = ::openat(j.sink.dir_fd, j.sink.rel_names[i].c_str(), O_WRONLY, 0644);
        }
        if (fd < 0) {
            fd = (j.sink.dir_fd >= 0 && i < j.sink.rel_names.size())
                     ? ::openat(j.sink.dir_fd, j.sink.rel_names[i].c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644)
                     : ::open(j.sink.paths[i].c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);
        }
        if (fd < 0) { fprintf(stderr, "gpu2exe: error: cannot write %s: %s\n", j.sink.paths[i].c_str(), strerror(errno)); return false; }
        const uint8_t* p = j.base_ptr + j.tu_off[i];
        size_t sz = j.tu_size[i], done = 0;
#if GPU2EXE_WIN64
        std::vector<uint8_t> coff;
        std::string cerr;
        if (!host_coff::elf_to_coff(p, sz, coff, cerr)) {
            fprintf(stderr, "gpu2exe: %s: %s\n", j.sink.paths[i].c_str(), cerr.c_str());
            ::close(fd);
            return false;
        }
        p = coff.data(); sz = coff.size();
#endif
        while (done < sz) {
            ssize_t w = ::write(fd, p + done, sz - done);
            if (w <= 0) {
                const int e = errno;
                fprintf(stderr, "gpu2exe: error: cannot write %s: %s\n", j.sink.paths[i].c_str(), strerror(e));
                ::close(fd);
                ::remove(j.sink.paths[i].c_str());
                return false;
            }
            done += (size_t)w;
        }
        if (::close(fd) != 0) {
            fprintf(stderr, "gpu2exe: error: cannot close %s: %s\n", j.sink.paths[i].c_str(), strerror(errno));
            ::remove(j.sink.paths[i].c_str());
            return false;
        }
        return true;
    };
    size_t n = j.sink.paths.size();
    if (n <= 2) {
        for (size_t i = 0; i < n; i++) if (!write_one(i)) { err = true; return; }
        return;
    }
    if (fast_notrunc || n < 64) {
        // Pre-created 0-byte files have ZERO O_CREAT/O_TRUNC inode lock contention ->
        // scale cleanly across all 16 pre-warmed threads in global_vfs_pool() (130ms -> ~14ms on 1,891 files!)
        std::atomic<bool> ok{true};
        global_vfs_pool().parallel_for(n, [&](size_t i) {
            if (!write_one(i)) ok.store(false, std::memory_order_relaxed);
        }, 2);
        if (!ok.load()) err = true;
        return;
    }
    // Un-precreated fallback: 4-6 threads avoids directory inode lock contention on overlayfs/ext4
    unsigned nthr = std::thread::hardware_concurrency();
    if (nthr > 6) nthr = 6;
    if (nthr < 2) nthr = 2;
    if (nthr > n) nthr = (unsigned)n;
    std::atomic<size_t> next_i{0};
    std::atomic<bool> ok{true};
    std::vector<std::thread> ths;
    ths.reserve(nthr);
    for (unsigned t = 0; t < nthr; t++) {
        ths.emplace_back([&]() {
            while (true) {
                size_t i = next_i.fetch_add(1, std::memory_order_relaxed);
                if (i >= n) break;
                if (!write_one(i)) ok = false;
            }
        });
    }
    for (auto& th : ths) th.join();
    if (!ok.load()) err = true;
}

// ============================================================
// Core Compilation Driver (works identically in Cold-Start AND Daemon Mode!)
// ============================================================
static std::function<void()> g_remove_outputs;             // set while a compile is running
static std::function<std::string(uint32_t)> g_tu_name;     // source file of a TU in the current wave

static std::function<std::string(const std::string&)> g_find_marked_line; // "file:line: " of a marked line
static std::string g_tmp_dir;                              // object files on their way to the linker
static void (*g_before_fatal_exit)() = nullptr;            // set in the background process

void compile_fatal(const std::string& msg) {
    fprintf(stderr, "gpu2exe: error: %s\n", msg.c_str());
    if (g_remove_outputs) g_remove_outputs();
    if (!g_tmp_dir.empty()) { std::error_code ec; std::filesystem::remove_all(g_tmp_dir, ec); }
    fflush(stdout);
    fflush(stderr);
    if (g_before_fatal_exit) g_before_fatal_exit();
    _exit(1);
}

std::string marked_line_message(const std::string& line) {
    const std::string where = g_find_marked_line ? g_find_marked_line(line) : std::string();
    const size_t word = line.find_first_not_of(" \t", 1);
    const bool inc = word != std::string::npos && line.compare(word, 7, "include") == 0;
    return where + (inc ? "file not found: #" : "#") + line.substr(1);
}

void compile_fatal_marked_line(const std::string& line) {
    compile_fatal(marked_line_message(line));
}

void compile_fatal_tu(uint32_t tu_in_wave, const std::string& msg) {
    compile_fatal((g_tu_name ? g_tu_name(tu_in_wave) + ": " : std::string()) + msg);
}

// `exit_when_done`: end the process after a successful compile instead of returning.
static int run_compile(const CliOpts& opt_in, DaemonState* daemon, bool exit_when_done = true) {
    CliOpts opt = opt_in;
    struct ForgetLocals { ~ForgetLocals() { g_remove_outputs = nullptr; g_tu_name = nullptr; g_find_marked_line = nullptr; } } forget_locals;
    int out_dir_fd = -1;
    if (!opt.out_dir.empty() && opt.emit_archive.empty()) {
        out_dir_fd = ::open(opt.out_dir.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        if (out_dir_fd < 0) {
            std::error_code ec;
            std::filesystem::create_directories(opt.out_dir, ec);
            out_dir_fd = ::open(opt.out_dir.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        }
    }

    // Detect duplicate basenames across inputs (fast string scan — zero std::filesystem!)
    std::unordered_map<std::string, int> stem_counts;
    stem_counts.reserve(opt.inputs.size() * 2 + 16);
    for (const auto& p : opt.inputs) stem_counts[fast_stem(p)]++;

    // Cold-start overlap: start CUDA context init in background thread IN PARALLEL with HostVfsBuilder!
    std::thread cuda_init_thr;
    if (!daemon) {
        cuda_init_thr = std::thread([]() {
            cudaFree(0);
            CUDA_CHECK(cudaDeviceSetLimit(cudaLimitStackSize, 49152));
            (void)gpu_dev_info();
        });
    }

    auto wall_t0 = std::chrono::high_resolution_clock::now();
    CompileProfile tot{};
    tot.total_tus = (uint32_t)opt.inputs.size();

    // Phase 0A/0B: Host VFS Discovery + Single-Slab H2D Upload
    // In --daemon mode: 100%-sound Tier-1 VRAM Snapshot (mtime+size+ino+dir validated!) reuses
    // GpuVfs + Pass0 + Template + HeaderCache + Multi-PCH in VRAM in ~2ms (ZERO H2D, ZERO Pass0, ZERO PCH!)
    auto t0 = std::chrono::high_resolution_clock::now();
    HostVfsBuilder vfs_b;
    GpuVfs vfs{};
    MultiPchPlan pch_plan;
    bool enable_pch = (opt.arch == ARCH_D_IR_PIPELINE && opt.inputs.size() >= 16 &&
                       !te::get_bool(te::EnvVar::NO_PCH));
    uint32_t max_pchs = 0u;
    if (enable_pch) {
        size_t n_in = opt.inputs.size();
        bool low_vram = false;
        if (n_in > 16) {
            if (cuda_init_thr.joinable()) cuda_init_thr.join();
            low_vram = gpu_low_vram();
        }
        bool high_vram = (daemon || n_in > 16) ? (gpu_dev_info().vram_bytes >= (20ULL << 30)) : true;
        if (low_vram) {
            max_pchs = (n_in >= 128) ? 4u : 2u;
        } else if (n_in >= 400) max_pchs = high_vram ? 20u : 12u;
        else if (n_in >= 128)  max_pchs = 8u;
        else                   max_pchs = 4u;
        if (auto env_pchs = te::get_env(te::EnvVar::MAX_PCHS)) {
            int v = atoi(env_pchs->c_str());
            if (v >= 0 && v <= 32) max_pchs = (uint32_t)v;
        }
    }

    std::string env_key, req_key;
    if (daemon) {
        daemon->release_big_gpu_pools_if_low_vram(opt.inputs.size());
        char cwdbuf[4096];
        std::string cwd = ::getcwd(cwdbuf, sizeof(cwdbuf)) ? cwdbuf : ".";
        env_key.reserve(1024);
        env_key.append(cwd); env_key.push_back('\0');
        env_key.append(std::to_string(opt.compile_flags)); env_key.push_back('\0');
        env_key.push_back(opt.is_c11 ? '1' : '0');
        env_key.push_back(opt.nostdinc ? '1' : '0');
        env_key.push_back('\0');
        env_key.append(opt.builtin_inc); env_key.push_back('\0');
        for (const auto& s : opt.inc_dirs) { env_key.append("I:"); env_key.append(s); env_key.push_back('\0'); }
        for (const auto& s : opt.after_inc_dirs) { env_key.append("A:"); env_key.append(s); env_key.push_back('\0'); }
        for (const auto& s : opt.defines) { env_key.append("D:"); env_key.append(s); env_key.push_back('\0'); }
        for (const auto& s : opt.force_includes) { env_key.append("F:"); env_key.append(s); env_key.push_back('\0'); }

        req_key.reserve(env_key.size() + opt.inputs.size() * 64 + 64);
        req_key.append(env_key);
        req_key.push_back(enable_pch ? 'P' : 'N');
        req_key.push_back(te::get_bool(te::EnvVar::NO_COMP_PCH) ? 'S' : 'C');
        req_key.append(std::to_string(max_pchs)); req_key.push_back('\0');
        for (const auto& s : opt.inputs) { req_key.append(s); req_key.push_back('\0'); }
    }

    std::vector<int32_t> all_tu_fids;
    std::vector<uint64_t> tu_tail_weights;
    bool vfs_tier1_hit = false;
    uint64_t cur_pch_sig_lo = 0, cur_pch_sig_hi = 0;
    bool have_tracking = false;
    std::vector<VfsTrackedFile> tracked_files;
    std::vector<VfsTrackedDir>  tracked_dirs;

    if (daemon && daemon->vfs_snap.valid && daemon->vfs_snap.req_key == req_key &&
        daemon->vfs_snap.validate_disk_unchanged())
    {
        vfs_tier1_hit   = true;
        vfs             = daemon->vfs_snap.cached_vfs;
        all_tu_fids     = daemon->vfs_snap.cached_tu_fids;
        tu_tail_weights = daemon->vfs_snap.cached_tu_weights;
        pch_plan        = daemon->vfs_snap.cached_pch_plan;
        cur_pch_sig_lo  = daemon->vfs_snap.pch_sig_lo;
        cur_pch_sig_hi  = daemon->vfs_snap.pch_sig_hi;
        if (te::get_bool(te::EnvVar::TRACE)) {
            fprintf(stderr, "[TRACE-VFS] Daemon Tier-1 VRAM VFS+Pass0 cache HIT (%zu files, %zu dirs validated)\n",
                    daemon->vfs_snap.tracked_files.size(), daemon->vfs_snap.tracked_dirs.size());
            fflush(stderr);
        }
    } else {
        if (daemon) daemon->vfs_snap.invalidate();
        g_find_marked_line = [&vfs_b](const std::string& l) { return vfs_b.find_marked_line(l); };
        all_tu_fids = vfs_b.build_host(
            opt.inputs, opt.inc_dirs, opt.builtin_inc, opt.defines,
            opt.force_includes, opt.nostdinc, opt.compile_flags, opt.is_c11,
            enable_pch ? &pch_plan : nullptr, max_pchs,
            daemon ? &daemon->vfs_cache : nullptr,
            opt.after_inc_dirs);
        if (all_tu_fids.empty() && !opt.inputs.empty()) {
            if (cuda_init_thr.joinable()) cuda_init_thr.join();
            if (out_dir_fd >= 0) ::close(out_dir_fd);
            return 1;
        }
        if (all_tu_fids.size() > opt.batch_size) {
            vfs_b.compute_tu_tail_weights(all_tu_fids, tu_tail_weights);
        }

        // Join background CUDA init thread right before H2D upload!
        if (cuda_init_thr.joinable()) {
            cuda_init_thr.join();
            // Reset wall_t0 to post-CUDA-init (matches baseline wall definition; proc_wall captures true cold start!)
            wall_t0 = std::chrono::high_resolution_clock::now();
            t0 = wall_t0;
        }

        // Phase 0B: Single-Slab Bulk H2D Upload
        if (daemon) {
            gpu_frontend_invalidate_pp_cache();
            have_tracking = vfs_b.collect_tracking_and_pch_sig(
                env_key, pch_plan, tracked_files, tracked_dirs, cur_pch_sig_lo, cur_pch_sig_hi);
        }
        vfs_b.upload_to_gpu(vfs, daemon ? &daemon->vfs_slab : nullptr);
        if (daemon && have_tracking) {
            daemon->vfs_snap.req_key           = req_key;
            daemon->vfs_snap.tracked_files     = std::move(tracked_files);
            daemon->vfs_snap.tracked_dirs      = std::move(tracked_dirs);
            daemon->vfs_snap.cached_vfs        = vfs;
            daemon->vfs_snap.cached_tu_fids    = all_tu_fids;
            daemon->vfs_snap.cached_tu_weights = tu_tail_weights;
            daemon->vfs_snap.cached_pch_plan   = pch_plan;
            daemon->vfs_snap.pch_sig_lo        = cur_pch_sig_lo;
            daemon->vfs_snap.pch_sig_hi        = cur_pch_sig_hi;
            daemon->vfs_snap.valid             = true;
        }
    }
    auto t1 = std::chrono::high_resolution_clock::now();
    tot.host_vfs_ms = std::chrono::duration<double, std::milli>(t1 - t0).count();

    if (all_tu_fids.size() > 16 && gpu_low_vram()) {
        size_t budget = gpu_vram_budget_bytes();
        size_t reserve = budget / 5;
        uint32_t cap = 16u;
        if (budget > reserve) {
            size_t n = (budget - reserve) / (16ULL << 20);
            if (n > 96) n = 96;
            if (n < 16) n = 16;
            cap = (uint32_t)n;
        }
        if (opt.batch_size > cap) opt.batch_size = cap;
    }

    uint32_t total_tus = (uint32_t)all_tu_fids.size();
    uint32_t num_waves = (total_tus + opt.batch_size - 1) / opt.batch_size;
    const char* arch_name = (opt.arch == ARCH_A_TU_THREAD) ? "A" :
                            (opt.arch == ARCH_B_TU_WARP)   ? "B" :
                            (opt.arch == ARCH_C_FUNC_DIRECT) ? "C" : "D";

    // Tail-Wave Scheduling (multi-wave builds):
    // Wave 0..W-2 CPU Mini-GAS+Disk runs hidden behind Wave 1..W-1 GPU; ONLY the final wave's CPU+Disk
    // adds to wall time! Place the lightest/purest TUs in the FINAL wave and interleave heavier/top_asm
    // TUs across Waves 0..W-2 (balanced VRAM & GPU load), preserving exact original `gidx` filenames!
    std::vector<uint32_t> wave_order(total_tus);
    for (uint32_t i = 0; i < total_tus; i++) wave_order[i] = i;
    if (num_waves > 1 && !te::get_bool(te::EnvVar::NO_TAIL_SCHED) &&
        tu_tail_weights.size() == total_tus) {
        std::vector<uint32_t> sorted_idx(total_tus);
        for (uint32_t i = 0; i < total_tus; i++) sorted_idx[i] = i;
        std::sort(sorted_idx.begin(), sorted_idx.end(), [&](uint32_t a, uint32_t b) {
            if (tu_tail_weights[a] != tu_tail_weights[b]) return tu_tail_weights[a] > tu_tail_weights[b];
            return a < b;
        });
        uint32_t early_waves = num_waves - 1;
        uint32_t early_cnt   = early_waves * opt.batch_size;
        uint32_t last_cnt    = total_tus - early_cnt;
        // Final wave gets the lightest/purest `last_cnt` TUs
        for (uint32_t i = 0; i < last_cnt; i++) {
            wave_order[early_cnt + i] = sorted_idx[early_cnt + i];
        }
        // Interleave heavier `early_cnt` TUs round-robin across Waves 0..early_waves-1
        std::vector<uint32_t> w_fill(early_waves, 0);
        for (uint32_t r = 0; r < early_cnt; r++) {
            uint32_t w = r % early_waves;
            wave_order[w * opt.batch_size + w_fill[w]++] = sorted_idx[r];
        }
    }

    // Precompute wave-ordered output paths & basenames (using original `orig_idx` for duplicate stems!)
    std::vector<std::string> all_out_paths(total_tus);
    std::vector<std::string> all_rel_names(total_tus);
    for (uint32_t pos = 0; pos < total_tus; pos++) {
        uint32_t orig_idx = wave_order[pos];
        bool dup = stem_counts[fast_stem(opt.inputs[orig_idx])] > 1;
        if (total_tus == 1 && !opt.out_file.empty()) {
            all_out_paths[pos] = opt.out_file;
            all_rel_names[pos] = fast_stem(opt.out_file) + ".o";
        } else {
            make_obj_names(opt.inputs[orig_idx], opt.out_dir, orig_idx, dup,
                           all_out_paths[pos], all_rel_names[pos]);
        }
    }

    // Background --outdir 0-byte Pre-Creator:
    // On overlayfs/ext4, O_CREAT+O_TRUNC for 1,891 files takes ~120ms serially on dir inode lock,
    // while O_WRONLY into already-created 0-byte files scales to 16 threads in ~14ms!
    // Pre-create all empty `.o` files on 4 CPU threads CONCURRENTLY with the GPU compile -> 0ms critical path!
    struct OutdirPrecreator {
        std::vector<std::thread> ths;
        std::unique_ptr<std::atomic<uint32_t>[]> wave_done;
        std::vector<uint32_t> wave_counts;
        bool active = false;

        void start(int dir_fd, const std::vector<std::string>& rel_names, uint32_t batch_size, uint32_t nwaves) {
            if (dir_fd < 0 || rel_names.size() < 32 || nwaves == 0) return;
            active = true;
            wave_done.reset(new std::atomic<uint32_t>[nwaves]);
            wave_counts.resize(nwaves, 0);
            for (uint32_t w = 0; w < nwaves; w++) {
                wave_done[w].store(0, std::memory_order_relaxed);
                uint32_t ws = w * batch_size;
                uint32_t wc = (ws + batch_size <= rel_names.size()) ? batch_size : ((uint32_t)rel_names.size() - ws);
                wave_counts[w] = wc;
            }
            const unsigned nthr = 4;
            ths.reserve(nthr);
            for (unsigned t = 0; t < nthr; t++) {
                ths.emplace_back([this, dir_fd, &rel_names, batch_size, nwaves, t, nthr]() {
                    for (uint32_t w = 0; w < nwaves; w++) {
                        uint32_t ws = w * batch_size;
                        uint32_t wc = wave_counts[w];
                        uint32_t mine = 0;
                        for (uint32_t i = t; i < wc; i += nthr) {
                            int fd = ::openat(dir_fd, rel_names[ws + i].c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);
                            if (fd >= 0) ::close(fd);
                            mine++;
                        }
                        if (mine > 0) wave_done[w].fetch_add(mine, std::memory_order_release);
                    }
                });
            }
        }
        bool wait_wave(uint32_t w) {
            if (!active || w >= wave_counts.size()) return false;
            uint32_t target = wave_counts[w];
            while (wave_done[w].load(std::memory_order_acquire) < target) {
                std::this_thread::yield();
            }
            return true;
        }
        void join_all() {
            for (auto& th : ths) if (th.joinable()) th.join();
            ths.clear();
            active = false;
        }
        ~OutdirPrecreator() { join_all(); }
    } precreator;
    if (!opt.out_dir.empty() && opt.emit_archive.empty() && out_dir_fd >= 0 && total_tus >= 32) {
        precreator.start(out_dir_fd, all_rel_names, opt.batch_size, num_waves);
    }

    // Fast D2H host buffers:
    // - In daemon mode: persistent cudaMallocHost buffers stay hot -> 0ms alloc, 24.9 GB/s PCIe Gen4 D2H!
    // - On cold start: allocate mmap + MADV_HUGEPAGE + parallel pre-fault on a pure-CPU background thread!
    //   ZERO CUDA driver calls -> ZERO CUDA mutex contention with PCH/Decl -> 13 GB/s D2H (8-9ms vs 80ms)!
    uint8_t* h_pinned[2] = {nullptr, nullptr};
    size_t   h_pinned_cap = 0;
    bool     h_pinned_is_mmap = false;
    bool     h_pinned_registered = false;
    std::thread bg_pin_thr;
    bool bg_pin_started = false;
    std::thread bg_reg_thr;
    bool bg_reg_started = false;
    auto launch_bg_pin = [&]() {
        if (daemon || bg_pin_started) return;
        bg_pin_started = true;
        bool high_vram = (gpu_dev_info().vram_bytes >= (20ULL << 30));
        size_t cap_hi = high_vram ? (160ULL * 1024 * 1024) : (64ULL * 1024 * 1024);
        size_t est = (total_tus >= 32)
                         ? std::min(cap_hi, std::max<size_t>(16ULL * 1024 * 1024, (size_t)opt.batch_size * 240ULL * 1024ULL))
                         : (8ULL * 1024 * 1024);
        h_pinned_cap = (est + 4095u) & ~size_t(4095u);
        h_pinned_is_mmap = true;
        int n_slots = (num_waves > 1) ? 2 : 1;
        bg_pin_thr = std::thread([&h_pinned, h_pinned_cap, n_slots]() {
            for (int s = 0; s < n_slots; s++) {
                void* p = ::mmap(nullptr, h_pinned_cap, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
                if (p != MAP_FAILED) {
                    ::madvise(p, h_pinned_cap, MADV_HUGEPAGE);
                    // Pre-fault pages cleanly on background CPU threads (zero CUDA driver lock!)
                    uint8_t* bp = (uint8_t*)p;
                    size_t n_pages = (h_pinned_cap + 4095u) / 4096u;
                    global_vfs_pool().parallel_for(n_pages, [bp](size_t pg) {
                        bp[pg * 4096u] = 0;
                    }, 1024);
                    h_pinned[s] = bp;
                } else {
                    h_pinned[s] = nullptr;
                }
            }
        });
    };
    auto launch_bg_reg = [&]() {
        if (daemon || bg_reg_started || num_waves <= 1) return;
        launch_bg_pin();
        bg_reg_started = true;
        int n_slots = (num_waves > 1) ? 2 : 1;
        bg_reg_thr = std::thread([&]() {
            if (bg_pin_thr.joinable()) bg_pin_thr.join();
            for (int s = 0; s < n_slots; s++) {
                if (h_pinned[s]) {
                    if (cudaHostRegister(h_pinned[s], h_pinned_cap, cudaHostRegisterDefault) == cudaSuccess) {
                        h_pinned_registered = true;
                    }
                }
            }
        });
    };
    if (daemon) {
        h_pinned[0] = daemon->h_pinned[0];
        h_pinned[1] = daemon->h_pinned[1];
        h_pinned_cap = daemon->h_pinned_cap;
    } else if (total_tus >= 16) {
        // Start pure-CPU THP pre-fault immediately (overlaps with PCH + PP -> 0ms critical path!)
        launch_bg_pin();
    }
    auto join_bg_pin = [&]() {
        if (bg_reg_thr.joinable()) bg_reg_thr.join();
        if (bg_pin_thr.joinable()) bg_pin_thr.join();
    };

    GpuPchContext local_pch_ctx;
    const GpuPchContext* active_pch = nullptr;
    double pch_build_ms = 0.0;
    if (enable_pch && !pch_plan.synth_fids.empty()) {
        if (daemon && (vfs_tier1_hit || have_tracking)) {
            bool pch_sig_match = daemon->cached_pch_valid &&
                                 daemon->cached_pch.num_pchs == pch_plan.synth_fids.size() &&
                                 daemon->cached_pch_sig_lo == cur_pch_sig_lo &&
                                 daemon->cached_pch_sig_hi == cur_pch_sig_hi;
            if (vfs_tier1_hit && pch_sig_match) {
                // Tier-1 HIT: VFS + Pass0 + C.pch_states + GpuPchContext ALL hot in VRAM -> 0.00ms!
                active_pch = &daemon->cached_pch;
                pch_build_ms = 0.0;
                if (te::get_bool(te::EnvVar::TRACE)) {
                    fprintf(stderr, "[TRACE-PCH] Daemon Tier-1 VRAM PCH cache HIT (%u PCHs, 0.00ms!)\n", active_pch->num_pchs);
                    fflush(stderr);
                }
            } else if (pch_sig_match) {
                // Tier-2 HIT (.c files edited, PCH headers unchanged!):
                // Reuse GpuPchContext (skip PCH Pass2/Lex/Idx/Decl!) and refresh Pass0 + PCH Pass1 states only!
                gpu_pp_refresh_pch_states(vfs, pch_plan.synth_fids, pch_build_ms);
                active_pch = &daemon->cached_pch;
                if (te::get_bool(te::EnvVar::TRACE)) {
                    fprintf(stderr, "[TRACE-PCH] Daemon Tier-2 VRAM PCH cache HIT (%u PCHs, refresh=%.2fms!)\n",
                            active_pch->num_pchs, pch_build_ms);
                    fflush(stderr);
                }
            } else {
                if (daemon->cached_pch_valid) {
                    gpu_release_multi_pch(daemon->cached_pch);
                    daemon->cached_pch_valid = false;
                }
                gpu_build_multi_pch(vfs, pch_plan.synth_fids, opt.compile_flags, daemon->cached_pch, pch_build_ms);
                daemon->cached_pch_sig_lo = cur_pch_sig_lo;
                daemon->cached_pch_sig_hi = cur_pch_sig_hi;
                daemon->cached_pch_valid  = (daemon->cached_pch.num_pchs > 0);
                if (daemon->cached_pch_valid) active_pch = &daemon->cached_pch;
            }
        } else {
            gpu_build_multi_pch(vfs, pch_plan.synth_fids, opt.compile_flags, local_pch_ctx, pch_build_ms);
            if (local_pch_ctx.num_pchs > 0) active_pch = &local_pch_ctx;
        }
    }

    int8_t* d_tu_pch_id = nullptr;
    if (active_pch && active_pch->num_pchs > 0) {
        if (daemon) d_tu_pch_id = daemon->ensure_d_pch_id(opt.batch_size);
        else CUDA_CHECK(cudaMalloc(&d_tu_pch_id, opt.batch_size));
    }

    std::thread writer_thr;
    // A failed compile leaves no object files behind: an empty one would look up to date to a build tool.
    g_remove_outputs = [&]() {
        precreator.join_all();
        if (writer_thr.joinable()) writer_thr.join();
        for (const std::string& f : all_out_paths) { std::error_code ec; std::filesystem::remove(f, ec); }
    };
    bool writer_err = false;
    double async_wait_ms = 0.0;

    TuDesc* d_tus = nullptr;
    if (daemon) d_tus = daemon->ensure_d_tus(opt.batch_size);
    else CUDA_CHECK(cudaMalloc(&d_tus, sizeof(TuDesc) * opt.batch_size));

    TokenStreamSoA local_ts{};
    TokenStreamSoA& ts = daemon ? daemon->ts : local_ts;

    bool do_trace = te::get_bool(te::EnvVar::TRACE);
    for (uint32_t w = 0; w < num_waves; w++) {
        if (gpu_low_vram() && w > 0 && gpu_vram_under_pressure()) gpu_arch_d_release_pool();
        auto tw_s0 = std::chrono::high_resolution_clock::now();
        uint32_t w_start = w * opt.batch_size;
        uint32_t w_count = (w_start + opt.batch_size <= total_tus) ? opt.batch_size : (total_tus - w_start);
        int slot = (int)(w & 1);

        std::vector<TuDesc> h_tus(w_count);
        for (uint32_t i = 0; i < w_count; i++) {
            uint32_t orig_idx = wave_order[w_start + i];
            memset(&h_tus[i], 0, sizeof(TuDesc));
            h_tus[i].tu_id = i;
            h_tus[i].vfs_file_id = all_tu_fids[orig_idx];
        }
        CUDA_CHECK(cudaMemcpy(d_tus, h_tus.data(), sizeof(TuDesc) * w_count, cudaMemcpyHostToDevice));
        if (d_tu_pch_id) {
            std::vector<int8_t> h_pch_ids(w_count);
            for (uint32_t i = 0; i < w_count; i++) h_pch_ids[i] = pch_plan.tu_pch_id[wave_order[w_start + i]];
            CUDA_CHECK(cudaMemcpy(d_tu_pch_id, h_pch_ids.data(), w_count, cudaMemcpyHostToDevice));
        }
        auto tw_s1 = std::chrono::high_resolution_clock::now();

        g_tu_name = [&, w_start](uint32_t i) { return opt.inputs[wave_order[w_start + i]]; };
        CompileProfile wp{};
        gpu_run_frontend(vfs, d_tus, w_count, ts, wp, d_tu_pch_id);
        auto tw_s2 = std::chrono::high_resolution_clock::now();

        CompiledObjResult obj_out;
        if (daemon) {
            obj_out.pinned_buf = h_pinned[slot];
            obj_out.pinned_cap = h_pinned_cap;
        } else {
            obj_out.start_bg_pin = [&]() { launch_bg_reg(); };
            obj_out.ensure_pinned_ready = [&, slot](uint8_t*& pbuf, size_t& pcap) {
                join_bg_pin();
                pbuf = h_pinned[slot];
                pcap = h_pinned[slot] ? h_pinned_cap : 0;
            };
            if (opt.arch != ARCH_D_IR_PIPELINE && num_waves > 1) {
                launch_bg_pin();
                join_bg_pin();
                obj_out.pinned_buf = h_pinned[slot];
                obj_out.pinned_cap = h_pinned[slot] ? h_pinned_cap : 0;
            }
        }

        switch (opt.arch) {
#ifndef GPU2EXE_ARCH_D_ONLY
            case ARCH_A_TU_THREAD:   gpu_run_backend_arch_a(ts, d_tus, w_count, wp, obj_out); break;
            case ARCH_B_TU_WARP:     gpu_run_backend_arch_b(ts, d_tus, w_count, wp, obj_out); break;
            case ARCH_C_FUNC_DIRECT: gpu_run_backend_arch_c(ts, d_tus, w_count, wp, obj_out); break;
#else
            default: // the older pipelines only know the Linux calling convention
#endif
            case ARCH_D_IR_PIPELINE: gpu_run_backend_arch_d(ts, d_tus, w_count, wp, obj_out, opt.compile_flags,
                                                            (active_pch && active_pch->num_pchs) ? active_pch : nullptr, d_tu_pch_id); break;
        }
        auto tw_s3 = std::chrono::high_resolution_clock::now();

        double this_join_ms = 0.0;
        if (writer_thr.joinable()) {
            auto twj0 = std::chrono::high_resolution_clock::now();
            writer_thr.join();
            auto twj1 = std::chrono::high_resolution_clock::now();
            this_join_ms = std::chrono::duration<double, std::milli>(twj1 - twj0).count();
            async_wait_ms += this_join_ms;
        }
        if (do_trace) {
            double h2d_ms = std::chrono::duration<double, std::milli>(tw_s1 - tw_s0).count();
            double fe_w   = std::chrono::duration<double, std::milli>(tw_s2 - tw_s1).count();
            double fe_g   = wp.gpu_preprocess_ms + wp.gpu_lex_dfa_ms + wp.gpu_lex_tok_ms + wp.gpu_struct_idx_ms;
            double be_w   = std::chrono::duration<double, std::milli>(tw_s3 - tw_s2).count();
            double be_g   = wp.gpu_decl_pass_ms + wp.gpu_func_sort_ms + wp.gpu_func_parse_ir_ms +
                            wp.gpu_ir_opt_regalloc_ms + wp.gpu_x86_lower_ms + wp.gpu_elf_build_ms + wp.d2h_ms;
            fprintf(stderr, "[TRACE-WAVE %u] tus=%u h2d=%.2fms | FE_wall=%.2f FE_gpu=%.2f (gap=%.2fms) | BE_wall=%.2f BE_gpu+d2h=%.2f (gap=%.2fms) | join=%.2fms\n",
                    w, w_count, h2d_ms, fe_w, fe_g, fe_w - fe_g, be_w, be_g, be_w - be_g, this_join_ms);
            fflush(stderr);
        }

        auto tw0 = std::chrono::high_resolution_clock::now();
        bool wave_precreated = precreator.wait_wave(w);
        OutputSink sink;
        sink.dir_fd = (total_tus == 1 && !opt.out_file.empty()) ? -1 : out_dir_fd;
        sink.archive_path = opt.emit_archive;
        sink.paths.resize(w_count);
        sink.rel_names.resize(w_count);
        for (uint32_t i = 0; i < w_count; i++) {
            sink.paths[i] = all_out_paths[w_start + i];
            sink.rel_names[i] = all_rel_names[w_start + i];
        }
        bool append_ar = (w > 0);

        if (obj_out.async_finalize_and_write) {
            auto fn = std::move(obj_out.async_finalize_and_write);
            if (num_waves > 1) {
                writer_thr = std::thread([fn = std::move(fn), sink = std::move(sink), append_ar, &writer_err]() {
                    if (!fn(sink, append_ar)) writer_err = true;
                });
            } else {
                if (!fn(sink, append_ar)) {
                    g_remove_outputs();
                    join_bg_pin();
                    if (out_dir_fd >= 0) ::close(out_dir_fd);
                    return 1;
                }
            }
        } else {
            WriteJob job;
            bool used_pinned = (obj_out.pinned_buf && obj_out.total_bytes > 0 && obj_out.total_bytes <= obj_out.pinned_cap && obj_out.elf_buf.empty());
            if (used_pinned) {
                job.base_ptr = obj_out.pinned_buf;
            } else {
                job.fallback_buf = std::move(obj_out.elf_buf);
                job.base_ptr = job.fallback_buf.data();
            }
            job.tu_off  = std::move(obj_out.tu_off);
            job.tu_size = std::move(obj_out.tu_size);
            job.sink    = std::move(sink);
            job.append_archive = append_ar;
            job.precreated = wave_precreated;

            if (num_waves > 1) {
                writer_thr = std::thread([j = std::move(job), &writer_err]() {
                    write_all_parallel(j, writer_err);
                });
            } else {
                bool e1 = false;
                write_all_parallel(job, e1);
                if (e1) {
                    g_remove_outputs();
                    join_bg_pin();
                    if (out_dir_fd >= 0) ::close(out_dir_fd);
                    return 1;
                }
            }
        }
        auto tw1 = std::chrono::high_resolution_clock::now();
        wp.host_write_ms = std::chrono::duration<double, std::milli>(tw1 - tw0).count();

        tot.gpu_preprocess_ms      += wp.gpu_preprocess_ms;
        tot.gpu_lex_dfa_ms         += wp.gpu_lex_dfa_ms;
        tot.gpu_lex_tok_ms         += wp.gpu_lex_tok_ms;
        tot.gpu_struct_idx_ms      += wp.gpu_struct_idx_ms;
        tot.gpu_decl_pass_ms       += wp.gpu_decl_pass_ms;
        tot.gpu_func_sort_ms       += wp.gpu_func_sort_ms;
        tot.gpu_func_parse_ir_ms   += wp.gpu_func_parse_ir_ms;
        tot.gpu_ir_opt_regalloc_ms += wp.gpu_ir_opt_regalloc_ms;
        tot.gpu_x86_lower_ms       += wp.gpu_x86_lower_ms;
        tot.gpu_elf_build_ms       += wp.gpu_elf_build_ms;
        tot.d2h_ms                 += wp.d2h_ms;
        tot.host_write_ms          += wp.host_write_ms;
        tot.total_funcs            += wp.total_funcs;
        tot.total_tokens           += wp.total_tokens;
        tot.total_pp_bytes         += wp.total_pp_bytes;
        tot.total_code_bytes       += wp.total_code_bytes;
    }

    if (writer_thr.joinable()) {
        auto tw0 = std::chrono::high_resolution_clock::now();
        writer_thr.join();
        auto tw1 = std::chrono::high_resolution_clock::now();
        async_wait_ms += std::chrono::duration<double, std::milli>(tw1 - tw0).count();
    }
    precreator.join_all();
    if (out_dir_fd >= 0) ::close(out_dir_fd);
    tot.host_write_ms += async_wait_ms;
    if (writer_err) {
        g_remove_outputs();
        join_bg_pin();
        return 1;
    }

    auto wall_t1 = std::chrono::high_resolution_clock::now();
    tot.total_wall_ms = std::chrono::duration<double, std::milli>(wall_t1 - wall_t0).count();

    if (opt.profile) {
        double gpu_total = pch_build_ms + tot.gpu_preprocess_ms + tot.gpu_lex_dfa_ms + tot.gpu_lex_tok_ms +
                           tot.gpu_struct_idx_ms + tot.gpu_decl_pass_ms + tot.gpu_func_sort_ms +
                           tot.gpu_func_parse_ir_ms + tot.gpu_ir_opt_regalloc_ms +
                           tot.gpu_x86_lower_ms + tot.gpu_elf_build_ms;
        uint32_t npchs = active_pch ? active_pch->num_pchs : 0u;
        printf("[gpucc profile] Arch=%s TUs=%u Waves=%u Funcs=%u Tokens=%u PP=%.2fMB Code=%.1fKB%s%s\n",
               arch_name, tot.total_tus, num_waves, tot.total_funcs, tot.total_tokens,
               tot.total_pp_bytes / 1048576.0, tot.total_code_bytes / 1024.0,
               npchs ? " [Multi-PCH]" : "",
               daemon ? " [Daemon]" : "");
        if (opt.arch == ARCH_D_IR_PIPELINE) {
            if (npchs > 0) {
                printf("  HostVFS+H2D=%.2fms | PCH(%u)=%.2fms | PP=%.2fms | DFA=%.2fms | Tok=%.2fms | Idx=%.2fms | Decl=%.2fms | Sort=%.2fms | ParseIR=%.2fms | OptRA=%.2fms | Lower=%.2fms | ELF=%.2fms | D2H=%.2fms | Disk=%.2fms\n",
                       tot.host_vfs_ms, npchs, pch_build_ms, tot.gpu_preprocess_ms, tot.gpu_lex_dfa_ms, tot.gpu_lex_tok_ms,
                       tot.gpu_struct_idx_ms, tot.gpu_decl_pass_ms, tot.gpu_func_sort_ms,
                       tot.gpu_func_parse_ir_ms, tot.gpu_ir_opt_regalloc_ms, tot.gpu_x86_lower_ms,
                       tot.gpu_elf_build_ms, tot.d2h_ms, tot.host_write_ms);
            } else {
                printf("  HostVFS+H2D=%.2fms | PP=%.2fms | DFA=%.2fms | Tok=%.2fms | Idx=%.2fms | Decl=%.2fms | Sort=%.2fms | ParseIR=%.2fms | OptRA=%.2fms | Lower=%.2fms | ELF=%.2fms | D2H=%.2fms | Disk=%.2fms\n",
                       tot.host_vfs_ms, tot.gpu_preprocess_ms, tot.gpu_lex_dfa_ms, tot.gpu_lex_tok_ms,
                       tot.gpu_struct_idx_ms, tot.gpu_decl_pass_ms, tot.gpu_func_sort_ms,
                       tot.gpu_func_parse_ir_ms, tot.gpu_ir_opt_regalloc_ms, tot.gpu_x86_lower_ms,
                       tot.gpu_elf_build_ms, tot.d2h_ms, tot.host_write_ms);
            }
        } else {
            printf("  HostVFS+H2D=%.2fms | PP=%.2fms | DFA=%.2fms | Tok=%.2fms | Idx=%.2fms | Decl=%.2fms | Sort=%.2fms | Codegen=%.2fms | ELF=%.2fms | D2H=%.2fms | Disk=%.2fms\n",
                   tot.host_vfs_ms, tot.gpu_preprocess_ms, tot.gpu_lex_dfa_ms, tot.gpu_lex_tok_ms,
                   tot.gpu_struct_idx_ms, tot.gpu_decl_pass_ms, tot.gpu_func_sort_ms,
                   tot.gpu_func_parse_ir_ms, tot.gpu_elf_build_ms, tot.d2h_ms, tot.host_write_ms);
        }
        printf("  GPU_Total=%.2fms | Wall_Total=%.2fms\n", gpu_total, tot.total_wall_ms);
    }

    if (do_trace) {
        size_t free_b = 0, total_b = 0;
        cudaMemGetInfo(&free_b, &total_b);
        fprintf(stderr, "[TRACE-VRAM] tracked_peak=%.1fMB tracked_now=%.1fMB budget=%.1fMB free=%.1fMB total=%.1fMB\n",
                gpu_vram_peak_bytes() / 1048576.0, gpu_vram_tracked_bytes() / 1048576.0,
                gpu_vram_budget_bytes() / 1048576.0, free_b / 1048576.0, total_b / 1048576.0);
        fflush(stderr);
    }
    fflush(stdout);
    fflush(stderr);

    if (daemon) {
        // Release any non-cached local PCH; keep daemon->cached_pch, vfs_snap, VRAM pools, TokenStreamSoA, pinned buffers hot!
        if (local_pch_ctx.num_pchs > 0) gpu_release_multi_pch(local_pch_ctx);
        return 0;
    }

    // Nothing is freed here: the process is about to end, and that takes care of it much faster.
    if (exit_when_done) _exit(0);
    join_bg_pin();
    return 0;
}

// ============================================================
// Compiling in the background process (see host_server.hpp)
// ============================================================

static void put(std::string& b, const std::string& s) {
    const uint32_t n = (uint32_t)s.size();
    b.append((const char*)&n, 4);
    b.append(s);
}
static void put(std::string& b, const std::vector<std::string>& v) {
    put(b, std::to_string(v.size()));
    for (const auto& s : v) put(b, s);
}
struct Reader {
    const std::string& b;
    size_t pos = 0;
    bool ok = true;
    std::string str() {
        uint32_t n = 0;
        if (!ok || b.size() - pos < 4) { ok = false; return {}; }
        memcpy(&n, b.data() + pos, 4);
        pos += 4;
        if (b.size() - pos < n) { ok = false; return {}; }
        pos += n;
        return b.substr(pos - n, n);
    }
    long long num() { return atoll(str().c_str()); }
    std::vector<std::string> list() {
        std::vector<std::string> v;
        for (long long n = num(); ok && n > 0; n--) v.push_back(str());
        return v;
    }
};

// Everything that run_compile() uses. The linker always runs in the command itself.
static std::string pack_request(const CliOpts& o) {
    std::string b;
    char cwd[4096];
    put(b, ::getcwd(cwd, sizeof(cwd)) ? cwd : "");
    put(b, te::tool_name());
    for (const auto& entry : te::forwarded_env_pairs()) put(b, entry.second);
    for (const auto* v : {&o.inputs, &o.inc_dirs, &o.after_inc_dirs, &o.defines, &o.force_includes}) put(b, *v);
    for (const auto* v : {&o.out_file, &o.out_dir, &o.emit_archive, &o.builtin_inc, &o.from_ir,
                          &o.from_ir_list, &o.from_ir_status}) put(b, *v);
    for (long long v : {(long long)o.arch, (long long)o.batch_size, (long long)o.profile, (long long)o.compile_only,
                        (long long)o.nostdinc, (long long)o.is_c11, (long long)o.compile_flags}) put(b, std::to_string(v));
    return b;
}
struct DecodedRequest {
    CliOpts opt;
    std::string cwd;
    std::string tool_name;
    std::vector<std::string> env;
};
static bool decode_request(const std::string& b, DecodedRequest& out) {
    Reader r{b};
    out.cwd = r.str();
    out.tool_name = r.str();
    out.env.clear();
    const size_t env_count = te::forwarded_env_entries().size();
    for (size_t i = 0; i < env_count; ++i) {
        out.env.push_back(r.str());
    }
    for (auto* v : {&out.opt.inputs, &out.opt.inc_dirs, &out.opt.after_inc_dirs, &out.opt.defines,
                    &out.opt.force_includes}) *v = r.list();
    for (auto* v : {&out.opt.out_file, &out.opt.out_dir, &out.opt.emit_archive, &out.opt.builtin_inc,
                    &out.opt.from_ir, &out.opt.from_ir_list, &out.opt.from_ir_status}) *v = r.str();
    out.opt.arch = (GpuArchMode)r.num();
    out.opt.batch_size = (uint32_t)r.num();
    out.opt.profile = r.num() != 0;
    out.opt.compile_only = r.num() != 0;
    out.opt.nostdinc = r.num() != 0;
    out.opt.is_c11 = r.num() != 0;
    out.opt.compile_flags = (uint32_t)r.num();
    return r.ok && r.pos == b.size();
}
static void set_request_env(const std::string& name, const std::string& value) {
    if (value.empty()) ::unsetenv(name.c_str());
    else ::setenv(name.c_str(), value.c_str(), 1);
}
static void apply_request_env(const DecodedRequest& req) {
    const auto entries = te::forwarded_env_entries();
    for (size_t i = 0; i < entries.size(); ++i) {
        const auto& entry = entries[i];
        const std::string value = i < req.env.size() ? req.env[i] : std::string();
        if (entry.var < 0) {
            set_request_env(entry.name, value);
            continue;
        }
        const te::EnvVar var = static_cast<te::EnvVar>(entry.var);
        const te::generated::VarInfo& def = te::info(var);
        const bool server_start = def.scope && std::strcmp(def.scope, "server_start") == 0;
        if (server_start && value.empty()) continue;
        set_request_env(entry.name, value);
        for (const std::string& alias : te::legacy_names(var)) {
            if (alias != entry.name) set_request_env(alias, std::string());
        }
    }
}
static bool unpack_request(const std::string& b, CliOpts& o) {
    DecodedRequest req;
    if (!decode_request(b, req)) return false;
    apply_request_env(req);
    o = req.opt;
    return _chdir(req.cwd.c_str()) == 0;
}

static unsigned int resolve_server_microbatch_ms(int requested);

static std::string server_config_token(int requested_microbatch_ms) {
    const unsigned int mb = resolve_server_microbatch_ms(requested_microbatch_ms);
    std::string key;
    for (te::EnvVar var : te::vars_in_scope("server_start")) {
        const te::generated::VarInfo& def = te::info(var);
        key += def.suffix ? def.suffix : "";
        key.push_back('=');
        if (var == te::EnvVar::SERVER_MICROBATCH_MS) key += std::to_string(mb);
        else key += te::normalized_env_value(var);
        key.push_back('\0');
    }
    uint64_t h = 14695981039346656037ull;
    for (unsigned char c : key) h = (h ^ c) * 1099511628211ull;
    char buf[32];
    snprintf(buf, sizeof(buf), "%016llx", (unsigned long long)h);
    return std::string(buf);
}

static bool server_config_explicit(const CliOpts& opt) {
    if (opt.server_microbatch_ms >= 0) return true;
    for (te::EnvVar var : te::vars_in_scope("server_start")) {
        if (te::env_is_set(var)) return true;
    }
    return false;
}

// Runs the compile in the background process. False if there is none or it broke off; the caller then
// compiles by itself. Also hands over where the linker is, which takes a while to find.
static bool compile_in_background(const CliOpts& opt, int& rc, host_link::Toolchain* tc) {
    std::string resp;
    if (!host_server::call(server_config_token(opt.server_microbatch_ms), server_config_explicit(opt),
                           pack_request(opt), resp)) return false;
    Reader r{resp};
    const int code = (int)r.num();
    const std::string out = r.str(), err = r.str(), linker = r.str();
    const std::vector<std::string> lib_dirs = r.list();
    if (!r.ok) return false;
    rc = code;
    if (tc) { tc->linker = linker; tc->lib_dirs = lib_dirs; }
    fwrite(out.data(), 1, out.size(), stdout);
    fflush(stdout);
    fwrite(err.data(), 1, err.size(), stderr);
    return true;
}

// ---- in the background process ----
static int g_capture[2] = {-1, -1}; // files that receive what a compile prints to stdout and stderr
static host_link::Toolchain g_toolchain;

static std::string make_response(int rc, const std::string& out, const std::string& err) {
    std::string b;
    put(b, std::to_string(rc));
    put(b, out);
    put(b, err);
    put(b, g_toolchain.linker);
    put(b, g_toolchain.lib_dirs);
    return b;
}

static std::string finish_response(int rc) {
    std::string out, err;
    fflush(stdout);
    fflush(stderr);
    for (int i = 0; i < 2; ++i) {
        const int fd = g_capture[i];
        std::string s;
        const off_t n = ::lseek(fd, 0, SEEK_END);
        if (n > 0) {
            s.resize((size_t)n);
            ::lseek(fd, 0, SEEK_SET);
            const ssize_t got = ::read(fd, &s[0], s.size());
            s.resize(got > 0 ? (size_t)got : 0);
        }
        _chsize_s(fd, 0);
        ::lseek(fd, 0, SEEK_SET);
        if (i == 0) out.swap(s); else err.swap(s);
    }
    return make_response(rc, out, err);
}

// The first compile loads the GPU code and allocates memory, so do one before the first request.
static void warm_up(DaemonState& state) {
    const std::string base = plat_temp_dir() + "/gpu2exe_" + std::to_string(::getpid()) + "_warm";
    { std::ofstream f(base + ".c"); f << "#include <stdio.h>\nint main(void) { return puts(\"\") < 0; }\n"; }
    CliOpts opt;
    opt.inputs.push_back(base + ".c");
    opt.out_file = base + ".obj";
    opt.compile_only = true;
    const std::string h = bundled_headers(opt.builtin_inc);
    if (!h.empty()) opt.after_inc_dirs.push_back(h);
    run_compile(opt, &state);
    std::error_code ec;
    std::filesystem::remove(base + ".c", ec);
    std::filesystem::remove(base + ".obj", ec);
    finish_response(0); // forget what it printed
}

static bool from_ir_compile_only(const CliOpts& opt);
static bool validate_from_ir_list_opts(const CliOpts& opt, std::string& err);
static int run_from_ir_local(const CliOpts& opt, DaemonState* daemon);
static int run_from_ir_list_local(const CliOpts& opt, DaemonState* daemon);
static bool write_bin_file(const std::string& path, const std::vector<uint8_t>& data);

static constexpr unsigned int kServerMicrobatchDefaultMs = 10;
static constexpr unsigned int kServerMicrobatchMax = 8;
static constexpr unsigned int kServerIdleReleaseMs = 250;

static unsigned int resolve_server_microbatch_ms(int requested) {
    long v = -1;
    if (requested >= 0) {
        v = requested;
    } else if (auto raw = te::get_env(te::EnvVar::SERVER_MICROBATCH_MS)) {
        if (!raw->empty()) {
            char* endp = nullptr;
            const long parsed = strtol(raw->c_str(), &endp, 10);
            if (endp && endp != raw->c_str() && *endp == '\0' && parsed >= 0) v = parsed;
        }
    }
    if (v < 0) v = kServerMicrobatchDefaultMs;
    if (v > 1000) v = 1000;
    return (unsigned int)v;
}

static std::string from_ir_single_output_path(const CliOpts& opt) {
    if (!opt.out_file.empty()) return opt.out_file;
    const std::string rel = fast_stem(opt.from_ir) + ".o";
    if (!opt.out_dir.empty()) {
        std::string out = opt.out_dir;
        if (!out.empty() && out.back() != '/') out.push_back('/');
        out += rel;
        return out;
    }
    return rel;
}

static std::string absolute_for_cwd(const std::string& cwd, const std::string& path) {
    std::filesystem::path p(path);
    if (!p.is_absolute()) p = std::filesystem::path(cwd) / p;
    return p.lexically_normal().generic_string();
}

static std::string path_key_for_compare(const std::string& path) {
    std::string s = path;
    for (char& c : s) {
        if (c == '\\') c = '/';
        else if (c >= 'A' && c <= 'Z') c = (char)(c - 'A' + 'a');
    }
    return s;
}

struct ServerFromIrItem {
    std::string bundle_abs;
    std::string out_abs;
    std::string out_display;
};

static bool prepare_from_ir_server_item(const DecodedRequest& req, ServerFromIrItem& item) {
    const CliOpts& o = req.opt;
    if (!o.from_ir_list.empty() || !o.from_ir_status.empty() || o.from_ir.empty() ||
        !from_ir_compile_only(o) || !o.emit_archive.empty()) return false;
    if (_chdir(req.cwd.c_str()) != 0) return false;
    item.out_display = from_ir_single_output_path(o);
    item.bundle_abs = absolute_for_cwd(req.cwd, o.from_ir);
    item.out_abs = absolute_for_cwd(req.cwd, item.out_display);
    return true;
}

static std::string process_single_server_request(const std::string& request, DaemonState& state) {
    CliOpts opt;
    int code = 1;
    if (unpack_request(request, opt)) {
        if (!opt.from_ir_list.empty() || !opt.from_ir_status.empty()) {
            std::string verr;
            if (validate_from_ir_list_opts(opt, verr)) {
                code = run_from_ir_list_local(opt, &state);
            } else {
                fprintf(stderr, "gpu2exe: %s\n", verr.c_str());
                code = 1;
            }
        } else if (!opt.from_ir.empty()) {
            if (from_ir_compile_only(opt) && opt.emit_archive.empty()) {
                code = run_from_ir_local(opt, &state);
            } else {
                fprintf(stderr, "gpu2exe: error: --from-ir linking is not supported in the background process\n");
            }
        } else {
            code = run_compile(opt, &state);
        }
    } else {
        fprintf(stderr, "gpu2exe: error: the background process did not understand the request\n");
    }
    const int left = _chdir(plat_temp_dir().c_str());
    (void)left;
    return finish_response(code);
}

static void compile_server_from_ir_group(const std::vector<ServerFromIrItem>& items, DaemonState& state,
                                         std::vector<std::string>& responses) {
    state.prepare_from_ir();
    std::vector<std::string> paths;
    paths.reserve(items.size());
    for (const auto& item : items) paths.push_back(item.bundle_abs);
    std::vector<std::vector<uint8_t>> elfs;
    std::vector<std::string> errs;
    const bool wave_ok = ir_bundle_compile_files(paths, elfs, errs, &state.ir_workspace, &state.comdat_memo);
    for (size_t i = 0; i < items.size(); ++i) {
        int code = 1;
        std::string err;
        if (!wave_ok || i >= elfs.size() || elfs[i].empty()) {
            std::string msg;
            if (i < errs.size() && !errs[i].empty()) msg = errs[i];
            else if (!wave_ok) msg = "ir-bundle: server batch failed";
            else msg = "ir-bundle: missing compiler output";
            err = "gpu2exe: " + msg + "\n";
        } else {
            std::vector<uint8_t> coff;
            std::string cerr;
            if (!host_coff::elf_to_coff(elfs[i].data(), elfs[i].size(), coff, cerr)) {
                err = "gpu2exe: " + cerr + "\n";
            } else if (!write_bin_file(items[i].out_abs, coff)) {
                err = "gpu2exe: cannot write " + items[i].out_display + "\n";
            } else {
                code = 0;
            }
        }
        responses.push_back(make_response(code, "", err));
    }
}

static std::vector<std::string> handle_server_batch(const std::vector<std::string>& requests,
                                                    DaemonState& state) {
    std::vector<std::string> responses;
    responses.reserve(requests.size());
    std::vector<DecodedRequest> decoded(requests.size());
    std::vector<bool> decoded_ok(requests.size(), false);
    for (size_t i = 0; i < requests.size(); ++i) {
        decoded_ok[i] = decode_request(requests[i], decoded[i]);
    }
    size_t i = 0;
    while (i < requests.size()) {
        if (!decoded_ok[i]) {
            responses.push_back(make_response(
                1, "", "gpu2exe: error: the background process did not understand the request\n"));
            ++i;
            continue;
        }
        const CliOpts& first_opt = decoded[i].opt;
        const bool first_eligible = first_opt.from_ir_list.empty() && first_opt.from_ir_status.empty() &&
                                    !first_opt.from_ir.empty() && from_ir_compile_only(first_opt) &&
                                    first_opt.emit_archive.empty();
        ServerFromIrItem first_item;
        if (!first_eligible || !prepare_from_ir_server_item(decoded[i], first_item)) {
            responses.push_back(process_single_server_request(requests[i], state));
            ++i;
            continue;
        }
        std::vector<ServerFromIrItem> group;
        std::vector<std::string> group_keys;
        group.push_back(first_item);
        group_keys.push_back(path_key_for_compare(first_item.out_abs));
        size_t j = i + 1;
        while (j < requests.size() && group.size() < kServerMicrobatchMax) {
            if (!decoded_ok[j]) break;
            const CliOpts& o = decoded[j].opt;
            if (!o.from_ir_list.empty() || !o.from_ir_status.empty() || o.from_ir.empty() ||
                !from_ir_compile_only(o) || !o.emit_archive.empty()) break;
            if (decoded[j].env != decoded[i].env || decoded[j].tool_name != decoded[i].tool_name) break;
            ServerFromIrItem item;
            if (!prepare_from_ir_server_item(decoded[j], item)) break;
            const std::string key = path_key_for_compare(item.out_abs);
            bool dup = false;
            for (const std::string& prev : group_keys) {
                if (prev == key) { dup = true; break; }
            }
            if (dup) break;
            group.push_back(item);
            group_keys.push_back(key);
            ++j;
        }
        if (group.size() == 1) {
            responses.push_back(process_single_server_request(requests[i], state));
            ++i;
            continue;
        }
        apply_request_env(decoded[i]);
        (void)finish_response(0);
        compile_server_from_ir_group(group, state, responses);
        i = j;
    }
    const int left = _chdir(plat_temp_dir().c_str());
    (void)left;
    return responses;
}

static bool request_is_coalescable(const std::string& request) {
    DecodedRequest req;
    if (!decode_request(request, req)) return false;
    const CliOpts& o = req.opt;
    return o.from_ir_list.empty() && o.from_ir_status.empty() && !o.from_ir.empty() &&
           from_ir_compile_only(o) && o.emit_archive.empty();
}

static int run_background_process(unsigned long long idle_ms = 0, int microbatch_ms = -1,
                                  const std::string& config_token = std::string()) {
    for (int i = 0; i < 2; i++) {
        const std::string path = plat_temp_dir() + "/gpu2exe_" + std::to_string(::getpid()) + (i ? "_err.txt" : "_out.txt");
        g_capture[i] = _open(path.c_str(), _O_RDWR | _O_CREAT | _O_TRUNC | _O_BINARY | _O_TEMPORARY | _O_NOINHERIT, _S_IREAD | _S_IWRITE);
        if (g_capture[i] < 0 || _dup2(g_capture[i], i + 1) != 0) return 1;
    }
    static DaemonState state;
    state.init_once();
    g_toolchain = host_link::find_toolchain();
    warm_up(state);
    // An error in the code ends a compile at once, wherever it is, which can leave anything half done.
    // So report it, and let a new process take over.
    g_before_fatal_exit = [] { host_server::answer_and_replace(finish_response(1)); };
    atexit([] { _exit(1); }); // CUDA_CHECK calls exit(): do not run destructors while threads are busy
    const unsigned int mb_ms = resolve_server_microbatch_ms(microbatch_ms);
    const int rc = host_server::serve(
        config_token,
        [](const std::vector<std::string>& requests) {
            return handle_server_batch(requests, state);
        },
        [](const std::string& request) { return request_is_coalescable(request); },
        idle_ms, mb_ms, kServerMicrobatchMax, kServerIdleReleaseMs,
        [] { state.ir_workspace.release(); });
    _exit(rc);
}

static int run_compile_and_link(const CliOpts& opt) {
    bool auto_link = !opt.compile_only && opt.out_dir.empty() && opt.emit_archive.empty() &&
                     !has_suffix(opt.out_file, ".o") && !has_suffix(opt.out_file, ".obj");
    int rc = 0;
    if (!auto_link) return compile_in_background(opt, rc, nullptr) ? rc : run_compile(opt, nullptr);

    static std::atomic<uint64_t> link_seq{0};
    const std::string tmp_dir = plat_temp_dir() + "/gpu2exe_" + std::to_string(::getpid()) + "_" +
                                std::to_string(link_seq.fetch_add(1, std::memory_order_relaxed));
    std::error_code ec;
    std::filesystem::create_directories(tmp_dir, ec);
    g_tmp_dir = tmp_dir;
    CliOpts comp_opt = opt;
    comp_opt.compile_only = true;
    comp_opt.out_file.clear();
    comp_opt.out_dir = tmp_dir;

    host_link::Toolchain toolchain;
    if (opt.inputs.empty() || !compile_in_background(comp_opt, rc, &toolchain)) {
        // Finding the linker takes about 60 ms, so do it while the GPU compiles.
        std::future<host_link::Toolchain> found = std::async(std::launch::async, host_link::find_toolchain);
        rc = opt.inputs.empty() ? 0 : run_compile(comp_opt, nullptr, false);
        toolchain = found.get();
    } else if (toolchain.linker.empty() || getenv("VCToolsInstallDir") || !std::filesystem::exists(toolchain.linker, ec)) {
        toolchain = host_link::find_toolchain(); // quick in a developer prompt, whose choice of tools counts
    }

    if (rc == 0) {
        host_link::Options lo;
        std::unordered_map<std::string, int> stem_counts;
        for (const auto& p : opt.inputs) stem_counts[fast_stem(p)]++;
        for (uint32_t i = 0; i < (uint32_t)opt.inputs.size(); i++) {
            std::string full, rel;
            make_obj_names(opt.inputs[i], tmp_dir, i, stem_counts[fast_stem(opt.inputs[i])] > 1, full, rel);
            lo.inputs.push_back(std::move(full));
        }
        lo.inputs.insert(lo.inputs.end(), opt.link_inputs.begin(), opt.link_inputs.end());
        lo.flags = opt.link_flags;
        const bool dll = std::find(opt.link_flags.begin(), opt.link_flags.end(), "-shared") != opt.link_flags.end();
        lo.output = !opt.out_file.empty() ? opt.out_file : fast_stem(opt.inputs.empty() ? opt.link_inputs[0] : opt.inputs[0]);
        if (opt.out_file.empty() || !std::filesystem::path(lo.output).has_extension()) lo.output += dll ? ".dll" : ".exe";
        lo.runtime_lib = runtime_lib_path();
        if (!std::filesystem::exists(lo.runtime_lib, ec)) lo.runtime_lib.clear();
        lo.response_file = tmp_dir + "/link.rsp";

        const auto t0 = std::chrono::steady_clock::now();
        rc = host_link::link(toolchain, lo);
        if (opt.profile) {
            const std::chrono::duration<double, std::milli> ms = std::chrono::steady_clock::now() - t0;
            printf("Linking (link.exe): %.1f ms\n", ms.count());
            fflush(stdout);
        }
    }

    std::filesystem::remove_all(tmp_dir, ec);
    return rc;
}

static bool write_bin_file(const std::string& path, const std::vector<uint8_t>& data) {
    std::ofstream f(path, std::ios::binary);
    if (!f) return false;
    f.write((const char*)data.data(), (std::streamsize)data.size());
    f.flush();
    const bool ok = (bool)f;
    f.close();
    if (!ok || f.fail()) { ::remove(path.c_str()); return false; }
    return true;
}

static bool from_ir_compile_only(const CliOpts& opt) {
    return opt.compile_only || !opt.out_dir.empty() || !opt.emit_archive.empty() ||
           has_suffix(opt.out_file, ".o") || has_suffix(opt.out_file, ".obj");
}

// Opt-in direct C++ IR bundle path: front --ir-bundle -> GPU optimize/lower -> host ELF -> COFF.
static int run_from_ir_local(const CliOpts& opt, DaemonState* daemon) {
    if (daemon) daemon->prepare_from_ir();
    std::vector<uint8_t> elf;
    std::string err;
    IrBundleWorkspace* workspace = daemon ? &daemon->ir_workspace : nullptr;
    IrBundleMemo* memo = daemon ? &daemon->comdat_memo : nullptr;
    if (!ir_bundle_compile_file(opt.from_ir, elf, err, workspace, memo)) {
        fprintf(stderr, "gpu2exe: %s\n", err.c_str());
        return 1;
    }
    std::vector<uint8_t> coff;
    if (!host_coff::elf_to_coff(elf.data(), elf.size(), coff, err)) {
        fprintf(stderr, "gpu2exe: %s\n", err.c_str());
        return 1;
    }
    bool compile_only = from_ir_compile_only(opt);
    if (compile_only) {
        if (!opt.emit_archive.empty()) {
            fprintf(stderr, "gpu2exe: --from-ir does not support --emit-archive yet\n");
            return 1;
        }
        std::string out;
        if (!opt.out_file.empty()) out = opt.out_file;
        else {
            std::string rel = fast_stem(opt.from_ir) + ".o";
            if (!opt.out_dir.empty()) {
                out = opt.out_dir;
                if (!out.empty() && out.back() != '/') out.push_back('/');
                out += rel;
            } else {
                out = rel;
            }
        }
        if (!write_bin_file(out, coff)) {
            fprintf(stderr, "gpu2exe: cannot write %s\n", out.c_str());
            return 1;
        }
        return 0;
    }
    std::error_code ec;
    std::string tmp_dir = plat_temp_dir() + "/gpu2exe_ir_" + std::to_string(::getpid());
    std::filesystem::create_directories(tmp_dir, ec);
    std::string obj = tmp_dir + "/" + fast_stem(opt.from_ir) + ".o";
    if (!write_bin_file(obj, coff)) {
        fprintf(stderr, "gpu2exe: cannot write %s\n", obj.c_str());
        std::filesystem::remove_all(tmp_dir, ec);
        return 1;
    }
    host_link::Toolchain toolchain = host_link::find_toolchain();
    host_link::Options lo;
    lo.inputs.push_back(obj);
    lo.inputs.insert(lo.inputs.end(), opt.link_inputs.begin(), opt.link_inputs.end());
    lo.flags = opt.link_flags;
    const bool dll = std::find(opt.link_flags.begin(), opt.link_flags.end(), "-shared") != opt.link_flags.end();
    lo.output = !opt.out_file.empty() ? opt.out_file : fast_stem(opt.from_ir);
    if (opt.out_file.empty() || !std::filesystem::path(lo.output).has_extension()) lo.output += dll ? ".dll" : ".exe";
    lo.runtime_lib = runtime_lib_path();
    if (!std::filesystem::exists(lo.runtime_lib, ec)) lo.runtime_lib.clear();
    lo.response_file = tmp_dir + "/link.rsp";
    int rc = host_link::link(toolchain, lo);
    std::filesystem::remove_all(tmp_dir, ec);
    return rc;
}

struct FromIrListEntry {
    uint32_t index = 0;
    std::string object;
    std::string bundle;
};

static bool validate_from_ir_list_opts(const CliOpts& opt, std::string& err) {
    if (opt.from_ir_list.empty()) {
        if (!opt.from_ir_status.empty()) {
            err = "--from-ir-status requires --from-ir-list";
            return false;
        }
        return true;
    }
    if (!opt.from_ir.empty()) {
        err = "--from-ir-list cannot be combined with --from-ir";
        return false;
    }
    if (!opt.inputs.empty() || !opt.link_inputs.empty() || !opt.link_flags.empty()) {
        err = "--from-ir-list is compile-only and cannot be combined with inputs or link options";
        return false;
    }
    if (!opt.out_file.empty() || !opt.out_dir.empty() || !opt.emit_archive.empty()) {
        err = "--from-ir-list is compile-only and cannot be combined with -o, --outdir or --emit-archive";
        return false;
    }
    if (opt.from_ir_status.empty()) {
        err = "--from-ir-list requires --from-ir-status <path>";
        return false;
    }
    return true;
}

static bool parse_manifest_index(const std::string& field, uint32_t& out) {
    if (field.empty() || field.size() > 10) return false;
    unsigned long long value = 0;
    for (char c : field) {
        if (c < '0' || c > '9') return false;
        value = value * 10ULL + (unsigned long long)(c - '0');
        if (value > 0xFFFFFFFFULL) return false;
    }
    out = (uint32_t)value;
    return true;
}

static bool load_from_ir_manifest(const std::string& path, std::vector<FromIrListEntry>& entries,
                                  std::string& err) {
    std::ifstream in(path, std::ios::binary);
    if (!in) {
        err = "from-ir-list: cannot open " + path;
        return false;
    }
    std::string line;
    bool header_seen = false;
    int line_no = 0;
    std::set<uint32_t> seen;
    while (std::getline(in, line)) {
        line_no++;
        if (!line.empty() && line.back() == '\r') line.pop_back();
        if (!header_seen && line.size() >= 3 &&
            (unsigned char)line[0] == 0xEF && (unsigned char)line[1] == 0xBB && (unsigned char)line[2] == 0xBF) {
            line.erase(0, 3);
        }
        if (line.size() > 65536) {
            err = "from-ir-list: line " + std::to_string(line_no) + " is too long";
            return false;
        }
        if (line.empty()) continue;
        if (!header_seen) {
            if (line != "GXIRLIST1") {
                err = "from-ir-list: expected GXIRLIST1 header";
                return false;
            }
            header_seen = true;
            continue;
        }
        if (entries.size() >= 4096) {
            err = "from-ir-list: too many entries";
            return false;
        }
        std::vector<std::string> fields;
        size_t pos = 0;
        while (true) {
            size_t tab = line.find('\t', pos);
            if (tab == std::string::npos) {
                fields.push_back(line.substr(pos));
                break;
            }
            fields.push_back(line.substr(pos, tab - pos));
            pos = tab + 1;
        }
        if (fields.size() != 3) {
            err = "from-ir-list: line " + std::to_string(line_no) + " needs 3 tab-separated fields";
            return false;
        }
        uint32_t index = 0;
        if (!parse_manifest_index(fields[0], index)) {
            err = "from-ir-list: bad index on line " + std::to_string(line_no);
            return false;
        }
        if (fields[1].empty() || fields[2].empty() ||
            fields[1].find('\r') != std::string::npos || fields[2].find('\r') != std::string::npos) {
            err = "from-ir-list: bad path on line " + std::to_string(line_no);
            return false;
        }
        if (!seen.insert(index).second) {
            err = "from-ir-list: duplicate index " + std::to_string(index);
            return false;
        }
        FromIrListEntry entry;
        entry.index = index;
        entry.object = fields[1];
        entry.bundle = fields[2];
#if defined(_WIN32)
        plat_fwd_slashes(entry.object);
        plat_fwd_slashes(entry.bundle);
#endif
        entries.push_back(entry);
    }
    if (!in.eof() && in.fail()) {
        err = "from-ir-list: read error in " + path;
        return false;
    }
    if (!header_seen) {
        err = "from-ir-list: missing GXIRLIST1 header";
        return false;
    }
    if (entries.empty()) {
        err = "from-ir-list: no entries in " + path;
        return false;
    }
    return true;
}

static std::string escape_from_ir_status_field(const std::string& text) {
    std::string out;
    out.reserve(text.size() + 8);
    for (char c : text) {
        if (c == '\\') out += "\\\\";
        else if (c == '\t') out += "\\t";
        else if (c == '\r') out += "\\r";
        else if (c == '\n') out += "\\n";
        else out.push_back(c);
    }
    return out;
}

static bool is_cuda_from_ir_error(const std::string& err) {
    return err.rfind("ir-bundle: CUDA ", 0) == 0;
}

static void ensure_output_parent(const std::string& path) {
    std::filesystem::path p(path);
    if (!p.has_parent_path()) return;
    std::error_code ec;
    std::filesystem::create_directories(p.parent_path(), ec);
}

static int run_from_ir_list_local(const CliOpts& opt, DaemonState* daemon) {
    std::vector<FromIrListEntry> entries;
    std::string err;
    if (!load_from_ir_manifest(opt.from_ir_list, entries, err)) {
        fprintf(stderr, "gpu2exe: %s\n", err.c_str());
        return 1;
    }
    std::ofstream status(opt.from_ir_status, std::ios::binary | std::ios::trunc);
    if (!status) {
        fprintf(stderr, "gpu2exe: cannot write %s\n", opt.from_ir_status.c_str());
        return 1;
    }
    if (daemon) daemon->prepare_from_ir();
    IrBundleWorkspace local_workspace;
    IrBundleWorkspace* workspace = daemon ? &daemon->ir_workspace : &local_workspace;
    IrBundleMemo local_memo;
    IrBundleMemo* memo = daemon ? &daemon->comdat_memo : &local_memo;
    auto append_status = [&](const FromIrListEntry& entry, bool ok, long long elapsed_ms,
                             const std::string& text) -> bool {
        status << entry.index << '\t' << (ok ? "ok" : "fail") << '\t' << elapsed_ms << '\t';
        if (ok) status << text;
        else status << escape_from_ir_status_field(text);
        status << '\n';
        status.flush();
        return status.good();
    };
    int overall = 0;
    for (size_t i = 0; i < entries.size(); ++i) {
        const FromIrListEntry& entry = entries[i];
        auto started = std::chrono::steady_clock::now();
        std::vector<uint8_t> elf;
        std::vector<uint8_t> coff;
        std::string item_err;
        bool ok = false;
        if (!ir_bundle_compile_file(entry.bundle, elf, item_err, workspace, memo)) {
            ok = false;
        } else if (!host_coff::elf_to_coff(elf.data(), elf.size(), coff, item_err)) {
            ok = false;
        } else {
            ensure_output_parent(entry.object);
            if (!write_bin_file(entry.object, coff)) {
                item_err = "cannot write " + entry.object;
            } else {
                ok = true;
            }
        }
        long long elapsed_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                                   std::chrono::steady_clock::now() - started).count();
        if (elapsed_ms < 0) elapsed_ms = 0;
        if (ok) {
            if (!append_status(entry, true, elapsed_ms, entry.object)) {
                fprintf(stderr, "gpu2exe: cannot write %s\n", opt.from_ir_status.c_str());
                return 1;
            }
        } else {
            if (item_err.empty()) item_err = "from-ir failed";
            fprintf(stderr, "gpu2exe: %s\n", item_err.c_str());
            overall = 1;
            if (!append_status(entry, false, elapsed_ms, item_err)) {
                fprintf(stderr, "gpu2exe: cannot write %s\n", opt.from_ir_status.c_str());
                return 1;
            }
            if (is_cuda_from_ir_error(item_err)) {
                for (size_t j = i + 1; j < entries.size(); ++j) {
                    if (!append_status(entries[j], false, 0, item_err)) {
                        fprintf(stderr, "gpu2exe: cannot write %s\n", opt.from_ir_status.c_str());
                        return 1;
                    }
                }
                break;
            }
        }
    }
    if (!status) {
        fprintf(stderr, "gpu2exe: cannot write %s\n", opt.from_ir_status.c_str());
        return 1;
    }
    return overall;
}

static bool from_ir_server_disabled() {
    return !te::get_bool(te::EnvVar::SERVER);
}

static constexpr unsigned long long kAutoServerIdleMs = 2ULL * 60ULL * 1000ULL;

static int run_from_ir_list(const CliOpts& opt) {
    if (!from_ir_server_disabled()) {
        int rc = 0;
        if (compile_in_background(opt, rc, nullptr)) return rc;
        const std::string cfg = server_config_token(opt.server_microbatch_ms);
        const unsigned int mb = resolve_server_microbatch_ms(opt.server_microbatch_ms);
        if (host_server::start_auto(cfg, kAutoServerIdleMs, mb)) {
            if (compile_in_background(opt, rc, nullptr)) return rc;
        }
    }
    return run_from_ir_list_local(opt, nullptr);
}

static int run_from_ir(const CliOpts& opt) {
    if (from_ir_compile_only(opt) && opt.emit_archive.empty() && !from_ir_server_disabled()) {
        int rc = 0;
        if (compile_in_background(opt, rc, nullptr)) return rc;
        // No resident server answered: start one quietly with a short idle timeout
        // so repeated direct-IR calls reuse it and VRAM is released soon afterwards.
        const std::string cfg = server_config_token(opt.server_microbatch_ms);
        const unsigned int mb = resolve_server_microbatch_ms(opt.server_microbatch_ms);
        if (host_server::start_auto(cfg, kAutoServerIdleMs, mb)) {
            if (compile_in_background(opt, rc, nullptr)) return rc;
        }
    }
    return run_from_ir_local(opt, nullptr);
}

int main(int argc, char** argv) {
#if ENABLE_SELF_INSTALL
    if (int install_rc = self_install::maybe_run(argc, argv, print_usage); install_rc >= 0) return install_rc;
#endif
    if (argc >= 2 && std::string(argv[1]) == "--verify-install") {
        std::wstring prefix;
        if (argc >= 4 && std::string(argv[2]) == "--prefix") prefix = self_install::to_wide(argv[3]);
        else prefix = self_install::default_install_prefix();
        return self_install::verify_install(prefix, self_install::current_exe_stem());
    }
    if (argc >= 2 && std::string(argv[1]) == "--server-run") {
        unsigned long long idle_ms = 0;
        int microbatch_ms = -1;
        if (argc >= 3) {
            char* endp = nullptr;
            unsigned long long parsed = std::strtoull(argv[2], &endp, 10);
            if (endp && endp != argv[2] && *endp == '\0' && parsed >= 1000ULL) idle_ms = parsed;
        }
        if (argc >= 4) {
            char* endp = nullptr;
            const long parsed = strtol(argv[3], &endp, 10);
            if (endp && endp != argv[3] && *endp == '\0' && parsed >= 0) {
                microbatch_ms = (int)(parsed > 1000 ? 1000 : parsed);
            }
        }
        std::string config_token;
        if (argc >= 5) config_token = argv[4];
        setenv("CUDA_MODULE_LOADING", "LAZY", 0);
        return run_background_process(idle_ms, microbatch_ms, config_token);
    }
    if (argc >= 2 && std::string(argv[1]) == "--server-start") {
        int microbatch_ms = -1;
        for (int i = 2; i < argc; ++i) {
            const std::string a = argv[i];
            if (a == "--server-microbatch-ms" && i + 1 < argc) {
                char* endp = nullptr;
                const long v = strtol(argv[++i], &endp, 10);
                if (!endp || endp == argv[i] || *endp != '\0' || v < 0) {
                    fprintf(stderr, "gpu2exe: error: --server-microbatch-ms needs a non-negative integer\n");
                    return 1;
                }
                microbatch_ms = (int)(v > 1000 ? 1000 : v);
            } else {
                fprintf(stderr, "gpu2exe: error: unknown --server-start option: %s\n", a.c_str());
                return 1;
            }
        }
        const unsigned int mb = resolve_server_microbatch_ms(microbatch_ms);
        if (!host_server::start(server_config_token(microbatch_ms), mb)) return 1;
        printf("gpu2exe stays ready in the background. It stops after 15 idle minutes, or with --server-stop.\n");
        return 0;
    }
    if (argc == 2) { // no CUDA needed, except in the background process itself
        const std::string a = argv[1];
        if (a == "--info") {
            const std::string built = current_build_time();
            printf("Build           commit %s%s, built %s, cuda %s, msvc %s, arch %s\n", TOOL_BUILD_COMMIT,
                   TOOL_BUILD_DIRTY ? "-dirty" : "", built.c_str(), TOOL_BUILD_CUDA, TOOL_BUILD_MSVC, TOOL_BUILD_ARCH);
            return host_info::print(GPU2EXE_VERSION);
        }
        if (a == "--server-stop") return host_server::stop() ? 0 : 1;
    }

    // Enable lazy CUDA module loading BEFORE first CUDA runtime call!
    setenv("CUDA_MODULE_LOADING", "LAZY", 0);

    CliOpts opt;
    if (!parse_cli_opts(argc, argv, opt)) {
        print_usage(opt.show_help ? stdout : stderr);
        return opt.show_help ? 0 : 1;
    }

    if (!opt.nostdinc) {
        const std::string h = bundled_headers(resolve_builtin_inc());
        if (!h.empty()) opt.after_inc_dirs.push_back(h);
    }
    std::string opt_err;
    int rc = 0;
    if (!validate_from_ir_list_opts(opt, opt_err)) {
        fprintf(stderr, "gpu2exe: %s\n", opt_err.c_str());
        rc = 1;
    } else if (!opt.from_ir_list.empty()) {
        rc = run_from_ir_list(opt);
    } else if (!opt.from_ir.empty()) {
        rc = run_from_ir(opt);
    } else {
        rc = run_compile_and_link(opt);
    }
    fflush(stdout);
    fflush(stderr);
    _exit(rc); // skips the slow shutdown of CUDA
}
