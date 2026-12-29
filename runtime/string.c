#include <string.h>

#undef strcasecmp
#undef strncasecmp
#undef strtok_r
int strcasecmp(const char *a, const char *b) { return _stricmp(a, b); }
int strncasecmp(const char *a, const char *b, size_t n) { return _strnicmp(a, b, n); }
char *strtok_r(char *s, const char *delim, char **last) { return strtok_s(s, delim, last); }
