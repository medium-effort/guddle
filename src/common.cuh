#pragma once
#include <cuda_runtime.h>
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <string>
#include <atomic>
#define CUDA_CHECK(call) do { \
    cudaError_t _err = (call); \
    if (_err != cudaSuccess) { \
        fprintf(stderr, "[CUDA ERROR] %s, line %d: %s (%d)\n", __func__, __LINE__, cudaGetErrorString(_err), (int)_err); \
        exit(1); \
    } \
} while (0)

// Stops the compile with an error and removes this run's (possibly empty or partial) output files.
// A program must never be missing code without the user being told.
// The host puts this byte in place of the # of an #error line, and of an #include whose file does not
// exist. Lines in an inactive #if disappear in the preprocessor; any mark that is left is an error.
static constexpr char LINE_MARK = '\x01';
[[noreturn]] void compile_fatal(const std::string& msg);
[[noreturn]] void compile_fatal_marked_line(const std::string& line); // starts with LINE_MARK
[[noreturn]] void compile_fatal_tu(uint32_t tu_in_wave, const std::string& msg); // names the source file

struct GpuDevInfo {
    int    sm_count;
    int    cc_major;
    int    cc_minor;
    size_t vram_bytes;
};

inline const GpuDevInfo& gpu_dev_info() {
    static GpuDevInfo info = []() {
        int dev = 0;
        cudaGetDevice(&dev);
        cudaDeviceProp p{};
        cudaGetDeviceProperties(&p, dev);
        return GpuDevInfo{
            p.multiProcessorCount > 0 ? p.multiProcessorCount : 40,
            p.major,
            p.minor,
            p.totalGlobalMem
        };
    }();
    return info;
}

template <typename KernelT>
inline void gpu_prefer_max_l1(KernelT kernel) {
    if (gpu_dev_info().cc_major >= 7) {
        cudaFuncSetAttribute((const void*)kernel,
            cudaFuncAttributePreferredSharedMemoryCarveout,
            cudaSharedmemCarveoutMaxL1);
    }
}

template <typename KernelT>
inline void gpu_set_smem_carveout(KernelT kernel, int percent) {
    if (gpu_dev_info().cc_major >= 7) {
        cudaFuncSetAttribute((const void*)kernel,
            cudaFuncAttributePreferredSharedMemoryCarveout,
            percent);
    }
}

__device__ __forceinline__ uint32_t gpu_warp_match_any(uint32_t mask, uint32_t value) {
#if defined(__CUDA_ARCH__) && __CUDA_ARCH__ >= 700
    return __match_any_sync(mask, value);
#else
    uint32_t out = 0u;
    #pragma unroll
    for (uint32_t src = 0u; src < 32u; src++) {
        uint32_t other = __shfl_sync(0xFFFFFFFFu, value, (int)src);
        if (other == value) out |= (1u << src);
    }
    return out & mask;
#endif
}

__device__ __forceinline__ void gpu_spin_backoff(uint32_t ns) {
#if defined(__CUDA_ARCH__) && __CUDA_ARCH__ >= 700
    __nanosleep(ns);
#else
    (void)ns;
    __threadfence_block();
#endif
}

// Dynamic VRAM budget: low-VRAM cards (<= 6 GiB) keep this process <= 2.5 GiB so the desktop
// has headroom; 8 GiB+ cards use up to 75% of device memory and are not artificially throttled.
inline std::atomic<size_t>& gpu_vram_tracked_counter() {
    static std::atomic<size_t> c{0};
    return c;
}
inline std::atomic<size_t>& gpu_vram_peak_counter() {
    static std::atomic<size_t> p{0};
    return p;
}
inline size_t gpu_vram_tracked_bytes() {
    return gpu_vram_tracked_counter().load(std::memory_order_relaxed);
}
inline size_t gpu_vram_peak_bytes() {
    return gpu_vram_peak_counter().load(std::memory_order_relaxed);
}
inline void gpu_vram_track_alloc(size_t bytes) {
    if (!bytes) return;
    size_t now = gpu_vram_tracked_counter().fetch_add(bytes, std::memory_order_relaxed) + bytes;
    size_t peak = gpu_vram_peak_counter().load(std::memory_order_relaxed);
    while (now > peak && !gpu_vram_peak_counter().compare_exchange_weak(peak, now, std::memory_order_relaxed)) {}
}
inline void gpu_vram_track_release(size_t bytes) {
    if (bytes) gpu_vram_tracked_counter().fetch_sub(bytes, std::memory_order_relaxed);
}

