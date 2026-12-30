namespace ops {
class Box {
public:
    int v;
    Box();
    explicit Box(int x);
    Box(const Box& o);
    ~Box();
    Box& operator=(const Box& o);
    Box operator+(const Box& o) const;
    Box& operator+=(int x);
    Box& operator++();
    int operator()(int k) const;
    int operator[](int k) const;
    explicit operator bool() const;
    int operator-() const;
    void set(int x);
    int get() const;
protected:
    void prot(int x);
    static int prot_count();
private:
    void priv(int x);
    static int priv_count();
    int secret;
    friend int use_box(Box& a, const Box& b);
};
int Box::prot_count() { return 1; }
int Box::priv_count() { return 2; }
Box::Box() : v(0), secret(0) {}
Box::Box(int x) : v(x), secret(x) {}
Box::Box(const Box& o) : v(o.v), secret(o.secret) {}
Box::~Box() {}
Box& Box::operator=(const Box& o) { v = o.v; secret = o.secret; return *this; }
Box Box::operator+(const Box& o) const { return Box(v + o.v); }
Box& Box::operator+=(int x) { v += x; return *this; }
Box& Box::operator++() { ++v; return *this; }
int Box::operator()(int k) const { return v * k; }
int Box::operator[](int k) const { return v + k; }
Box::operator bool() const { return secret != 0; }
int Box::operator-() const { return -v; }
void Box::set(int x) { v = x; }
int Box::get() const { return v; }
void Box::prot(int x) { v += x; prot_count(); }
void Box::priv(int x) { v -= x; priv_count(); }
int use_box(Box& a, const Box& b) {
    a.prot(1);
    a.priv(2);
    Box c = a + b;
    c += 3;
    ++c;
    return c(2) + c[1] + (int)(bool)c + (-c) + c.get();
}
} // namespace ops
