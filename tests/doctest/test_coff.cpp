#include "doctest.h"
#include "coff.h"
#include "host_coff.hpp"
#include <fstream>
#include <string>
#include <vector>

TEST_CASE("coff_check rejects bad magic") {
    std::string path = "bad_magic.obj";
    std::ofstream f(path, std::ios::binary);
    f << "not coff";
    f.close();
    auto r = drv::coff_check(path);
    CHECK_FALSE(r.ok);
}

TEST_CASE("host_coff rejects non-ELF") {
    std::vector<uint8_t> data(64, 0);
    std::vector<uint8_t> out;
    std::string err;
    CHECK_FALSE(host_coff::elf_to_coff(data.data(), data.size(), out, err));
}