#include <stdio.h>
#include <wchar.h>

int main() {
    const wchar_t a[] = L"abc";
    const wchar_t b[] = L"abd";
    int before = wmemcmp(a, b, 3);
    int same = wmemcmp(a, a, 3);
    printf("%d %d\n", before < 0 ? -1 : before > 0 ? 1 : 0, same);
    return before < 0 && same == 0 ? 0 : 1;
}
