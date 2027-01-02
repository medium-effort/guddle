#include <algorithm>
#include <cstdio>
#include <iostream>
#include <string>
#include <vector>

#include "compile.h"
#include "daemon.h"
#include "obj_cache.h"
#include "options.h"
#include "parallel.h"
#include "process.h"
#include "state.h"
#include "tool_env.h"
#include "util.h"

using namespace drv;

static void print_help() {
    const std::string driver_env = tool_env::env_name(tool_env::EnvVar::DRIVER);
    const std::string exe_env = tool_env::env_name(tool_env::EnvVar::EXE);
    const std::string front_env = tool_env::env_name(tool_env::EnvVar::FRONT);
    const std::string front_cpu_env = tool_env::env_name(tool_env::EnvVar::FRONT_CPU);
    const std::string cl_env = tool_env::env_name(tool_env::EnvVar::CL);
    const std::string pp_env = tool_env::env_name(tool_env::EnvVar::PP_CACHE);
    const std::string obj_env = tool_env::env_name(tool_env::EnvVar::OBJ_CACHE);
    const std::string daemon_env = tool_env::env_name(tool_env::EnvVar::DRIVER_DAEMON);
    std::printf(
        "%s hybrid compiler driver (cl.exe drop-in wrapper)\n"
        "\n"
        "Accepts cl.exe-style arguments plus driver options:\n"
        "  --front PATH --front-gpu PATH --gpu2exe PATH --cl PATH\n"
        "  --state-file PATH --batch-manifest PATH --depfile PATH --work-dir PATH --jobs N --gpu-batch-size N\n"
        "  --from-ir-batch-max N --from-ir-batch-wait-ms MS\n"
        "  --fallback-msvc --strict --no-fallback --direct-ir --gpu-front\n"
        "  --cpu-o2-list NAMES --no-default-cpu-o2 --max-gpu-c-bytes N\n"
        "  --max-gpu-preprocessed-bytes N --work-steal --cpu-steal --pch\n"
        "  --steal-min-bytes N --timeout SEC --preprocess-timeout SEC\n"
        "  --front-timeout SEC --gpu-timeout SEC --cl-timeout SEC\n"
        "  --verbose --keep-temp --no-abi-normalize --no-guard --guard\n"
        "  --summary --reset-summary --no-obj-cache --obj-cache-limit-mb N\n"
        "  --obj-cache-limit-bytes N --obj-cache-dir PATH\n"
        "  --clear-env-prefix PREFIX --set-env KEY=VALUE --help\n"
        "\n"
        "Tool roles are read from build-manifest.json next to this driver (or derived\n"
        "from its own stem). CLI options and %s/%s/%s/%s env vars override discovery.\n"
        "Set %s=python to run the Python reference driver (compiler_driver.py) for\n"
        "parity/bisect; %s=native (the default) runs this driver. Set %s=0 to\n"
        "disable only the stat/mtime manifest shortcut, or %s=0 to disable the\n"
        "content-hash object cache. The resident warm-hit daemon starts automatically;\n"
        "set %s=0 to disable it.\n"
        "\n"
        "Reference implementation and full contract: scripts/compiler_driver.py and driver/DESIGN.md\n",
        tool_env::tool_name().c_str(), exe_env.c_str(), front_env.c_str(), front_cpu_env.c_str(),
        cl_env.c_str(), driver_env.c_str(), driver_env.c_str(), pp_env.c_str(), obj_env.c_str(),
        daemon_env.c_str());
    std::fflush(stdout);
}

static int maybe_run_python_driver(int argc, wchar_t** wargv, const std::string& root,
                                   const std::string& exe_dir) {
    const std::string driver_env = tool_env::env_name(tool_env::EnvVar::DRIVER);
    std::string mode = lower_ascii(trim_copy(tool_env::get_string(tool_env::EnvVar::DRIVER)));
    if (mode.empty() || mode == "native" || mode == "exe") return -1;
    if (!(mode == "python" || mode == "py" || mode == "oracle")) {
        std::fprintf(stderr,
                     "gpu2exe-driver: unknown %s value: %s (use native or python)\n",
                     driver_env.c_str(), mode.c_str());
        return 2;
    }
    std::vector<std::string> candidates;
    auto add_candidate = [&](const std::string& path) {
        if (path.empty()) return;
        for (const std::string& existing : candidates) {
            if (existing == path) return;
        }
        candidates.push_back(path);
    };
    add_candidate(join_path(exe_dir, "compiler_driver.py"));
    add_candidate(join_path(root, "compiler_driver.py"));
    add_candidate(join_path(join_path(root, "scripts"), "compiler_driver.py"));
    std::string script;
    for (const std::string& candidate : candidates) {
        if (file_exists(candidate)) {
            script = candidate;
            break;
        }
    }
    if (script.empty()) {
        std::fprintf(stderr,
                     "gpu2exe-driver: %s=python selected but compiler_driver.py was not found\n",
                     driver_env.c_str());
        return 1;
    }
    std::vector<std::string> cmd = tool_command(script);
    for (int i = 1; i < argc; ++i) cmd.push_back(utf8_from_wide(wargv[i]));
    RunResult result = run_tool(cmd, 1000000000.0);
    forward_cl_output(result);
    return result.rc;
}