inline size_t gpu_vram_budget_bytes() {
    static size_t budget = []() -> size_t {
        size_t total = gpu_dev_info().vram_bytes;
        size_t free_b = 0, total_b = 0;
        if (cudaMemGetInfo(&free_b, &total_b) != cudaSuccess || total_b == 0) total_b = total;
        if (total_b <= (6ULL << 30)) {
            size_t cap = (5ULL << 29); // 2.5 GiB
            if (free_b > (256ULL << 20)) {
                size_t usable = free_b - (256ULL << 20);
                if (usable < cap) cap = usable;
            }
            if (cap < (256ULL << 20)) cap = (256ULL << 20);
            return cap;
        }
        size_t cap = (total_b * 3ULL) / 4ULL;
        if (free_b > (512ULL << 20)) {
            size_t usable = free_b - (512ULL << 20);
            if (usable < cap) cap = usable;
        }
        if (cap < (1ULL << 30)) cap = (1ULL << 30);
        return cap;
    }();
    return budget;
}

inline bool gpu_low_vram() {
    return gpu_dev_info().vram_bytes <= (6ULL << 30);
}

inline bool gpu_vram_grow_check(size_t extra_bytes, const char* what) {
    if (extra_bytes == 0) return true;
    size_t tracked = gpu_vram_tracked_bytes();
    size_t budget = gpu_vram_budget_bytes();
    bool over_budget = (extra_bytes > budget) || (tracked > budget - extra_bytes);
    size_t free_b = 0, total_b = 0;
    bool have_info = (cudaMemGetInfo(&free_b, &total_b) == cudaSuccess && total_b != 0);
    bool low_vram_card = have_info && total_b <= (6ULL << 30);
    // On low-VRAM WDDM cards let the driver fall back to shared memory for concurrent processes;
    // the per-process budget above still keeps a single compile within 2.5 GiB.
    bool over_free = have_info && !low_vram_card && (free_b < extra_bytes + (256ULL << 20));
    if (over_budget || over_free) {
        char msg[384];
        if (over_budget) {
            snprintf(msg, sizeof(msg),
                     "GPU VRAM budget exceeded while growing %s (need %.1f MiB, tracked %.1f MiB, budget %.0f MiB); compile fewer files per wave (lower --batch-size)",
                     what, extra_bytes / 1048576.0, tracked / 1048576.0, budget / 1048576.0);
        } else {
            snprintf(msg, sizeof(msg),
                     "GPU VRAM exhausted while growing %s (need %.1f MiB, free %.1f MiB, budget %.0f MiB); compile fewer files per wave (lower --batch-size)",
                     what, extra_bytes / 1048576.0, free_b / 1048576.0, budget / 1048576.0);
        }
        compile_fatal(msg);
        return false;
    }
    return true;
}

inline bool gpu_vram_under_pressure(size_t extra_bytes = 0) {
    size_t free_b = 0, total_b = 0;
    bool have_info = (cudaMemGetInfo(&free_b, &total_b) == cudaSuccess && total_b != 0);
    if (have_info) {
        size_t safety = (total_b <= (6ULL << 30)) ? (192ULL << 20) : (384ULL << 20);
        if (free_b < safety) return true;
    }
    size_t budget = gpu_vram_budget_bytes();
    size_t high_water = budget - budget / 4; // release at 75% of budget
    size_t tracked = gpu_vram_tracked_bytes();
    return tracked + extra_bytes > high_water;
}

