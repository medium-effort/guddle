#pragma once
#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

namespace host_coff {
// Converts an ELF64 relocatable object built on the GPU into a Windows COFF object.
bool elf_to_coff(const uint8_t* elf, size_t size, std::vector<uint8_t>& out, std::string& err);
}
