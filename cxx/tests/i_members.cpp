// Classes: default values, static members, functions defined outside the class, enum class, = default, = delete, conversions.
#include <stdio.h>
enum class Color : unsigned char { Red, Green = 5, Blue }; enum class Mode { Off, On }; enum Old { A1, B1 = 10, C1 };
class Account {
public:
    Account() = default; explicit Account(int start, const char* n = "nobody"); ~Account(); Account(const Account&) = delete; Account& operator=(const Account&) = delete;
    void add(int v = 1, int times = 1); int total() const { return money; } static int count(); static const int limit = 50; static int made; const char* name = "default"; Color color{Color::Green};
private:
    int money = 10; double rate{1.5}; int history[3] = {1, 2}; friend int peek(const Account& a);
};
int Account::made = 0; Account::Account(int start, const char* n) : name(n), money(start) { made++; } Account::~Account() { printf("~%s ", name); }
void Account::add(int v, int times) { for (int i = 0; i < times; ++i) money += v; history[2] = v; } int Account::count() { return made; } int peek(const Account& a) { return a.history[0] + a.history[1] + a.history[2] + (int)(a.rate * 2); }
template <class T> struct Stack { Stack(); ~Stack(); void push(const T& v); T pop(); int size() const; struct Item { T v; Item* next; }; private: Item* top; int n; };
template <class T> Stack<T>::Stack() : top(nullptr), n(0) {} template <class T> Stack<T>::~Stack() { while (n) pop(); } template <class T> void Stack<T>::push(const T& v) { top = new Item{v, top}; ++n; }
template <class T> T Stack<T>::pop() { Item* i = top; T r = i->v; top = i->next; delete i; --n; return r; } template <class T> int Stack<T>::size() const { return n; }
struct Meters { double v; explicit operator double() const { return v; } operator bool() const { return v != 0; } Meters operator-() const { return Meters{-v}; } Meters& operator+=(double d) { v += d; return *this; } };
struct Num { int v; Num(int a) : v(a) {} friend Num operator+(Num a, Num b) { return Num(a.v + b.v); } friend bool operator<(const Num& a, const Num& b) { return a.v < b.v; } Num& operator++() { ++v; return *this; } Num operator++(int) { Num o = *this; ++v; return o; } int operator()(int k) const { return v * k; } };
struct Cache { mutable int hits = 0; int get() const { return ++hits; } };
struct Outer { struct Inner { int a = 4; int f() { return a * 2; } }; Inner in; static int g() { return 9; } enum { Size = 6 }; int arr[Size] = {}; typedef Inner Alias; };
int with_default(int a, int b = 2, int c = 3) { return a * 100 + b * 10 + c; }
int main() {
    { Account a, b(5, "bob"), c(7); a.add(); b.add(3); b.add(2, 4); printf("%d %d %d %s %s %d\n", a.total(), b.total(), c.total(), a.name, c.name, peek(b)); printf("%d %d %d %d\n", Account::count(), Account::made, Account::limit, a.color == Color::Green); } printf("\n");
    Color k = Color::Blue; Mode m = Mode::On; switch (k) { case Color::Red: printf("red "); break; case Color::Blue: printf("blue "); break; default: printf("? "); } printf("%d %d %d %d\n", static_cast<int>(k), m == Mode::On, C1, (int)sizeof(Color));
    Stack<int> s; for (int i = 0; i < 5; i++) s.push(i * i); int x = s.pop(), y = s.pop(); printf("%d %d %d\n", x, y, s.size()); Stack<double> d; d.push(1.5); printf("%.1f\n", d.pop());
    Meters w{2.5}; w += 1; if (w) printf("%.1f %.1f\n", static_cast<double>(w), (-w).v); Num n = 3; Num o = n++ + 4; ++n; printf("%d %d %d %d\n", n.v, o.v, n < o, n(10)); const Cache cc; cc.get(); printf("%d\n", cc.get());
    Outer t; Outer::Alias al; al.a = 1; printf("%d %d %d %d %d\n", t.in.f(), al.f(), Outer::g(), Outer::Size, t.arr[5]); printf("%d %d %d\n", with_default(1), with_default(1, 5), with_default(1, 5, 7)); return 0;
}