// ============================================================
// Architecture Selection
// ============================================================
enum GpuArchMode : int {
    ARCH_A_TU_THREAD    = 0, // 1 TU per CUDA thread (naive SIMT baseline)
    ARCH_B_TU_WARP      = 1, // 1 TU per CUDA warp (warp-cooperative lex + sym)
    ARCH_C_FUNC_DIRECT  = 2, // Data-Parallel DFA Lexer + Structural Index + Length-Sorted 1-Thread-per-Func Direct Codegen
    ARCH_D_IR_PIPELINE  = 3, // Data-Parallel Frontend + Multi-Kernel IR (Parse->3AC IR, GPU Opt+RegAlloc, Parallel x86 Lower, Parallel ELF)
};

// Codegen / ABI compile flags (passed via CLI -> TuEnv::compile_flags)
enum CompileFlags : uint32_t {
    CF_NONE          = 0,
    CF_KERNEL_MODEL  = 1u << 0, // -mcmodel=kernel / -fno-PIE: direct RIP-rel PC32 (no GOTPCREL)
    CF_NO_SSE        = 1u << 1, // -mno-sse / -mno-sse2: never save XMM regs in variadic prologues!
    CF_UNSIGNED_CHAR = 1u << 2, // -funsigned-char: plain `char` is unsigned
};

// ============================================================
// Device utility functions
// ============================================================
__host__ __device__ __forceinline__ uint64_t fnv1a_hash(const char* s, uint32_t len) {
    uint64_t h = 14695981039346656037ULL;
    for (uint32_t i = 0; i < len; i++) {
        h ^= (uint8_t)s[i];
        h *= 1099511628211ULL;
    }
    return h ? h : 1ULL;
}

__host__ __device__ __forceinline__ bool dev_streq(const char* a, uint32_t alen, const char* b, uint32_t blen) {
    if (alen != blen) return false;
    for (uint32_t i = 0; i < alen; i++) {
        if (a[i] != b[i]) return false;
    }
    return true;
}

__host__ __device__ __forceinline__ bool dev_streq_cstr(const char* a, uint32_t alen, const char* cstr) {
    uint32_t i = 0;
    for (; i < alen; i++) {
        if (cstr[i] == '\0' || a[i] != cstr[i]) return false;
    }
    return cstr[i] == '\0';
}

__host__ __device__ __forceinline__ uint32_t dev_strlen(const char* s) {
    uint32_t n = 0;
    while (s[n]) n++;
    return n;
}

// Stands before a name that the preprocessor may not expand any more, because the name appeared while its own macro
// was being expanded (`#define x (p->x)`). It counts as a letter, so that `<mark>x` is a name that is no macro.
static constexpr char NO_EXPAND_MARK = '\2';

__host__ __device__ __forceinline__ bool is_ident_start_ch(unsigned char c) {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || c == '$' || c == (unsigned char)NO_EXPAND_MARK;
}

__host__ __device__ __forceinline__ bool is_ident_cont_ch(unsigned char c) {
    return is_ident_start_ch(c) || (c >= '0' && c <= '9');
}

__host__ __device__ __forceinline__ bool is_digit_ch(unsigned char c) {
    return (c >= '0' && c <= '9');
}

__host__ __device__ __forceinline__ bool is_xdigit_ch(unsigned char c) {
    return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
}

__host__ __device__ __forceinline__ bool is_space_ch(unsigned char c) {
    return c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\f' || c == '\v';
}

