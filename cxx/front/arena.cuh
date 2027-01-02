// Persistent chunked CPU arena for the resident front worker.
//
// A worker keeps its chunks across requests. Between requests reset() rewinds
// every chunk watermark; allocations that require zeroed memory explicitly
// clear the dirty prefix of their range on reuse, while append-only records can
// opt out of zeroing with zero=false. Chunks are initially calloc'd so bytes
// beyond a chunk's dirty high-water mark are still known zero. trim_to() releases
// trailing idle chunks when the retained capacity exceeds a cap.
#pragma once
#ifndef __CUDA_ARCH__
#include <cstddef>
#include <cstdlib>
#include <cstring>
#include <vector>

struct FrontArena {
    struct Chunk {
        unsigned char* data = nullptr;
        size_t capacity = 0;
        size_t cursor = 0;
        size_t high_water = 0;
    };
    static constexpr size_t kSmallChunk = 4u * 1024u * 1024u;

    std::vector<Chunk> chunks;
    size_t active = 0;
    size_t used = 0;
    size_t peak_used = 0;
    size_t limit = 0; // logical bytes per request; 0 means unlimited

    explicit FrontArena(size_t limit_bytes = 0) : limit(limit_bytes) {}
    FrontArena(const FrontArena&) = delete;
    FrontArena& operator=(const FrontArena&) = delete;
    ~FrontArena() { clear(); }

    void* alloc(size_t bytes, bool zero) {
        if (bytes == 0) bytes = 1;
        if (bytes > static_cast<size_t>(-1) - 15u) return nullptr;
        const size_t rounded = (bytes + 15u) & ~static_cast<size_t>(15u);
        if (limit && (used > limit || rounded > limit - used)) return nullptr;

        size_t idx = active;
        while (idx < chunks.size() &&
               chunks[idx].capacity - chunks[idx].cursor < rounded) {
            idx++;
        }
        if (idx == chunks.size()) {
            const size_t cap = rounded > kSmallChunk ? rounded : kSmallChunk;
            void* mem = std::calloc(1, cap);
            if (!mem) return nullptr;
            try {
                chunks.push_back(Chunk{ static_cast<unsigned char*>(mem), cap, 0, 0 });
            } catch (...) {
                std::free(mem);
                throw;
            }
            idx = chunks.size() - 1;
        }
        active = idx;
        Chunk& c = chunks[active];
        unsigned char* p = c.data + c.cursor;
        const size_t end = c.cursor + rounded;
        if (zero && c.cursor < c.high_water) {
            const size_t zero_end = end < c.high_water ? end : c.high_water;
            if (c.cursor < zero_end) std::memset(p, 0, zero_end - c.cursor);
        }
        c.cursor = end;
        if (c.cursor > c.high_water) c.high_water = c.cursor;
        used += rounded;
        if (used > peak_used) peak_used = used;
        return p;
    }

    // Rewind all chunk watermarks for the next request. Memory stays mapped so
    // touched pages are reused instead of faulted again.
    void reset() {
        for (Chunk& c : chunks) c.cursor = 0;
        active = 0;
        used = 0;
    }

    // Release trailing chunks (and all chunks when keep_capacity == 0). Only
    // call after reset() so no live allocation is dropped.
    void trim_to(size_t keep_capacity) {
        if (used != 0) return;
        size_t total = capacity();
        while (!chunks.empty() && total > keep_capacity) {
            Chunk& back = chunks.back();
            if (back.cursor != 0) break;
            total -= back.capacity;
            std::free(back.data);
            chunks.pop_back();
        }
        if (active > chunks.size()) active = chunks.size();
    }

    void clear() {
        for (Chunk& c : chunks) std::free(c.data);
        chunks.clear();
        active = 0;
        used = 0;
        peak_used = 0;
    }

    size_t capacity() const {
        size_t total = 0;
        for (const Chunk& c : chunks) total += c.capacity;
        return total;
    }

    size_t dirty_high_water() const {
        size_t total = 0;
        for (const Chunk& c : chunks) total += c.high_water;
        return total;
    }

    bool over_limit() const { return limit != 0 && used > limit; }
};
#endif
