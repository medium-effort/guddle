/* opendir/readdir/closedir on top of the C runtime's _findfirst family. MinGW's <dirent.h>
   declares them, but Microsoft's libraries do not contain them. */
#include <dirent.h>
#include <errno.h>
#include <io.h>
#include <stdlib.h>
#include <string.h>

DIR *opendir(const char *path) {
    size_t n;
    DIR *d;
    if (!path) { errno = EFAULT; return NULL; }
    n = strlen(path);
    if (n == 0) { errno = ENOENT; return NULL; }
    d = (DIR *)calloc(1, sizeof(DIR) + n + 3);
    if (!d) { errno = ENOMEM; return NULL; }
    memcpy(d->dd_name, path, n);
    if (path[n - 1] != '/' && path[n - 1] != '\\' && path[n - 1] != ':') d->dd_name[n++] = '\\';
    d->dd_name[n] = '*';
    d->dd_handle = _findfirst64i32(d->dd_name, &d->dd_dta); /* sets errno: ENOENT for a missing folder */
    if (d->dd_handle == -1) { free(d); return NULL; }
    return d;
}

struct dirent *readdir(DIR *d) {
    if (!d) { errno = EFAULT; return NULL; }
    if (d->dd_stat < 0) return NULL;
    if (d->dd_stat > 0 && _findnext64i32(d->dd_handle, &d->dd_dta) != 0) {
        d->dd_stat = -1;
        return NULL;
    }
    d->dd_stat++;
    d->dd_dir.d_namlen = (unsigned short)strlen(d->dd_dta.name);
    memcpy(d->dd_dir.d_name, d->dd_dta.name, (size_t)d->dd_dir.d_namlen + 1);
    return &d->dd_dir;
}

int closedir(DIR *d) {
    int rc;
    if (!d) { errno = EFAULT; return -1; }
    rc = _findclose(d->dd_handle);
    free(d);
    return rc;
}