__host__ __device__ __forceinline__ int decode_escape_char(const char* s, uint32_t& i, uint32_t end) {
    if (i >= end) return 0;
    char c = s[i++];
    switch (c) {
        case 'a': return '\a';
        case 'b': return '\b';
        case 'f': return '\f';
        case 'n': return '\n';
        case 'r': return '\r';
        case 't': return '\t';
        case 'v': return '\v';
        case '\\': return '\\';
        case '\'': return '\'';
        case '"': return '"';
        case '?': return '?';
        case 'e': return 27;
        case 'x': {
            int val = 0;
            while (i < end && is_xdigit_ch((unsigned char)s[i])) {
                char d = s[i++];
                int v = (d >= '0' && d <= '9') ? (d - '0') :
                        (d >= 'a' && d <= 'f') ? (d - 'a' + 10) : (d - 'A' + 10);
                val = (val << 4) | v;
            }
            return val;
        }
        default:
            if (c >= '0' && c <= '7') {
                int val = c - '0';
                for (int k = 0; k < 2 && i < end && s[i] >= '0' && s[i] <= '7'; k++) {
                    val = (val << 3) | (s[i++] - '0');
                }
                return val;
            }
            return (unsigned char)c;
    }
}

// Decodes one character of an L"..." / L'...' literal (UTF-8 source) to UTF-16.
// Returns the number of units written to `out`: 1, or 2 for a surrogate pair.
static __host__ __device__ inline uint32_t decode_wide_char(const char* s, uint32_t& i, uint32_t end, uint16_t out[2]) {
    uint32_t cp = (unsigned char)s[i++];
    if (cp == '\\' && i < end) {
        if (s[i] != 'u' && s[i] != 'U') {
            out[0] = (uint16_t)decode_escape_char(s, i, end);
            return 1;
        }
        uint32_t digits = (s[i++] == 'u') ? 4u : 8u;
        cp = 0;
        for (uint32_t k = 0; k < digits && i < end && is_xdigit_ch((unsigned char)s[i]); k++) {
            char d = s[i++];
            cp = (cp << 4) | (uint32_t)((d <= '9') ? (d - '0') : ((d | 32) - 'a' + 10));
        }
    } else if (cp >= 0xC0u) {
        uint32_t extra = (cp >= 0xF0u) ? 3u : ((cp >= 0xE0u) ? 2u : 1u);
        uint32_t v = cp & (0x3Fu >> extra);
        uint32_t k = 0;
        while (k < extra && i + k < end && ((unsigned char)s[i + k] & 0xC0u) == 0x80u) { v = (v << 6) | ((unsigned char)s[i + k] & 0x3Fu); k++; }
        if (k == extra) { cp = v; i += extra; } // otherwise not UTF-8: keep the byte
    }
    if (cp < 0x10000u) { out[0] = (uint16_t)cp; return 1; }
    cp -= 0x10000u;
    out[0] = (uint16_t)(0xD800u | ((cp >> 10) & 0x3FFu));
    out[1] = (uint16_t)(0xDC00u | (cp & 0x3FFu));
    return 2;
}

// Value of a character constant; `s` includes the quotes and an `L` prefix if `wide`.
static __host__ __device__ inline uint64_t decode_char_literal(const char* s, uint32_t len, bool wide) {
    uint32_t i = wide ? 2u : 1u;
    const uint32_t end = (len > 0) ? (len - 1u) : 0u;
    if (wide) {
        uint16_t u[2] = {0, 0};
        if (i < end) decode_wide_char(s, i, end, u);
        return u[0];
    }
    uint32_t ch = 0, n = 0;
    while (i < end) {
        int c = (s[i] == '\\') ? (i++, decode_escape_char(s, i, end)) : (unsigned char)s[i++];
        ch = (ch << 8) | (uint32_t)(c & 0xFF);
        n++;
    }
    // `char` is signed: '\xff' is -1
    return (uint64_t)(int64_t)((n == 1) ? (int32_t)(int8_t)ch : (int32_t)ch);
}

// ============================================================
// Token Kinds (C99 + essential glibc/GNU compatibility tokens)
// ============================================================
enum TokKind : uint8_t {
    TK_EOF = 0,
    TK_IDENT,
    TK_INT,
    TK_FLOAT,
    TK_STR,
    TK_CHAR,

