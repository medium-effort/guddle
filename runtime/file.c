#include <errno.h>
#include <fcntl.h>
#include <io.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <wchar.h>

#undef ftruncate
#undef truncate
FILE *fopen64(const char *path, const char *mode) { return fopen(path, mode); }
int fseeko64(FILE *f, _off64_t off, int from) { return _fseeki64(f, off, from); }
_off64_t ftello64(FILE *f) { return _ftelli64(f); }
int fseeko(FILE *f, _off_t off, int from) { return _fseeki64(f, off, from); }
_off_t ftello(FILE *f) { return (_off_t)_ftelli64(f); }
int fwide(FILE *f, int mode) { (void)f; return mode; }

int ftruncate64(int fd, _off64_t size) {
    errno_t e = _chsize_s(fd, size);
    if (e) { errno = e; return -1; }
    return 0;
}
int ftruncate(int fd, _off_t size) { return ftruncate64(fd, size); }
int truncate(const char *path, _off_t size) {
    int rc, fd = _open(path, _O_RDWR | _O_BINARY);
    if (fd < 0) return -1;
    rc = ftruncate64(fd, size);
    _close(fd);
    return rc;
}

int mkstemp(char *name) {
    static const char LETTERS[] = "abcdefghijklmnopqrstuvwxyz0123456789";
    size_t n = strlen(name);
    int i, tries, fd;
    unsigned r;
    if (n < 6 || strcmp(name + n - 6, "XXXXXX") != 0) { errno = EINVAL; return -1; }
    for (tries = 0; tries < 100; tries++) {
        for (i = 0; i < 6; i++) {
            if (rand_s(&r)) return -1;
            name[n - 6 + i] = LETTERS[r % 36];
        }
        fd = _open(name, _O_RDWR | _O_CREAT | _O_EXCL | _O_BINARY | _O_NOINHERIT, _S_IREAD | _S_IWRITE);
        if (fd >= 0 || errno != EEXIST) return fd;
    }
    return -1;
}
