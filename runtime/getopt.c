/* getopt, getopt_long and getopt_long_only, with GNU's behaviour: options may follow other arguments. */
#include <getopt.h>
#include <stdio.h>
#include <string.h>

#undef optreset
char *optarg;
int optind = 1, opterr = 1, optopt = '?';
int __mingw_optreset;
static const char *next_letter; /* rest of an argument like -abc */
static int first_other, last_other; /* arguments that are not options, already passed */

/* Moves the options in [last_other, optind) in front of the other arguments. */
static void exchange(char **argv) {
    int a = first_other, b = last_other, c = optind, n = c - b;
    while (b > a && b < c) {
        char *t = argv[b];
        memmove(argv + a + 1, argv + a, (b - a) * sizeof(char *));
        argv[a] = t;
        a++; b++;
    }
    first_other += n;
    last_other = optind;
}

static int fail(char **argv, const char *text, const char *name, int len) {
    if (opterr) fprintf(stderr, "%s: %s -- %.*s\n", argv[0], text, len, name);
    return '?';
}

static int long_option(int argc, char **argv, const char *shorts, const struct option *longs, int *index, const char *name) {
    size_t n = strcspn(name, "=");
    int i, found = -1, several = 0;
    for (i = 0; longs[i].name; i++) {
        if (strncmp(longs[i].name, name, n) != 0) continue;
        if (strlen(longs[i].name) == n) { found = i; several = 0; break; }
        if (found >= 0) several = 1;
        else found = i;
    }
    optind++;
    next_letter = NULL;
    optopt = 0;
    if (several) return fail(argv, "ambiguous option", name, (int)n);
    if (found < 0) return fail(argv, "unknown option", name, (int)n);
    optopt = longs[found].val;
    if (name[n] == '=') {
        if (longs[found].has_arg == no_argument) return fail(argv, "option does not take an argument", name, (int)n);
        optarg = (char *)name + n + 1;
    } else if (longs[found].has_arg == required_argument) {
        if (optind >= argc) { fail(argv, "option requires an argument", name, (int)n); return *shorts == ':' ? ':' : '?'; }
        optarg = argv[optind++];
    }
    if (index) *index = found;
    if (longs[found].flag) { *longs[found].flag = longs[found].val; return 0; }
    return longs[found].val;
}

static int parse(int argc, char **argv, const char *shorts, const struct option *longs, int *index, int long_only) {
    const char *s;
    char c;
    int in_order = *shorts == '-', posix = *shorts == '+';
    if (in_order || posix) shorts++;
    optarg = NULL;
    if (optind <= 0 || __mingw_optreset) {
        if (optind <= 0) optind = 1;
        __mingw_optreset = 0;
        next_letter = NULL;
        first_other = last_other = optind;
    }
    if (first_other > optind || first_other == 0) first_other = last_other = optind;
    if (!next_letter || !*next_letter) {
        if (first_other != last_other && last_other != optind) exchange(argv);
        else if (last_other != optind) first_other = optind;
        if (!in_order && !posix) while (optind < argc && (argv[optind][0] != '-' || !argv[optind][1])) optind++;
        last_other = optind;
        if (optind < argc && strcmp(argv[optind], "--") == 0) {
            optind++;
            if (first_other != last_other) exchange(argv);
            else first_other = optind;
            last_other = argc;
            optind = argc;
        }
        if (optind >= argc) {
            if (first_other != last_other) optind = first_other;
            return -1;
        }
        if (argv[optind][0] != '-' || !argv[optind][1]) {
            if (posix) return -1;
            optarg = argv[optind++];
            return 1;
        }
        if (longs && argv[optind][1] == '-') return long_option(argc, argv, shorts, longs, index, argv[optind] + 2);
        if (longs && long_only && (argv[optind][2] || !strchr(shorts, argv[optind][1])))
            return long_option(argc, argv, shorts, longs, index, argv[optind] + 1);
        next_letter = argv[optind] + 1;
    }
    c = *next_letter++;
    s = c == ':' ? NULL : strchr(shorts, c);
    optopt = c;
    if (!*next_letter) optind++;
    if (!s) return fail(argv, "unknown option", &c, 1);
    if (s[1] != ':') return c;
    if (*next_letter) { optarg = (char *)next_letter; optind++; }
    else if (s[2] != ':') {
        if (optind >= argc) { next_letter = NULL; fail(argv, "option requires an argument", &c, 1); return *shorts == ':' ? ':' : '?'; }
        optarg = argv[optind++];
    }
    next_letter = NULL;
    return c;
}

int getopt(int argc, char *const *argv, const char *shorts) { return parse(argc, (char **)argv, shorts, NULL, NULL, 0); }
int getopt_long(int argc, char *const *argv, const char *shorts, const struct option *longs, int *index) {
    return parse(argc, (char **)argv, shorts, longs, index, 0);
}
int getopt_long_only(int argc, char *const *argv, const char *shorts, const struct option *longs, int *index) {
    return parse(argc, (char **)argv, shorts, longs, index, 1);
}