int wmain(int argc, wchar_t** wargv) {
    if (argc == 2) {
        std::wstring arg = wargv[1];
        if (arg == L"--internal-daemon") return driver_daemon_server_main();
        if (arg == L"--internal-daemon-stop") return driver_daemon_stop();
        if (arg == L"--internal-daemon-status") return driver_daemon_status();
    }
    std::vector<std::string> argv;
    argv.reserve(argc > 1 ? static_cast<size_t>(argc - 1) : 0);
    for (int i = 1; i < argc; ++i) argv.push_back(utf8_from_wide(wargv[i]));
    // Apply --clear-env-prefix and --set-env before any tool_env, daemon, or
    // cache reads so ambient environment variables cannot leak into routing.
    std::vector<std::string> clear_env_prefixes;
    std::vector<std::pair<std::string, std::string>> set_env;
    try {
        collect_env_override_args(argv, clear_env_prefixes, set_env);
        if (!clear_env_prefixes.empty() || !set_env.empty()) {
            apply_env_overrides(clear_env_prefixes, set_env);
        }
    } catch (const DriverError& exc) {
        std::fprintf(stderr, "gpu2exe-driver: %s\n", exc.what());
        return 2;
    }
    std::string root = repo_root_from_exe();
    std::string exe_dir = exe_directory();
    int delegated = maybe_run_python_driver(argc, wargv, root, exe_dir);
    if (delegated >= 0) return delegated;
    bool has_batch_manifest = false;
    for (int i = 1; i < argc; ++i) {
        if (lower_ascii(utf8_from_wide(wargv[i])) == "--batch-manifest") {
            has_batch_manifest = true;
            break;
        }
    }
    // Negative means the daemon was not used (or explicitly declined), so the
    // normal in-process path below is safe; a post-send failure returns an error.
    // Batch manifests always use the parallel in-process path instead of the
    // single-TU resident daemon IPC hop.
    int daemon_rc = has_batch_manifest ? -1 : driver_daemon_try_client(argc, wargv);
    if (daemon_rc >= 0) return daemon_rc;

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
    if (opts.depfile.has_value() && opts.batch_manifest.has_value()) {
        std::fprintf(stderr,
                     "gpu2exe-driver: --depfile cannot be combined with --batch-manifest "
                     "(use per-entry \"depfile\")\n");
        return 2;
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
    std::vector<BatchTarget> batch_targets;
    if (opts.batch_manifest.has_value()) {
        try {
            batch_targets = load_batch_manifest(*opts.batch_manifest);
        } catch (const DriverError& exc) {
            std::fprintf(stderr, "gpu2exe-driver: %s\n", exc.what());
            return 2;
        }
    }
    if (cl_args.empty() && !opts.batch_manifest.has_value()) {
        std::fprintf(stderr, "gpu2exe-driver: no compiler arguments (use --help)\n");
        return 2;
    }

    ClInfo cl_info = parse_cl_args(cl_args);
    if (opts.batch_manifest.has_value()) {
        if (!cl_info.sources.empty()) {
            std::fprintf(stderr,
                         "gpu2exe-driver: --batch-manifest cannot be combined with source files\n");
            return 2;
        }
        cl_info.is_compile = true;
        cl_info.out_spec.reset();
    }
    if (opts.depfile.has_value() && cl_info.sources.size() != 1) {
        std::fprintf(stderr, "gpu2exe-driver: --depfile requires exactly one source file\n");
        return 2;
    }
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
    if (!opts.batch_manifest.has_value() && cl_info.sources.empty()) {
        std::fprintf(stderr, "gpu2exe-driver: no source files in compiler arguments\n");
        return 2;
    }
    std::vector<std::string> normalized_flags =
        normalize_cl_flags(cl_info.flags, opts.normalize_abi);
    ObjectCacheHook object_cache(opts, tools, normalized_flags, cl_info.show_includes);
    if (opts.batch_manifest.has_value()) {
        return compile_many_targets(batch_targets, cl_info, opts, tools, root, &object_cache);
    }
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
