/* The few processor intrinsics that the Windows headers use. gpu2exe has no vector types. */
#if !defined(_WINNT_) && !defined(__INTRIN_H_)
#error gpu2exe does not support SSE/AVX intrinsics
#endif
#ifndef _GPU2EXE_X86INTRIN_H
#define _GPU2EXE_X86INTRIN_H
static __inline__ void _mm_pause(void) { __asm__ __volatile__("pause"); }
static __inline__ void _mm_mfence(void) { __asm__ __volatile__("mfence" : : : "memory"); }
static __inline__ void _mm_lfence(void) { __asm__ __volatile__("lfence" : : : "memory"); }
static __inline__ void _mm_sfence(void) { __asm__ __volatile__("sfence" : : : "memory"); }
#endif
