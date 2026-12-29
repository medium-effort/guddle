/* Included by MinGW's <malloc.h>. */
#ifndef _GPU2EXE_MM_MALLOC_H
#define _GPU2EXE_MM_MALLOC_H
#define _mm_malloc(size, align) _aligned_malloc((size), (align))
#define _mm_free(p) _aligned_free(p)
#endif
