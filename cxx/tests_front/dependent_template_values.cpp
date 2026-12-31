// Dependent variable-template values in partial-specialization SFINAE.
#include <type_traits>

template <typename T, typename = void>
struct IntegralOnly {
    static constexpr int value = 0;
};
template <typename T>
struct IntegralOnly<T, std::enable_if_t<std::is_integral_v<T>>> {
    static constexpr int value = 1;
};

template <typename T, typename = void>
struct SameInt {
    static constexpr int value = 0;
};
template <typename T>
struct SameInt<T, std::enable_if_t<std::is_same_v<T, int>>> {
    static constexpr int value = 2;
};

template <typename T, typename = void>
struct EnumOrInt {
    static constexpr int value = 0;
};
template <typename T>
struct EnumOrInt<T, std::enable_if_t<std::is_enum_v<T>>> {
    static constexpr int value = 4;
};

static_assert(IntegralOnly<int>::value == 1, "int is integral");
static_assert(IntegralOnly<float>::value == 0, "float is not integral");
static_assert(SameInt<int>::value == 2, "int is int");
static_assert(SameInt<float>::value == 0, "float is not int");
static_assert(EnumOrInt<unsigned>::value == 0, "unsigned is not an enum");

int main() {
    return 0;
}
