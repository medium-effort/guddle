// Per-request CPU allocation arena for the resident front worker.
// Blocks are freed on reset so a worker can stay resident without retaining
// mutable per-TU tables. Snapshot cache data lives outside this arena.
#pragma once
#ifndef __CUDA_ARCH__
#include <cstddef>
#include <cstdlib>
#include <vector>

struct FrontArena {
    struct Block {
        void* ptr = nullptr;
        size_t bytes = 0;
    };
    std::vector<Block> blocks;
    size_t used = 0;
    size_t limit = 0; // bytes; 0 means unlimited

    explicit FrontArena(size_t limit_bytes = 0) : limit(limit_bytes) {}
    FrontArena(const FrontArena&) = delete;
    FrontArena& operator=(const FrontArena&) = delete;
    ~FrontArena() { clear(); }

    void* alloc(size_t bytes, bool zero) {
        if (bytes == 0) bytes = 1;
        if (limit && (used > limit || bytes > limit - used)) return nullptr;
        void* p = zero ? std::calloc(1, bytes) : std::malloc(bytes);
        if (!p) return nullptr;
        try {
            blocks.push_back(Block{ p, bytes });
        } catch (...) {
            std::free(p);
            throw;
        }
        used += bytes;
        return p;
    }

    void clear() {
        for (Block& b : blocks) std::free(b.ptr);
        blocks.clear();
        used = 0;
    }

    bool over_limit() const { return limit != 0 && used > limit; }
};
#endif
