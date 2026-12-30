#include <stdio.h>

static int is_prime(int n) {
    for (int d = 2; d * d <= n; d++)
        if (n % d == 0) return 0;
    return n > 1;
}

int main(void) {
    int count = 0;
    for (int n = 0; n < 1000000; n++) count += is_prime(n);
    printf("Hello from a C program that was compiled on a graphics card.\n");
    printf("There are %d prime numbers below one million.\n", count);
    return 0;
}
