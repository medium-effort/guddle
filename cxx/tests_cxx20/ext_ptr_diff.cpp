#include <stdio.h>
#include <stdlib.h>

struct Big {
    long long a[13];
};

static long long diff(Big* a, Big* b) {
    return a - b;
}

static long long diff_const(const Big* a, const Big* b) {
    return a - b;
}

int main() {
    void* raw = malloc(104 * 5);
    Big* a = (Big*)((char*)raw + 104 * 4);
    Big* b = (Big*)((char*)raw + 104 * 1);
    long long r1 = diff(a, b);
    long long r2 = diff_const(a, b);
    printf("%lld %lld\n", r1, r2);
    free(raw);
    return r1 == 3 && r2 == 3 ? 0 : 1;
}