    // C99 Keywords
    TK_AUTO,
    TK_BOOL,        // _Bool
    TK_BREAK,
    TK_CASE,
    TK_CHAR_KW,
    TK_COMPLEX,     // _Complex
    TK_CONST,
    TK_CONTINUE,
    TK_DEFAULT,
    TK_DO,
    TK_DOUBLE,
    TK_ELSE,
    TK_ENUM,
    TK_EXTERN,
    TK_FLOAT_KW,
    TK_FOR,
    TK_GOTO,
    TK_IF,
    TK_INLINE,
    TK_INT_KW,
    TK_LONG,
    TK_REGISTER,
    TK_RESTRICT,
    TK_RETURN,
    TK_SHORT,
    TK_SIGNED,
    TK_SIZEOF,
    TK_STATIC,
    TK_STRUCT,
    TK_SWITCH,
    TK_TYPEDEF,
    TK_UNION,
    TK_UNSIGNED,
    TK_VOID,
    TK_VOLATILE,
    TK_WHILE,

    // Essential GNU / C11 / glibc keywords
    TK_ATTRIBUTE,      // __attribute__
    TK_EXTENSION,      // __extension__
    TK_ASM,            // __asm__ / __asm / asm
    TK_TYPEOF,         // __typeof__ / typeof
    TK_ALIGNOF,        // __alignof__ / _Alignof
    TK_ALIGNAS,        // _Alignas
    TK_STATIC_ASSERT,  // _Static_assert
    TK_NORETURN,       // _Noreturn
    TK_THREAD,         // __thread / _Thread_local
    TK_ATOMIC,         // _Atomic
    TK_BUILTIN_VA_LIST,
    TK_BUILTIN_VA_START,
    TK_BUILTIN_VA_ARG,
    TK_BUILTIN_VA_END,
    TK_BUILTIN_VA_COPY,
    TK_BUILTIN_OFFSETOF,
    TK_BUILTIN_EXPECT,
    TK_BUILTIN_CONSTANT_P,
    TK_BUILTIN_UNREACHABLE,
    TK_BUILTIN_BSWAP16,
    TK_BUILTIN_BSWAP32,
    TK_BUILTIN_BSWAP64,
    TK_BUILTIN_CLZ,
    TK_BUILTIN_CLZLL,
    TK_BUILTIN_CTZ,
    TK_BUILTIN_CTZLL,
    TK_BUILTIN_POPCOUNT,
    TK_BUILTIN_POPCOUNTLL,
    TK_BUILTIN_INF,
    TK_BUILTIN_NAN,
    TK_GENERIC,             // _Generic
    TK_AUTO_TYPE,           // __auto_type
    TK_BUILTIN_CHOOSE_EXPR, // __builtin_choose_expr
    TK_BUILTIN_TYPES_COMPAT,// __builtin_types_compatible_p
    TK_BUILTIN_TRAP,        // __builtin_trap
    TK_BUILTIN_PREFETCH,    // __builtin_prefetch
    TK_BUILTIN_EXTRACT_RET, // __builtin_extract_return_addr
    TK_BUILTIN_FFS,         // __builtin_ffs
    TK_BUILTIN_FFSLL,       // __builtin_ffsl / __builtin_ffsll
    TK_BUILTIN_OBJ_SIZE,    // __builtin_object_size / __builtin_dynamic_object_size
    TK_BUILTIN_RET_ADDR,    // __builtin_return_address
    TK_BUILTIN_FRAME_ADDR,  // __builtin_frame_address
    TK_BUILTIN_MEMCPY,      // __builtin_memcpy
    TK_BUILTIN_MEMSET,      // __builtin_memset
    TK_BUILTIN_MEMMOVE,     // __builtin_memmove
    TK_BUILTIN_MEMCMP,      // __builtin_memcmp
    TK_BUILTIN_STRLEN,      // __builtin_strlen
    TK_BUILTIN_ADD_OVF,     // __builtin_add_overflow
    TK_BUILTIN_SUB_OVF,     // __builtin_sub_overflow
    TK_BUILTIN_MUL_OVF,     // __builtin_mul_overflow
    TK_BUILTIN_ALLOCA,      // __builtin_alloca / __builtin_alloca_uninitialized
    TK_INT128,         // __int128
    TK_FLOAT32,        // _Float32
    TK_FLOAT64,        // _Float64
    TK_FLOAT32X,       // _Float32x
    TK_FLOAT64X,       // _Float64x

