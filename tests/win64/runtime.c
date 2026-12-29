/* Functions that MinGW's headers declare and gpu2exe's own runtime library supplies. */
#include <fcntl.h>
#include <getopt.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

static void options(int argc, ...) {
    static char text[12][16];
    char *argv[13];
    const struct option longs[] = {{"file", required_argument, NULL, 'f'}, {"verbose", no_argument, NULL, 'v'}, {"level", optional_argument, NULL, 'l'}, {0, 0, 0, 0}};
    va_list ap;
    int c, i;
    va_start(ap, argc);
    for (i = 0; i < argc; i++) argv[i] = strcpy(text[i], va_arg(ap, const char *));
    va_end(ap);
    argv[argc] = NULL;
    optind = 0;
    opterr = 0;
    while ((c = getopt_long(argc, argv, "vf:l::", longs, NULL)) != -1) printf("%c(%s) ", c, optarg ? optarg : "");
    printf("|");
    for (i = optind; i < argc; i++) printf(" %s", argv[i]);
    printf("\n");
}

int main(void) {
    struct stat st, sf;
    struct timeval tv;
    struct timespec a, b;
    char name[] = "tmpXXXXXX", text[] = "a,b;c", *last;
    float (*f)(float) = fabsf;
    long double (*g)(long double) = floorl;
    int fd = mkstemp(name);

    if (write(fd, "0123456789", 10) != 10) return 1;
    printf("%d ", fstat(fd, &sf) == 0 && sf.st_size == 10);
    printf("%d ", ftruncate(fd, 4) == 0);
    close(fd);
    printf("%d %d ", stat(name, &st), (int)st.st_size);
    printf("%d %d %d\n", unlink(name), stat(name, &st), stat("./", &st) == 0 && S_ISDIR(st.st_mode));

    gettimeofday(&tv, NULL);
    printf("%d ", llabs((long long)tv.tv_sec - (long long)time(NULL)) <= 1 && tv.tv_usec >= 0 && tv.tv_usec < 1000000);
    clock_gettime(CLOCK_MONOTONIC, &a);
    usleep(20000);
    clock_gettime(CLOCK_MONOTONIC, &b);
    { double d = (double)(b.tv_sec - a.tv_sec) + 1e-9 * (double)(b.tv_nsec - a.tv_nsec); printf("%d\n", d > 0.015 && d < 1.0); }

    printf("%s", strtok_r(text, ",;", &last));
    printf("%s", strtok_r(NULL, ",;", &last));
    printf("%s ", strtok_r(NULL, ",;", &last));
    printf("%d %d %.1f %.1f\n", strcasecmp("HeLLo", "hello"), strncasecmp("abX", "ABy", 2), f(-1.5f), (double)g(-1.5L));

    options(6, "p", "-v", "x", "-f", "in", "y");
    options(5, "p", "-vfout", "--level=3", "-l5", "-l");
    options(6, "p", "--file", "a", "--verb", "--", "-v");
    options(4, "p", "-q", "--nope", "-f");
    return 0;
}
