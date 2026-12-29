#include <stdio.h>
int f(int a) { return 1; }
int f(double a) { return 2; }
int f(const char* a) { return 3; }
int f(int a, int b) { return 4; }
void inc(int& x) { x++; }
int twice(const int& x) { return x * 2; }
int main() { int x = 1; inc(x); inc(x); printf("%d %d %d %d %d %d\n", f(1), f(1.5), f("s"), f(1, 2), x, twice(x + 1)); bool b = true; int* p = nullptr; printf("%d %d\n", b, p == nullptr); return 0; }