    // Punctuators & Operators
    TK_LPAREN,      // (
    TK_RPAREN,      // )
    TK_LBRACK,      // [
    TK_RBRACK,      // ]
    TK_LBRACE,      // {
    TK_RBRACE,      // }
    TK_DOT,         // .
    TK_ARROW,       // ->
    TK_INC,         // ++
    TK_DEC,         // --
    TK_AMP,         // &
    TK_STAR,        // *
    TK_PLUS,        // +
    TK_MINUS,       // -
    TK_TILDE,       // ~
    TK_BANG,        // !
    TK_SLASH,       // /
    TK_PERCENT,     // %
    TK_SHL,         // <<
    TK_SHR,         // >>
    TK_LT,          // <
    TK_GT,          // >
    TK_LE,          // <=
    TK_GE,          // >=
    TK_EQ,          // ==
    TK_NE,          // !=
    TK_CARET,       // ^
    TK_PIPE,        // |
    TK_LAND,        // &&
    TK_LOR,         // ||
    TK_QUEST,       // ?
    TK_COLON,       // :
    TK_SEMI,        // ;
    TK_ELLIPSIS,    // ...
    TK_ASSIGN,      // =
    TK_MUL_ASSIGN,  // *=
    TK_DIV_ASSIGN,  // /=
    TK_MOD_ASSIGN,  // %=
    TK_ADD_ASSIGN,  // +=
    TK_SUB_ASSIGN,  // -=
    TK_SHL_ASSIGN,  // <<=
    TK_SHR_ASSIGN,  // >>=
    TK_AND_ASSIGN,  // &=
    TK_XOR_ASSIGN,  // ^=
    TK_OR_ASSIGN,   // |=
    TK_COMMA,       // ,
    TK_HASH,        // #
    TK_HASHHASH,    // ##

    TK_BAD,         // a character C does not have, or a line marked by the host (LINE_MARK)

    TK_COUNT
};

// Token flags
enum TokFlags : uint16_t {
    TF_NONE     = 0,
    TF_UNSIGNED = 1 << 0,
    TF_LONG     = 1 << 1,
    TF_LLONG    = 1 << 2,
    TF_FLOAT32  = 1 << 3,
    TF_LDOUBLE  = 1 << 4,
    TF_WIDE     = 1 << 5,
    TF_HEX      = 1 << 6,
    TF_VOLATILE = 1 << 7,  // in or right after a statement that may use volatile memory (volatile_names.cu)
};

// ============================================================
// GPU-Resident Virtual File System (VFS)
// ============================================================
struct VfsFileEntry {
    uint32_t path_off;      // offset in vfs_paths
    uint32_t path_len;
    uint32_t dir_off;       // parent directory offset in vfs_paths
    uint32_t dir_len;
    uint32_t data_off;      // offset in vfs_data (NUL-terminated)
    uint32_t data_len;
    uint64_t path_hash;     // hash of canonical path
    int32_t  include_dir_id;// which -I index it came from (-1 if local)
    uint64_t guard_hash;    // 0 if no simple #ifndef GUARD, else FNV-1a of GUARD macro
    uint32_t guard_off;     // offset in vfs_paths
    uint32_t guard_len;
};

struct VfsLookupSlot {
    uint64_t key_hash;      // hash of lookup key (full path or "dir_idx:rel_path")
    uint32_t key_off;       // offset in vfs_keys
    uint32_t key_len;
    int32_t  file_id;       // -1 if empty
};

