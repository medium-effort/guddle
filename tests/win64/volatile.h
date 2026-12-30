// Part of volatile.c: the same rules for what comes from a header.
#pragma once
typedef struct { long l; struct { volatile int q; }; } InHeader;
static __inline int head_read(volatile const int *hh) { return *hh; }
