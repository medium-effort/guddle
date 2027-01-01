#ifndef _GPUCC_STDATOMIC_H
#define _GPUCC_STDATOMIC_H

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

typedef enum {
    memory_order_relaxed = 0,
    memory_order_consume = 1,
    memory_order_acquire = 2,
    memory_order_release = 3,
    memory_order_acq_rel = 4,
    memory_order_seq_cst = 5
} memory_order;

typedef _Atomic _Bool atomic_bool;
typedef _Atomic char atomic_char;
typedef _Atomic signed char atomic_schar;
typedef _Atomic unsigned char atomic_uchar;
typedef _Atomic short atomic_short;
typedef _Atomic unsigned short atomic_ushort;
typedef _Atomic int atomic_int;
typedef _Atomic unsigned int atomic_uint;
typedef _Atomic long atomic_long;
typedef _Atomic unsigned long atomic_ulong;
typedef _Atomic long long atomic_llong;
typedef _Atomic unsigned long long atomic_ullong;
typedef _Atomic size_t atomic_size_t;
typedef _Atomic ptrdiff_t atomic_ptrdiff_t;
typedef _Atomic intptr_t atomic_intptr_t;
typedef _Atomic uintptr_t atomic_uintptr_t;
typedef _Atomic int_least32_t atomic_int_least32_t;
typedef _Atomic uint_least32_t atomic_uint_least32_t;
typedef _Atomic int_least64_t atomic_int_least64_t;
typedef _Atomic uint_least64_t atomic_uint_least64_t;
typedef _Atomic int_fast32_t atomic_int_fast32_t;
typedef _Atomic uint_fast32_t atomic_uint_fast32_t;
typedef _Atomic int_fast64_t atomic_int_fast64_t;
typedef _Atomic uint_fast64_t atomic_uint_fast64_t;
typedef _Atomic intmax_t atomic_intmax_t;
typedef _Atomic uintmax_t atomic_uintmax_t;
typedef _Atomic int_least8_t atomic_int_least8_t;
typedef _Atomic uint_least8_t atomic_uint_least8_t;
typedef _Atomic int_least16_t atomic_int_least16_t;
typedef _Atomic uint_least16_t atomic_uint_least16_t;
typedef _Atomic int_fast8_t atomic_int_fast8_t;
typedef _Atomic uint_fast8_t atomic_uint_fast8_t;
typedef _Atomic int_fast16_t atomic_int_fast16_t;
typedef _Atomic uint_fast16_t atomic_uint_fast16_t;
typedef _Atomic wchar_t atomic_wchar_t;

typedef struct { _Atomic unsigned char __flag; } atomic_flag;
#define ATOMIC_FLAG_INIT { 0 }
#define ATOMIC_VAR_INIT(val) (val)

#define ATOMIC_BOOL_LOCK_FREE 2
#define ATOMIC_CHAR_LOCK_FREE 2
#define ATOMIC_CHAR16_T_LOCK_FREE 2
#define ATOMIC_CHAR32_T_LOCK_FREE 2
#define ATOMIC_WCHAR_T_LOCK_FREE 2
#define ATOMIC_SHORT_LOCK_FREE 2
#define ATOMIC_INT_LOCK_FREE 2
#define ATOMIC_LONG_LOCK_FREE 2
#define ATOMIC_LLONG_LOCK_FREE 2
#define ATOMIC_POINTER_LOCK_FREE 2
#define atomic_is_lock_free(obj) (sizeof(*(obj)) <= 8)
#define kill_dependency(val) (val)

// The compiler makes `=`, `++`, `+=` and so on indivisible for _Atomic objects; what C has no operator for is here.
// Every memory order gives the strongest one (seq_cst), which is always allowed.

// An unsigned integer as large as the object: the instructions compare and exchange bits, whatever the type is.
#define __gpu2exe_bits(obj) __typeof__( \
    __builtin_choose_expr(sizeof(*(obj)) == 1, (unsigned char)0, \
    __builtin_choose_expr(sizeof(*(obj)) == 2, (unsigned short)0, \
    __builtin_choose_expr(sizeof(*(obj)) == 4, 0u, 0ull))))
// The name is not declared, so other sizes give an error with this name in it.
#define __gpu2exe_atomic_size(obj) \
    (void)__builtin_choose_expr(sizeof(*(obj)) == 1 || sizeof(*(obj)) == 2 || sizeof(*(obj)) == 4 || sizeof(*(obj)) == 8, \
                                0, atomic_operations_need_an_object_of_1_2_4_or_8_bytes)

#define atomic_init(obj, val) ((void)(*(obj) = (val)))
#define atomic_load_explicit(obj, order) (*(obj))
#define atomic_load(obj) (*(obj))
#define atomic_store_explicit(obj, val, order) ((void)(*(obj) = (val)))
#define atomic_store(obj, val) ((void)(*(obj) = (val)))

