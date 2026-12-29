#include <stdio.h>
struct Log { const char* n; Log(const char* a) : n(a) { printf("+%s ", n); } ~Log() { printf("-%s ", n); } };
struct Pair { Log a; Log b; Pair() : a("pa"), b("pb") {} };
int work(int k) { Log x("x"); for (int i = 0; i < 3; i++) { Log l("loop"); if (i == k) continue; if (i == 2) break; } if (k == 0) return 7; { Log y("y"); } return 8; }
int main() { printf("| %d\n", work(0)); printf("| %d\n", work(1)); { Pair p; } printf("|\n"); return 0; }
