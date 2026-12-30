namespace alpha {
namespace beta {
struct Base {
    int value;
    Base();
    explicit Base(int v);
    virtual ~Base();
    virtual int get() const;
    int add(int x) const;
    static int made;
    void bump(unsigned long long v);
};
int Base::made = 0;
Base::Base() : value(0) { ++made; }
Base::Base(int v) : value(v) { ++made; }
Base::~Base() {}
int Base::get() const { return value; }
int Base::add(int x) const { return value + x; }
void Base::bump(unsigned long long v) { value += (int)v; }
struct Derived : Base {
    int scale;
    Derived(int v, int s);
    virtual ~Derived();
    virtual int get() const;
    int scale_it(const Base& other, int factor) const;
};
Derived::Derived(int v, int s) : Base(v), scale(s) {}
Derived::~Derived() {}
int Derived::get() const { return value * scale; }
int Derived::scale_it(const Base& other, int factor) const { return (other.get() + value) * factor; }
int use_base(const Base& a, const Base& b, int x) { return a.add(x) + b.get(); }
int use_derived(Derived& d, const Base& b) { return d.scale_it(b, 3) + d.get(); }
int g_counter = 7;
const char* g_label = "label";
double g_ratio = 1.5;
} // namespace beta
} // namespace alpha
