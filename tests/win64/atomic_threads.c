// _Atomic and <stdatomic.h>: the results with one thread, and that nothing gets lost with four.
// Microsoft's compiler prints the same: cl /std:c17 /experimental:c11atomics atomic_threads.c
#include <stdatomic.h>
#include <stdio.h>
#include <windows.h>

#define THREADS 4
#define TIMES 50000

struct node { struct node *next; int value; };
struct shared { char before; _Atomic int count; char after; atomic_llong wide; _Atomic(struct node *) head; };
enum color { RED, GREEN, BLUE };

atomic_int added, plus, minus, by_two, fetched, taken_away, exchanged_sum;
_Atomic long long big;
_Atomic unsigned char tiny;
_Atomic short middle;
_Atomic double real;
_Atomic float little_real;
_Atomic unsigned bits, flipped;
static _Atomic(int) *_Atomic moving;
int numbers[16];
struct shared s;
struct node nodes[THREADS][100];
atomic_flag lock = ATOMIC_FLAG_INIT;
int guarded;
atomic_int ready, flag[2], seen_nothing;
int message;

static DWORD WINAPI work(void *p) {
    const int me = (int)(size_t)p;
    int i;
    _Atomic int *through = &by_two;
    for (i = 0; i < TIMES; i++) {
        int old = atomic_load(&plus);
        atomic_fetch_add(&added, 1);
        while (!atomic_compare_exchange_weak(&plus, &old, old + 1)) { }
        big++;
        --minus;
        *through += 2;
        fetched += atomic_fetch_sub(&taken_away, 1) & 0;
        tiny++;
        middle -= 1;
        real += 0.5;
        little_real++;
        s.count++;
        (&s)->wide += 1000000007LL;
        flipped ^= 1u << me;
        while (atomic_flag_test_and_set(&lock)) YieldProcessor();
        guarded++;
        atomic_flag_clear(&lock);
        if (i < 100) { // a list that all threads add to
            struct node *n = &nodes[me][i];
            n->value = 1;
            n->next = s.head;
            while (!atomic_compare_exchange_strong(&s.head, &n->next, n)) { }
        }
        if (i % 1000 == 0) exchanged_sum += atomic_exchange(&fetched, 0);
    }
    atomic_fetch_or(&bits, 1u << me);
    return 0;
}

// Each thread writes its own flag and then reads the other one. At least one has to see the other's write.
static atomic_int round_no, done;
static int saw[2];
static DWORD WINAPI cross(void *p) {
    const int me = (int)(size_t)p;
    int i;
    for (i = 1; i <= 20000; i++) {
        while (round_no != i) { }
        flag[me] = 1;
        saw[me] = flag[1 - me];
        done++;
    }
    return 0;
}

static DWORD WINAPI reader(void *p) {
    int i, bad = 0;
    (void)p;
    for (i = 1; i <= 20000; i++) {
        while (atomic_load_explicit(&ready, memory_order_acquire) != i) { }
        bad += message != i * 3;
        atomic_store_explicit(&ready, -i, memory_order_release);
    }
    return bad;
}

