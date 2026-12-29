#include <windows.h>
#include <errno.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#define EPOCH_1970 116444736000000000LL /* in units of 100 ns since 1601 */

static long long now_100ns(void) {
    FILETIME ft;
    GetSystemTimePreciseAsFileTime(&ft);
    return (((long long)ft.dwHighDateTime << 32) | ft.dwLowDateTime) - EPOCH_1970;
}

int gettimeofday(struct timeval *tv, void *tz) {
    long long t = now_100ns();
    (void)tz;
    if (tv) { tv->tv_sec = (long)(t / 10000000); tv->tv_usec = (long)(t % 10000000 / 10); }
    return 0;
}

int clock_gettime64(clockid_t id, struct _timespec64 *ts) {
    if (id == CLOCK_MONOTONIC) {
        LARGE_INTEGER f, c;
        QueryPerformanceFrequency(&f);
        QueryPerformanceCounter(&c);
        ts->tv_sec = c.QuadPart / f.QuadPart;
        ts->tv_nsec = (long)(c.QuadPart % f.QuadPart * 1000000000 / f.QuadPart);
    } else if (id == CLOCK_REALTIME || id == CLOCK_REALTIME_COARSE) {
        long long t = now_100ns();
        ts->tv_sec = t / 10000000;
        ts->tv_nsec = (long)(t % 10000000 * 100);
    } else if (id == CLOCK_PROCESS_CPUTIME_ID || id == CLOCK_THREAD_CPUTIME_ID) {
        FILETIME a, b, k, u;
        long long t;
        if (id == CLOCK_PROCESS_CPUTIME_ID) GetProcessTimes(GetCurrentProcess(), &a, &b, &k, &u);
        else GetThreadTimes(GetCurrentThread(), &a, &b, &k, &u);
        t = (((long long)k.dwHighDateTime << 32) | k.dwLowDateTime) + (((long long)u.dwHighDateTime << 32) | u.dwLowDateTime);
        ts->tv_sec = t / 10000000;
        ts->tv_nsec = (long)(t % 10000000 * 100);
    } else {
        errno = EINVAL;
        return -1;
    }
    return 0;
}

int clock_getres64(clockid_t id, struct _timespec64 *ts) {
    if (id < 0 || id > CLOCK_REALTIME_COARSE) { errno = EINVAL; return -1; }
    if (ts) { ts->tv_sec = 0; ts->tv_nsec = 100; }
    return 0;
}

int nanosleep64(const struct _timespec64 *t, struct _timespec64 *left) {
    if (t->tv_sec < 0 || t->tv_nsec < 0 || t->tv_nsec > 999999999) { errno = EINVAL; return -1; }
    Sleep((DWORD)(t->tv_sec * 1000 + (t->tv_nsec + 999999) / 1000000));
    if (left) { left->tv_sec = 0; left->tv_nsec = 0; }
    return 0;
}

int usleep(useconds_t us) { Sleep((us + 999) / 1000); return 0; }
unsigned int sleep(unsigned int s) { Sleep(s * 1000); return 0; }
