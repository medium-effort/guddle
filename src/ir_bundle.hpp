// Direct C++ IR bundle bridge (opt-in Phase 3B pipeline).
// Loads a binary bundle produced by `front --ir-bundle`, runs the existing GPU
// optimizer and x86-64 lowering (optimize.cu / gpu_x86_enc.cuh), and returns an
// ELF64 relocatable object ready for host_coff::elf_to_coff.
#pragma once
#include <cstdint>
#include <string>
#include <vector>

bool ir_bundle_compile_file(const std::string& path, std::vector<uint8_t>& elf_out, std::string& err);
