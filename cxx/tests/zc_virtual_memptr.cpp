// Pointers to virtual member functions dispatch through the object's table, including through template wrappers
// whose parameter is a member-function-pointer with a pack.
#include <stdio.h>
struct Base {
	virtual int f(int x) const { return x + 1; }
	virtual int g(double d) { return (int)d; }
	virtual ~Base() {}
};
struct Derived : Base {
	int f(int x) const override { return x + 10; }
	int g(double d) override { return (int)d + 20; }
};
template <typename T, typename R, typename... P>
R call_ptr(T *obj, R (T::*m)(P...) const, P... args) { return (obj->*m)(args...); }
template <typename T, typename R, typename... P>
R call_ptr(T *obj, R (T::*m)(P...), P... args) { return (obj->*m)(args...); }
int main() {
	Derived d;
	Base b;
	Base *p = &d;
	int (Base::*mf)(int) const = &Base::f;
	printf("%d %d %d\n", (d.*mf)(5), (p->*mf)(6), call_ptr(p, &Base::f, 7));
	int (Base::*mg)(double) = &Base::g;
	printf("%d %d %d\n", (d.*mg)(1.5), call_ptr(&d, &Derived::g, 2.5), (b.*mg)(3.5));
	int (Derived::*df)(int) const = &Derived::f;
	printf("%d\n", (d.*df)(8));
	return 0;
}
