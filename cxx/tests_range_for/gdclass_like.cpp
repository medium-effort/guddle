namespace godot_like {

struct String {
    int v;
    String() : v(1) {}
    explicit String(int x) : v(x) {}
};

struct Wrapped {
    virtual ~Wrapped() {}
    String _to_string() const { return String(2); }
};

struct Object : public Wrapped {
    String _to_string() const { return String(3); }
};

template <bool C, typename T = void>
struct EnableIf {
    typedef T type;
};

template <typename, typename>
struct TypesAreSame {
    static bool const value = false;
};

template <typename A>
struct TypesAreSame<A, A> {
    static bool const value = true;
};

template <auto A, auto B>
struct FunctionsAreSame {
    static bool const value = false;
};

template <auto A>
struct FunctionsAreSame<A, A> {
    static bool const value = true;
};

struct Base {
    static void bind_methods();
    static void common();
};

struct Derived : Base {
    static void bind_methods();
};

static_assert(TypesAreSame<String, String>::value, "same types");
static_assert(!TypesAreSame<String, int>::value, "different types");
static_assert(FunctionsAreSame<Derived::bind_methods, Derived::bind_methods>::value, "same function");
static_assert(!FunctionsAreSame<Derived::bind_methods, Base::bind_methods>::value, "Different functions");

int twice(int x) { return x * 2; }

struct Driver {
    static String (Wrapped::*get_to_string())() const {
        return (String (Wrapped::*)() const) & Object::_to_string;
    }
    static int (*get_func())(int) {
        return &twice;
    }
};

struct ExplicitCopy {
    int v;
    ExplicitCopy() : v(1) {}
    explicit ExplicitCopy(const ExplicitCopy &o) : v(o.v) {}
};

struct Holder {
    ExplicitCopy a;
    int z;
};

} // namespace godot_like

using namespace godot_like;

int main() {
    String (Wrapped::*to_text)() const = Driver::get_to_string();
    Object o;
    if ((o.*to_text)().v != 3) return 1;
    if (Driver::get_func()(21) != 42) return 2;
    Holder h;
    h.a.v = 7;
    h.z = 9;
    Holder k = h;
    if (k.a.v != 7 || k.z != 9) return 3;
    return 0;
}
