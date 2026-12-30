// Counts how often functions use memory. Volatile memory must be used exactly as often as the program says.
// The memory is one page that nobody may touch: every use gives an exception, which is counted. Then that one
// instruction runs and the page is closed again.
#include <stdatomic.h>
#include <stdio.h>
#include <windows.h>
#include "volatile.h"

typedef volatile int VI;
typedef VI VI2;
typedef struct { int a; VI2 st; int pad; } Dev;
typedef Dev *PDev;
struct R { volatile int ctl, sta; int plain; };
union U { int x; volatile struct { int lo, hi; } v; };
struct T { int k, m; struct R *r; volatile int arr[4]; volatile int *ptr; struct { union { VI2 deep; int i; } u; } in; };
volatile int g1[4096]; int volatile g2[4096]; VI g3[4096]; VI2 g4[4096]; _Atomic int g5[4096]; atomic_int g6[4096]; int plain[4096];
#define MIDDLE 2048
int ready;
static int read1(volatile int *q) { return *q; }
static int read2(const volatile int *zz) { return *zz; }
volatile int *port(int *p) { return p; }

int global1(void) { return g1[MIDDLE] * 3 + g1[MIDDLE]; }
int global2(void) { return g2[MIDDLE] * 3 + g2[MIDDLE]; }
int global3(void) { return g3[MIDDLE] * 3 + g3[MIDDLE]; }
int global4(void) { return g4[MIDDLE] * 3 + g4[MIDDLE]; }
int global5(void) { return g5[MIDDLE] * 3 + g5[MIDDLE]; }
int global6(void) { return atomic_load(&g6[MIDDLE]) * 3 + atomic_load(&g6[MIDDLE]); }
int global7(void) { return plain[MIDDLE] * 3 + plain[MIDDLE]; }
int member1(struct R *r) { return r->ctl * 3 + r->ctl; }
int member2(struct R *r) { return r->sta * 3 + r->sta; }
int member3(PDev d) { return d->st * 3 + d->st; }
int member4(union U *u) { return u->v.hi * 3 + u->v.hi; }
int member5(struct T *t) { return t->arr[2] * 3 + t->arr[2]; }
int member6(struct T *t) { return t->in.u.deep * 3 + t->in.u.deep; }
int member7(InHeader *h) { return h->q * 3 + h->q; }
int member8(PDev d) { return (*d).st * 3 + (&d[0])->st; }
int member9(PDev d) { PDev e = d; return d->st * 3 + e->st; }
int address(PDev d) { return (&d->st)[0] * 3 + (&d->st)[0]; }
int cast(int *p) { return *(volatile int *)p * 3 + *(volatile int *)p; }
int inline1(int *p) { return read1(p) * 3 + read1(p); }
int inline2(int *p) { return read2(p) * 3 + read2(p); }
int inline3(int *p) { return head_read(p) * 3 + head_read(p); }
int pointer1(volatile int *p) { return *p * 3 + *p; }
int pointer2(int const volatile *a) { return a[0] * 3 + a[0]; }
int pointer3(p) VI *p; { return *p * 3 + *p; }
int pointer4(int *p) { return *port(p) * 3 + *port(p); }
int unused(PDev d) { d->st; return d->st; }
int condition(PDev d) { if (d->st) return d->st; return 7; }
int choice(PDev d) { return d->a == 0 ? d->st + d->st : 0; }
int both(PDev d) { return (d->st && ready == 0) ? d->st : 1; }
int cases(PDev d) { switch (d->st) { case 9: return 5; case 1: return d->st; } return 9; }
int statement(PDev d) { int q; q = ({ d->st; }); return q * 3 + ({ d->st; }); }
int loop(PDev d) { int q = 0, i; for (i = 0; i < 5 * d->st; i++) q += d->st; return q; }
int until(PDev d) { int q = 0; do { q += d->st; } while (d->st != 1 || q < 3); return q; }
int write1(PDev d) { d->st = 1; d->st = 1; return 0; }
int write2(PDev d) { d->st = 1; return d->st; }
int copy(PDev d, int *o) { (void)o; int a = d->st, b = d->st; return a * b; }
int again(struct T *t) { int a = t->k; ready = g1[0]; return a * 3 + t->k; } // g1 may be how another thread says that k is new
int once1(struct T *t) { return t->k * 3 + t->k; }
int once2(struct T *t) { int a = t->k * 3 + t->k; ready = g1[0]; return a; }

