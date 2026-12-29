/* MinGW's headers give stat and fstat these names. */
#include <io.h>
#include <string.h>
#include <sys/stat.h>

int stat64i32(const char *path, struct _stat64i32 *st) {
    /* Microsoft's _stat fails on a folder name that ends in a slash. */
    char copy[260];
    size_t n = strlen(path);
    if (n > 1 && n < sizeof copy && (path[n - 1] == '/' || path[n - 1] == '\\') && path[n - 2] != ':') {
        memcpy(copy, path, n - 1);
        copy[n - 1] = 0;
        path = copy;
    }
    return _stat64i32(path, st);
}
int fstat64i32(int fd, struct _stat64i32 *st) { return _fstat64i32(fd, st); }
int wstat64i32(const wchar_t *path, struct _stat64i32 *st) { return _wstat64i32(path, st); }
