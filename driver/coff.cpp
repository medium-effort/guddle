#include "coff.h"

#include <cstdint>

#include "util.h"

namespace drv {

static uint32_t le32(const std::string& s, size_t off) {
    return static_cast<uint32_t>(static_cast<unsigned char>(s[off])) |
           (static_cast<uint32_t>(static_cast<unsigned char>(s[off + 1])) << 8) |
           (static_cast<uint32_t>(static_cast<unsigned char>(s[off + 2])) << 16) |
           (static_cast<uint32_t>(static_cast<unsigned char>(s[off + 3])) << 24);
}

static uint16_t le16(const std::string& s, size_t off) {
    return static_cast<uint16_t>(static_cast<unsigned char>(s[off]) |
                                 (static_cast<unsigned char>(s[off + 1]) << 8));
}

CoffCheck coff_check(const std::string& path) {
    CoffCheck result;
    long long size = file_size(path);
    if (size < 0) return {false, "gpu2exe_no_object", 0};
    result.size = size;
    if (size <= 0) return {false, "gpu2exe_no_object", size};
    auto header_opt = read_prefix_bytes(path, 20, 0);
    if (!header_opt) return {false, "gpu2exe_no_object", size};
    const std::string& header = *header_opt;
    if (header.size() < 20) return {false, "bad_coff_magic", size};
    uint16_t machine = le16(header, 0);
    uint16_t sections = le16(header, 2);
    uint32_t symptr = le32(header, 8);
    uint32_t symbols = le32(header, 12);
    if (machine != 0x8664) return {false, "bad_coff_magic", size};
    if (sections == 0 || symbols == 0) return {false, "empty_object", size};
    auto table_opt = read_prefix_bytes(path, static_cast<uint64_t>(40) * sections, 20);
    if (!table_opt) return {false, "gpu2exe_no_object", size};
    const std::string& table = *table_opt;
    if (table.size() < static_cast<size_t>(40) * sections) {
        return {false, "truncated_object", size};
    }
    unsigned long long raw_payload = 0;
    for (uint16_t i = 0; i < sections; ++i) {
        size_t base = static_cast<size_t>(40) * i;
        uint32_t raw_size = le32(table, base + 16);
        uint32_t raw_ptr = le32(table, base + 20);
        if (raw_size &&
            static_cast<unsigned long long>(raw_ptr) + raw_size <=
                static_cast<unsigned long long>(size)) {
            raw_payload += raw_size;
        }
    }
    if (raw_payload == 0) return {false, "empty_object", size};
    if (symptr == 0 ||
        static_cast<unsigned long long>(symptr) + 18ULL * symbols >
            static_cast<unsigned long long>(size)) {
        return {false, "truncated_object", size};
    }
    return {true, "", size};
}

}  // namespace drv