#define atomic_exchange_explicit(obj, val, order) __extension__({ \
    __gpu2exe_atomic_size(obj); \
    __gpu2exe_bits(obj) *__xp = (__gpu2exe_bits(obj) *)(obj); \
    __typeof__(*(obj)) __xv = (val); \
    __gpu2exe_bits(obj) __xb = *(__gpu2exe_bits(obj) *)&__xv; \
    __asm__ __volatile__("xchg %0, %1" : "+r"(__xb), "+m"(*__xp) : : "memory"); \
    *(__gpu2exe_bits(obj) *)&__xv = __xb; \
    __xv; })
#define atomic_exchange(obj, val) atomic_exchange_explicit(obj, val, memory_order_seq_cst)

#define atomic_compare_exchange_strong_explicit(obj, exp, des, s, f) __extension__({ \
    __gpu2exe_atomic_size(obj); \
    __gpu2exe_bits(obj) *__cp = (__gpu2exe_bits(obj) *)(obj), *__ce = (__gpu2exe_bits(obj) *)(exp); \
    __typeof__(*(obj)) __cv = (des); \
    __gpu2exe_bits(obj) __cn = *(__gpu2exe_bits(obj) *)&__cv, __cw = *__ce, __co = __cw; \
    __asm__ __volatile__("lock; cmpxchg %2, %1" : "+a"(__co), "+m"(*__cp) : "r"(__cn) : "memory", "cc"); \
    if (__co != __cw) *__ce = __co; \
    (_Bool)(__co == __cw); })
#define atomic_compare_exchange_strong(obj, exp, des) \
    atomic_compare_exchange_strong_explicit(obj, exp, des, memory_order_seq_cst, memory_order_seq_cst)
#define atomic_compare_exchange_weak_explicit(obj, exp, des, s, f) \
    atomic_compare_exchange_strong_explicit(obj, exp, des, s, f)
#define atomic_compare_exchange_weak(obj, exp, des) \
    atomic_compare_exchange_strong(obj, exp, des)

// For pointers, `arg` counts elements: that is why it is added to a null pointer first.
#define __gpu2exe_fetch_add(obj, by) __extension__({ \
    __typeof__(*(obj)) *__ap = (__typeof__(*(obj)) *)(obj), __av = (__typeof__(*(obj)))((__typeof__(*(obj)))0 by); \
    __asm__ __volatile__("lock; xadd %0, %1" : "+r"(__av), "+m"(*__ap) : : "memory", "cc"); \
    __av; })
#define __gpu2exe_fetch_op(obj, op, arg) __extension__({ \
    __typeof__(*(obj)) *__op = (__typeof__(*(obj)) *)(obj), __ov = (arg), __oo = *(obj), __ow; \
    do { \
        __ow = __oo; \
        __asm__ __volatile__("lock; cmpxchg %2, %1" : "+a"(__oo), "+m"(*__op) : "r"((__typeof__(*(obj)))(__ow op __ov)) : "memory", "cc"); \
    } while (__oo != __ow); \
    __oo; })
#define atomic_fetch_add_explicit(obj, arg, order) __gpu2exe_fetch_add(obj, + (arg))
#define atomic_fetch_add(obj, arg) atomic_fetch_add_explicit(obj, arg, memory_order_seq_cst)
#define atomic_fetch_sub_explicit(obj, arg, order) __gpu2exe_fetch_add(obj, - (arg))
#define atomic_fetch_sub(obj, arg) atomic_fetch_sub_explicit(obj, arg, memory_order_seq_cst)
#define atomic_fetch_or_explicit(obj, arg, order) __gpu2exe_fetch_op(obj, |, arg)
#define atomic_fetch_or(obj, arg)  atomic_fetch_or_explicit(obj, arg, memory_order_seq_cst)
#define atomic_fetch_and_explicit(obj, arg, order) __gpu2exe_fetch_op(obj, &, arg)
#define atomic_fetch_and(obj, arg) atomic_fetch_and_explicit(obj, arg, memory_order_seq_cst)
#define atomic_fetch_xor_explicit(obj, arg, order) __gpu2exe_fetch_op(obj, ^, arg)
#define atomic_fetch_xor(obj, arg) atomic_fetch_xor_explicit(obj, arg, memory_order_seq_cst)

#define atomic_thread_fence(order) __asm__ __volatile__("mfence" : : : "memory")
#define atomic_signal_fence(order) __asm__ __volatile__("" : : : "memory")
#define atomic_flag_test_and_set_explicit(obj, order) ((_Bool)atomic_exchange_explicit(&(obj)->__flag, 1, order))
#define atomic_flag_test_and_set(obj) atomic_flag_test_and_set_explicit(obj, memory_order_seq_cst)
#define atomic_flag_clear_explicit(obj, order) atomic_store_explicit(&(obj)->__flag, 0, order)
#define atomic_flag_clear(obj) atomic_flag_clear_explicit(obj, memory_order_seq_cst)

#endif