static void values(void) {
    _Atomic int i = 5;
    _Atomic unsigned char c = 250;
    _Atomic signed char sc = 127;
    _Atomic short h = -3;
    _Atomic unsigned short uh = 65535;
    _Atomic long long q = 1LL << 40;
    _Atomic unsigned long long uq = 0;
    _Atomic _Bool b = 0;
    _Atomic double d = 1.5;
    _Atomic float f = 2.5f;
    _Atomic enum color e = GREEN;
    int list[4] = {10, 20, 30, 40}, expected;
    int *_Atomic p = list;
    _Atomic int row[3] = {1, 2, 3};
    double dx = 1.5;
    int a, z;
    a = i++; z = ++i; printf("%d %d %d\n", a, z, i);
    a = i--; z = --i; printf("%d %d %d\n", a, z, i);
    a = c++; z = ++c; printf("%d %d %d\n", a, z, c);
    c = 255; a = c++; printf("%d %d\n", a, c);
    a = (c -= 1); printf("%d %d\n", a, c);
    a = (sc += 1); printf("%d %d\n", a, sc);
    a = h--; z = (h *= 7); printf("%d %d %d\n", a, z, h);
    a = ++uh; z = uh--; printf("%d %d %d\n", a, z, uh);
    q += 5; q <<= 2; q |= 3; q ^= 1; q -= 7; q /= 3; q %= 1000003; printf("%lld\n", q);
    uq--; uq >>= 60; printf("%llu\n", uq);
    b = 7; a = b; b ^= 1; printf("%d %d\n", a, b);
    d *= 3; d -= 0.25; d /= 2; f += 1; a = (int)f--; printf("%g %g %d\n", d, f, a);
    i = 10; i *= 2.5; i += 0.9; printf("%d\n", i);
    i = 3; i <<= 4; i &= ~16; i |= 1; i %= 20; i >>= 1; printf("%d\n", i);
    e++; printf("%d\n", e == BLUE);
    a = *p++; z = *++p; printf("%d %d %d\n", a, z, p[1]);
    p -= 2; p += 1; printf("%d %d\n", *p, (int)(p - list));
    row[1] += row[2]++;
#ifdef _MSC_VER // does not accept the next line, but does accept these
    row[1] = 9; row[0] = 9; a = 9;
#else
    a = row[0] = row[1] = 9;
#endif
    printf("%d %d %d %d\n", row[0], row[1], row[2], a);
    printf("%d ", atomic_fetch_add(&i, 5)); printf("%d ", atomic_fetch_sub(&i, 2)); printf("%d\n", i);
    printf("%d ", atomic_fetch_or(&i, 64)); printf("%d ", atomic_fetch_and(&i, 65)); printf("%d ", atomic_fetch_xor(&i, 3)); printf("%d\n", i);
    printf("%d ", atomic_exchange(&c, 200)); printf("%d\n", c);
    printf("%d ", atomic_fetch_add(&c, 100)); printf("%d\n", c);
    printf("%d ", atomic_fetch_sub(&h, 1)); printf("%d\n", h);
    atomic_store(&i, 4); expected = 5;
    a = atomic_compare_exchange_strong(&i, &expected, 6); printf("%d %d %d\n", a, expected, i);
    a = atomic_compare_exchange_strong(&i, &expected, 6); printf("%d %d %d\n", a, expected, i);
    printf("%g ", atomic_exchange(&d, 9.5)); dx = 9.5;
    a = atomic_compare_exchange_strong(&d, &dx, -1.0); printf("%d %g\n", a, atomic_load(&d));
    printf("%d %d %d\n", (int)sizeof(struct shared), (int)offsetof(struct shared, wide), (int)sizeof(_Atomic(short)));
    printf("%d %d\n", _Generic(i, int: 1, default: 2), _Generic(&i, int *: 1, _Atomic int *: 2, default: 3));
}

int main(void) {
    HANDLE t[THREADS];
    DWORD result;
    int i, both = 0, sum = 0;
    struct node *n;
    values();
    for (i = 0; i < THREADS; i++) t[i] = CreateThread(0, 0, work, (void *)(size_t)i, 0, 0);
    WaitForMultipleObjects(THREADS, t, TRUE, INFINITE);
    printf("%d %d %d %d %d\n", added, plus, minus, by_two, taken_away);
    printf("%lld %d %d %g %g\n", big, tiny, middle, real, little_real);
    printf("%d %lld %u %u %d %d\n", s.count, s.wide, bits, flipped, guarded, exchanged_sum + fetched);
    for (n = s.head; n; n = n->next) sum += n->value;
    printf("%d\n", sum);
    for (i = 0; i < 2; i++) t[i] = CreateThread(0, 0, cross, (void *)(size_t)i, 0, 0);
    for (i = 1; i <= 20000; i++) {
        flag[0] = 0; flag[1] = 0; done = 0;
        round_no = i;
        while (done != 2) { }
        both += !saw[0] && !saw[1];
    }
    WaitForMultipleObjects(2, t, TRUE, INFINITE);
    printf("%d\n", both);
    t[0] = CreateThread(0, 0, reader, 0, 0, 0);
    for (i = 1; i <= 20000; i++) {
        message = i * 3;
        atomic_store_explicit(&ready, i, memory_order_release);
        while (atomic_load(&ready) != -i) { }
    }
    WaitForSingleObject(t[0], INFINITE);
    GetExitCodeThread(t[0], &result);
    moving = (_Atomic(int) *)numbers;
    for (i = 0; i < 3; i++) (*moving++)++;
    printf("%d %d %d %d %d\n", (int)result, numbers[0], numbers[2], numbers[3], (int)((int *)moving - numbers));
    return 0;
}
