// Direct C++ IR bundle bridge (opt-in Phase 3B pipeline).
// Loads a binary bundle produced by `front --ir-bundle`, runs the existing GPU
// optimizer and x86-64 lowering (optimize.cu / gpu_x86_enc.cuh), and returns an
// ELF64 relocatable object ready for host_coff::elf_to_coff.
#pragma once
#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

// Reusable high-water GPU buffers for repeated direct-IR bundle compiles.
// A local workspace (or workspace == nullptr) frees its buffers when the compile
// returns; a long-lived owner such as the resident gpu2exe daemon keeps them
// allocated between --from-ir requests.
struct IrBundleWorkspace {
    struct Impl;
    Impl* impl = nullptr;
    IrBundleWorkspace() = default;
    ~IrBundleWorkspace();
    IrBundleWorkspace(const IrBundleWorkspace&) = delete;
    IrBundleWorkspace& operator=(const IrBundleWorkspace&) = delete;
    void release();
};

// Host-only bounded memo for compiled weak/COMDAT functions. The resident daemon keeps one
// instance for its lifetime; entries are evicted on byte/entry limits and cleared on process exit.
struct IrBundleMemo {
    struct Impl;
    Impl* impl = nullptr;
    IrBundleMemo();
    ~IrBundleMemo();
    IrBundleMemo(const IrBundleMemo&) = delete;
    IrBundleMemo& operator=(const IrBundleMemo&) = delete;
    void clear();
    bool enabled() const;
};

bool ir_bundle_compile_file(const std::string& path, std::vector<uint8_t>& elf_out,
                            std::string& err, IrBundleWorkspace* workspace = nullptr,
                            IrBundleMemo* memo = nullptr);

// Compile several bundles in one GPU optimize/lower wave and split the results back into one ELF
// per input. errs_out[i] is non-empty for a per-bundle parse/lowering/COFF error. Returns false
// only when the whole wave failed (for example CUDA or workspace allocation failure); per-bundle
// errors still leave the other bundles usable.
bool ir_bundle_compile_files(const std::vector<std::string>& paths,
                             std::vector<std::vector<uint8_t>>& elf_outs,
                             std::vector<std::string>& errs_out,
                             IrBundleWorkspace* workspace = nullptr,
                             IrBundleMemo* memo = nullptr);
