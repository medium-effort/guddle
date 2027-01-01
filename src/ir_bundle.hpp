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

bool ir_bundle_compile_file(const std::string& path, std::vector<uint8_t>& elf_out,
                            std::string& err, IrBundleWorkspace* workspace = nullptr);
