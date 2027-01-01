#include <stdio.h>
int main(void) { int a = 5; long long b = 1; unsigned char c = 0xf0; int r;
 r = __sync_fetch_and_or(&a, 8); printf("%d %d\n", r, a); r = __sync_fetch_and_and(&a, 12); printf("%d %d\n", r, a);
 r = __sync_fetch_and_xor(&c, 0xff); printf("%d %d\n", r, c); r = __sync_bool_compare_and_swap(&b, 1, 9); printf("%d %lld\n", r, b);
 r = __sync_bool_compare_and_swap(&b, 1, 7); printf("%d %lld\n", r, b);
 r = __sync_add_and_fetch(&a, 3); printf("%d %d\n", r, a); r = __sync_sub_and_fetch(&a, 1); printf("%d %d\n", r, a); __sync_lock_release(&a); __sync_synchronize(); printf("%d\n", a);
 __sync_fetch_and_add(&a, 7); __extension__({ b = 3; }); printf("%d %lld\n", a, b); return 0; }
