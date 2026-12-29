/* Every header that comes with gpu2exe must compile, and a few things in them must work. */
#include <winsock2.h>
#include <ws2tcpip.h>
#include <mswsock.h>
#include <windows.h>
#include <shellapi.h>
#include <mmsystem.h>
#include <commdlg.h>
#include <commctrl.h>
#include <tlhelp32.h>
#include <psapi.h>
#include <dbghelp.h>
#include <wincrypt.h>
#include <bcrypt.h>
#include <iphlpapi.h>
#include <wininet.h>
#include <shlwapi.h>
#include <versionhelpers.h>
#include <winternl.h>
#include <uxtheme.h>
#include <assert.h>
#include <complex.h>
#include <conio.h>
#include <ctype.h>
#include <direct.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <fenv.h>
#include <float.h>
#include <getopt.h>
#include <intrin.h>
#include <inttypes.h>
#include <io.h>
#include <iso646.h>
#include <limits.h>
#include <locale.h>
#include <malloc.h>
#include <math.h>
#include <process.h>
#include <search.h>
#include <setjmp.h>
#include <signal.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/types.h>
#include <time.h>
#include <uchar.h>
#include <unistd.h>
#include <wchar.h>
#include <wctype.h>

int main(void) {
    char text[32], path[MAX_PATH];
    struct stat st;
    YieldProcessor();
    MemoryBarrier();
    snprintf(text, sizeof text, "%" PRId64 " %.2f %d", INT64_MAX, sqrt(2.0), PATH_MAX);
    printf("%s\n", text);
    printf("%d %d %d\n", GetCurrentDirectoryA(sizeof path, path) > 0, stat(".", &st) == 0 and S_ISDIR(st.st_mode), INT_MAX == 2147483647);
    printf("%d %d %d\n", isalpha('a') != 0, (int)strtol("0x1f", NULL, 16), (int)sizeof(SOCKADDR_STORAGE));
    return 0;
}
