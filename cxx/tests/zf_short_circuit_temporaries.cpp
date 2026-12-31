// Temporaries on the right of short-circuit &&/|| and in ternary arms must be
// constructed and destroyed only along the branch that is taken.
#include <stdio.h>
struct T {
	int v;
	explicit T(int x) : v(x) { printf("C%d ", v); }
	T(const T &o) : v(o.v) { printf("P%d ", v); }
	~T() { printf("D%d ", v); }
	int get() const { return v; }
};
static bool check(bool b) { printf("B%d ", b ? 1 : 0); return b; }
static int test_and(bool lhs) { return check(lhs) && T(1).get() == 1 ? 1 : 0; }
static int test_or(bool lhs) { return check(lhs) || T(2).get() == 2 ? 1 : 0; }
static int test_cond(bool c) { return c ? T(3).get() : T(4).get(); }
int main() {
	printf("=%d ", test_and(false));
	printf("=%d ", test_and(true));
	printf("=%d ", test_or(true));
	printf("=%d ", test_or(false));
	printf("=%d ", test_cond(true));
	printf("=%d\n", test_cond(false));
	return 0;
}
