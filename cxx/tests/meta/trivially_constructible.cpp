// Trivially default-constructible classes with additional non-default constructors.
// BitField<T> in Godot's core/templates/bit_field.h has a defaulted default
// constructor plus value/template constructors, and must satisfy
// std::is_trivially_constructible<BitField<T>>.
enum TrivialError { TE_OK = 0, TE_FAIL = 1 };

template <typename T>
class BitFieldLike {
    unsigned long long value;

public:
    constexpr BitFieldLike() = default;
    constexpr BitFieldLike(T p_value) : value((unsigned long long)p_value) {}
    constexpr operator T() const { return (T)value; }
};

static_assert(__is_trivially_constructible(BitFieldLike<TrivialError>));
static_assert(__is_constructible(BitFieldLike<TrivialError>));
static_assert(__is_trivially_constructible(BitFieldLike<TrivialError>, const BitFieldLike<TrivialError> &));
static_assert(sizeof(BitFieldLike<TrivialError>) == 8);

struct UserDefault {
    int x;
    UserDefault() : x(1) {}
    UserDefault(int p_x) : x(p_x) {}
};
static_assert(!__is_trivially_constructible(UserDefault));

struct DeletedDefault {
    int x;
    DeletedDefault() = delete;
    DeletedDefault(int p_x) : x(p_x) {}
};
static_assert(!__is_trivially_constructible(DeletedDefault));

struct MemberInitializer {
    int x = 1;
    MemberInitializer() = default;
    MemberInitializer(int p_x) : x(p_x) {}
};
static_assert(!__is_trivially_constructible(MemberInitializer));

struct OnlyValueCtor {
    int x;
    OnlyValueCtor(int p_x) : x(p_x) {}
};
static_assert(!__is_trivially_constructible(OnlyValueCtor));

struct AggregateLike {
    int x;
};
static_assert(__is_trivially_constructible(AggregateLike));

struct DerivedFromTrivial {
    BitFieldLike<TrivialError> field;
};
static_assert(__is_trivially_constructible(DerivedFromTrivial));

struct DerivedFromUser {
    UserDefault field;
};
static_assert(!__is_trivially_constructible(DerivedFromUser));

int main() { return 0; }