static char *page;
static int count;
static LONG CALLBACK used(EXCEPTION_POINTERS *e) {
    DWORD old;
    if (e->ExceptionRecord->ExceptionCode == EXCEPTION_ACCESS_VIOLATION && (char *)e->ExceptionRecord->ExceptionInformation[1] - page < 4096ull) {
        count++;
        VirtualProtect(page, 4096, PAGE_READWRITE, &old);
        e->ContextRecord->EFlags |= 0x100; // stop after one instruction
        return EXCEPTION_CONTINUE_EXECUTION;
    }
    if (e->ExceptionRecord->ExceptionCode == EXCEPTION_SINGLE_STEP) {
        VirtualProtect(page, 4096, PAGE_NOACCESS, &old);
        return EXCEPTION_CONTINUE_EXECUTION;
    }
    return EXCEPTION_CONTINUE_SEARCH;
}

typedef int Fn(void *, void *);
#define F(name, at, uses) {#name, (Fn *)name, offsetof at, 0, uses}
#define G(name, var, uses) {#name, (Fn *)name, 0, (char *)&var[MIDDLE], uses}
#define P(name, uses) {#name, (Fn *)name, 0, 0, uses}
struct Test { const char *name; Fn *fn; size_t at; char *global; int uses; } tests[] = {
    G(global1, g1, 2), G(global2, g2, 2), G(global3, g3, 2), G(global4, g4, 2), G(global5, g5, 2), G(global6, g6, 2), G(global7, plain, 1),
    F(member1, (struct R, ctl), 2), F(member2, (struct R, sta), 2), F(member3, (Dev, st), 2), F(member4, (union U, v.hi), 2),
    F(member5, (struct T, arr[2]), 2), F(member6, (struct T, in.u.deep), 2), F(member7, (InHeader, q), 2), F(member8, (Dev, st), 2),
    F(member9, (Dev, st), 2), F(address, (Dev, st), 2), P(cast, 2), P(inline1, 2), P(inline2, 2), P(inline3, 2), P(pointer1, 2), P(pointer2, 2),
    P(pointer3, 2), P(pointer4, 2), F(unused, (Dev, st), 2), F(condition, (Dev, st), 2), F(choice, (Dev, st), 3), F(both, (Dev, st), 2),
    F(cases, (Dev, st), 2), F(statement, (Dev, st), 2), F(loop, (Dev, st), 11), F(until, (Dev, st), 6), F(write1, (Dev, st), 2),
    F(write2, (Dev, st), 2), F(copy, (Dev, st), 2), P(again, 2), P(once1, 1), P(once2, 1),
};

int main(void) {
    int i, bad = 0;
    char *own = VirtualAlloc(0, 4096, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
    AddVectoredExceptionHandler(1, used);
    for (i = 0; i < (int)(sizeof tests / sizeof *tests); i++) {
        struct Test *t = &tests[i];
        DWORD old;
        int other;
        page = t->global ? (char *)((size_t)t->global & ~4095ull) : own;
        *(int *)(t->global ? t->global : own + t->at) = 1;
        count = 0;
        VirtualProtect(page, 4096, PAGE_NOACCESS, &old);
        t->fn(own, &other);
        VirtualProtect(page, 4096, PAGE_READWRITE, &old);
        *(int *)(t->global ? t->global : own + t->at) = 0;
        if (count != t->uses) { bad++; printf("%s: %d times instead of %d\n", t->name, count, t->uses); }
    }
    if (!bad) puts("volatile memory is used as often as written");
    return bad;
}
