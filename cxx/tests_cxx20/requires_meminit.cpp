#include <stdio.h>

struct Pair {
    int x;
    int y;
    template <class T>
    Pair(T a, T b) requires (sizeof(T) > 0) : x{a}, y{b} {}
    template <class T>
    int sum(T v) const noexcept requires (sizeof(T) > 0) {
        return x + y + (int)v;
    }
};

int main() {
    Pair p(2, 3);
    printf("%d\n", p.sum(4));
    return 0;
}
