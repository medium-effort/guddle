#pragma once

#include <string>

namespace drv {

struct CoffCheck {
    bool ok = false;
    std::string reason;
    long long size = 0;
};

CoffCheck coff_check(const std::string& path);

}  // namespace drv
