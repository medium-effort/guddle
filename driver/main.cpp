#include <algorithm>
#include <cstdio>
#include <iostream>
#include <string>
#include <vector>

#include "compile.h"
#include "obj_cache.h"
#include "options.h"
#include "parallel.h"
#include "process.h"
#include "state.h"
#include "util.h"

using namespace drv;

static void print_help() {
    std::printf(
        "gpu2exe native compiler driver (hybrid gpu2exe / MSVC cl.exe drop-in wrapper)\n"
        "\n"
        "Accepts cl.exe-style arguments plus driver options:\n"
        "  --front PATH --front-gpu PATH --gpu2exe PATH --cl PATH\n"
        "  --state-file PATH --work-dir PATH --jobs N --gpu-batch-size N\n"
        "  --fallback-msvc --strict --no-fallback --direct-ir --gpu-front\n"
        "  --cpu-o2-list NAMES --no-default-cpu-o2 --max-gpu-c-bytes N\n"
        "  --max-gpu-preprocessed-bytes N --work-steal --cpu-steal --pch\n"
        "  --steal-min-bytes N --timeout SEC --preprocess-timeout SEC\n"
        "  --front-timeout SEC --gpu-timeout SEC --cl-timeout SEC\n"
        "  --verbose --keep-temp --no-abi-normalize --no-guard --guard\n"
        "  --summary --reset-summary --no-obj-cache --obj-cache-limit-mb N\n"
        "  --obj-cache-limit-bytes N --obj-cache-dir PATH --help\n"
        "\n"
        "Reference implementation and full contract: scripts/compiler_driver.py and driver/DESIGN.md\n");
    std::fflush(stdout);
}

int wmain(int argc, wchar_t** wargv) {
    std::vector<std::string> argv;
    for (int i = 1; i < argc; ++i) argv.push_back(utf8_from_wide(wargv[i]));

    Options opts;
    std::vector<std::string> cl_args;
    try {
        auto parsed = parse_driver_args(argv);
        opts = parsed.first;
        cl_args = parsed.second;
    } catch (const DriverError& exc) {
        std::fprintf(stderr, "gpu2exe-driver: %s\n", exc.what());
        return 2;
    }
    if (opts.help) {
        print_help();
        return 0;
    }
    std::string state_file = resolve_state_file(opts);
    if (opts.reset_summary) {
        reset_state(state_file);
        if (!opts.summary) {
            std::printf("gpu2exe-driver: cleared %s\n", state_file.c_str());
            return 0;
        }
    }
    if (opts.summary) {
        return print_summary(state_file, opts.verbose, std::cout);
    }
    if (cl_args.empty()) {
        std::fprintf(stderr, "gpu2exe-driver: no compiler arguments (use --help)\n");
        return 2;
    }

    ClInfo cl_info = parse_cl_args(cl_args);
    std::string root = repo_root_from_exe();
    Tools tools = build_tools(opts, root);

    if (!cl_info.is_compile) {
        if (!tools.cl.has_value()) {
            std::fprintf(stderr, "gpu2exe-driver: cl.exe not found for pass-through\n");
            return 1;
        }
        std::vector<std::string> cmd = tool_command(*tools.cl);
        cmd.insert(cmd.end(), cl_args.begin(), cl_args.end());
        double timeout = *opts.cl_timeout > 600.0 ? *opts.cl_timeout : 600.0;
        RunResult result = run_tool(cmd, timeout);
        forward_cl_output(result);
        return result.rc;
    }
    if (cl_info.sources.empty()) {
        std::fprintf(stderr, "gpu2exe-driver: no source files in compiler arguments\n");
        return 2;
    }
    std::vector<std::string> normalized_flags =
        normalize_cl_flags(cl_info.flags, opts.normalize_abi);
    ObjectCacheHook object_cache(opts, tools, normalized_flags, cl_info.show_includes);
    if (cl_info.sources.size() > 1 && (opts.jobs > 1 || opts.pch)) {
        return compile_many_parallel(cl_info.sources, cl_info, opts, tools, root, &object_cache);
    }
    int overall = 0;
    for (const std::string& source : cl_info.sources) {
        std::string kind = source_kind(source, cl_info);
        std::string obj = output_path_for(source, cl_info.out_spec, cl_info.sources.size());
        CompileOutcome outcome =
            compile_tu(source, obj, kind, cl_info, opts, tools, root, &object_cache);
        if (!outcome.ok) overall = outcome.rc ? outcome.rc : 1;
    }
    return overall;
}
