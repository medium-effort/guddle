#include <stdio.h>
#include <type_traits>

template <class T>
concept Addable = requires(T a) { a + a; };

template <class T>
concept Sized = requires(T a) { sizeof(a); };

template <class T>
requires Sized<T>
struct Box {
    T value;
    Box(T v) : value(v) {}
};

template <class T>
requires Addable<T>
T add(T a, T b) {
    return a + b;
}

template <class T>
requires (sizeof(T) > 0)
int twice(T v) {
    Box<T> b(v);
    return (int)b.value + (int)add(v, v);
}

static_assert(Addable<int>);
static_assert(Sized<int>);

int main() {
    printf("%d %d %d\n", twice(2),
           (int)std::is_integral_v<char8_t>,
           (int)std::is_same_v<char8_t, unsigned char>);
    return 0;
}
