// Constrained conversion-function templates must respect their enable_if parameter type.
#include <type_traits>

enum class Mode : int { First = 1 };

struct Other {};

struct Value {
    template <typename T, std::enable_if_t<std::is_enum_v<T>, int> = 0>
    operator T() const {
        return static_cast<T>(1);
    }
};

static_assert(std::is_convertible_v<Value, Mode>, "enum conversion is allowed");
static_assert(!std::is_convertible_v<Value, Other>, "non-enum class conversion is forbidden");
static_assert(!std::is_convertible_v<Value, int>, "non-enum scalar conversion is forbidden");

int main() {
    Value v;
    Mode m = v;
    return m == Mode::First ? 0 : 1;
}