struct GpuVfs {
    char*          d_data;          // all unique file contents concatenated
    uint32_t       data_size;
    char*          d_paths;         // all file paths
    uint32_t       paths_size;
    VfsFileEntry*  d_files;
    uint32_t       num_files;

    // Open-addressing hash table mapping canonical path -> file_id
    VfsLookupSlot* d_hash;
    char*          d_keys;
    uint32_t       hash_cap;        // power of 2

    // Search paths (in priority order: -I dirs, builtin include/, /usr/include/x86_64-linux-gnu, /usr/include)
    uint32_t*      d_inc_off;
    uint32_t*      d_inc_len;
    uint32_t       num_inc_dirs;

    // CLI -D predefined macros buffer (already formatted as "#define NAME VAL\n")
    char*          d_predefs;
    uint32_t       predefs_len;

    // CLI -include forced header file IDs (processed before every TU)
    int32_t        force_inc_fids[8];
    uint32_t       num_force_inc;
};

// ============================================================
// Translation Unit (TU) Descriptor & SoA Token Stream
// ============================================================
struct TuDesc {
    uint32_t tu_id;
    int32_t  vfs_file_id;
    uint32_t pp_off;        // offset in d_pp_buf
    uint32_t pp_len;        // preprocessed byte length
    uint32_t tok_start;     // start index in global SoA token arrays
    uint32_t tok_count;     // number of tokens in this TU (including trailing TK_EOF)
    uint32_t func_start;    // start index in global function job list
    uint32_t func_count;    // number of defined functions in this TU
    int32_t  error_code;    // 0 if ok
    uint32_t error_line;
    char     error_msg[128];
};

struct TokenStreamSoA {
    char*     d_src;        // contiguous preprocessed source buffer for all TUs
    uint32_t  src_size;
    uint32_t  src_cap;
    uint8_t*  d_kind;       // [total_tokens]
    uint32_t* d_off;        // [total_tokens] byte offset in d_src
    uint32_t* d_len;        // [total_tokens] byte length
    uint64_t* d_val;        // [total_tokens] hash / int val / double bits
    uint16_t* d_flags;      // [total_tokens]
    uint32_t* d_match;      // [total_tokens] matching brace/paren/bracket index (UINT32_MAX if none)
    int32_t*  d_depth;      // [total_tokens] brace depth
    uint32_t* d_line;       // [total_tokens] line number within TU
    uint32_t  total_tokens;
    uint32_t  cap_tokens;
};

// Stops the compile at characters that C does not have, marked lines and unbalanced braces.
void check_tokens(const TokenStreamSoA& ts, const TuDesc* d_tus, uint32_t num_tus, bool shared_headers);

// ============================================================
// Function Compilation Job (Phase 3 -> Phase 4/5)
// ============================================================
struct FuncJob {
    uint32_t tu_id;
    uint32_t sym_id;        // symbol index in TU's symbol table
    uint32_t type_id;       // function TypeId in TU's type pool
    uint32_t body_start;    // global token index of '{'
    uint32_t body_end;      // global token index of matching '}'
    uint32_t tok_len;       // body_end - body_start + 1 (used for length-sorted scheduling!)
    uint32_t code_off;      // byte offset in function code arena
    uint32_t code_len;      // generated x86-64 machine code bytes
    uint32_t reloc_off;     // start index in reloc arena
    uint32_t reloc_count;   // number of relocations emitted
    uint32_t text_sec_off;  // final offset inside TU's .text section (after prefix sum)
    int32_t  error_code;
    uint32_t func_flags;    // bit 0: static inline candidate for dead-function elimination
};
// FuncJob::func_flags, set by find_volatile()
constexpr uint32_t FJ_VOLATILE       = 4096u; // any memory this function uses may be volatile
constexpr uint32_t FJ_VOLATILE_PARTS = 8192u; // only in the statements with TF_VOLATILE

