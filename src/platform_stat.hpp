#pragma once
#include <stdint.h>

// File information for the Windows part of platform.hpp; implemented in host_server.cpp.
struct PlatStat {
    bool     dir;
    uint32_t dev;
    uint64_t ino;
    int64_t  size;
    int64_t  mtime_sec;
    long     mtime_nsec;
};
bool plat_stat_path(const char* path, PlatStat* out);
bool plat_stat_fd(int fd, PlatStat* out);