// ============================================================
// Per-Stage Timing Profile
// ============================================================
struct CompileProfile {
    double host_vfs_ms;
    double h2d_ms;
    double gpu_preprocess_ms;
    double gpu_lex_dfa_ms;
    double gpu_lex_tok_ms;
    double gpu_struct_idx_ms;
    double gpu_decl_pass_ms;
    double gpu_func_sort_ms;
    double gpu_func_parse_ir_ms;   // Arch D stage 1 (or Arch C combined codegen)
    double gpu_ir_opt_regalloc_ms; // Arch D stage 2
    double gpu_x86_lower_ms;       // Arch D stage 3
    double gpu_elf_build_ms;
    double d2h_ms;
    double host_write_ms;
    double total_wall_ms;
    uint32_t total_tus;
    uint32_t total_funcs;
    uint32_t total_tokens;
    uint64_t total_pp_bytes;
    uint64_t total_code_bytes;
};

// ============================================================
// Shared 9-State Lexical DFA Monoid (used by Preprocessor & Lexer)
// ============================================================
enum LexDfaState : uint8_t {
    S_CODE  = 0,
    S_LCOM  = 1,
    S_BCOM  = 2,
    S_STR   = 3,
    S_STR_E = 4,
    S_CHR   = 5,
    S_CHR_E = 6,
    S_SLASH = 7,
    S_BSTAR = 8
};

static constexpr uint64_t DFA_IDENTITY = 0x0876543210ULL;

__device__ __forceinline__ uint64_t dfa_pack(
    uint64_t s0, uint64_t s1, uint64_t s2, uint64_t s3,
    uint64_t s4, uint64_t s5, uint64_t s6, uint64_t s7, uint64_t s8)
{
    return (s0) | (s1<<4) | (s2<<8) | (s3<<12) | (s4<<16) | (s5<<20) | (s6<<24) | (s7<<28) | (s8<<32);
}

__device__ __forceinline__ uint64_t dfa_char_trans(unsigned char c) {
    switch (c) {
        case '/':  return dfa_pack(S_SLASH, S_LCOM, S_BCOM, S_STR, S_STR, S_CHR, S_CHR, S_LCOM, S_CODE);
        case '*':  return dfa_pack(S_CODE,  S_LCOM, S_BSTAR, S_STR, S_STR, S_CHR, S_CHR, S_BCOM, S_BSTAR);
        case '"':  return dfa_pack(S_STR,   S_LCOM, S_BCOM, S_CODE, S_STR, S_CHR, S_CHR, S_STR,  S_BCOM);
        case '\'': return dfa_pack(S_CHR,   S_LCOM, S_BCOM, S_STR,  S_STR, S_CODE, S_CHR, S_CHR, S_BCOM);
        case '\\': return dfa_pack(S_CODE,  S_LCOM, S_BCOM, S_STR_E, S_STR, S_CHR_E, S_CHR, S_CODE, S_BCOM);
        case '\n': return dfa_pack(S_CODE,  S_CODE, S_BCOM, S_CODE, S_STR, S_CODE, S_CHR, S_CODE, S_BCOM);
        case '\0': return dfa_pack(S_CODE,  S_CODE, S_CODE, S_CODE, S_CODE, S_CODE, S_CODE, S_CODE, S_CODE);
        default:   return dfa_pack(S_CODE,  S_LCOM, S_BCOM, S_STR,  S_STR, S_CHR,  S_CHR, S_CODE, S_BCOM);
    }
}

struct DfaComposeOp {
    __device__ __forceinline__ uint64_t operator()(const uint64_t& f, const uint64_t& g) const {
        uint64_t r = 0;
        #pragma unroll
        for (int s = 0; s < 9; s++) {
            uint32_t mid = (uint32_t)((f >> (s * 4)) & 0xFULL);
            uint64_t dst = (g >> (mid * 4)) & 0xFULL;
            r |= (dst << (s * 4));
        }
        return r;
    }
};

__device__ __forceinline__ uint8_t dfa_apply(uint64_t f, uint8_t st) {
    return (uint8_t)((f >> (st * 4)) & 0xFULL);
}
