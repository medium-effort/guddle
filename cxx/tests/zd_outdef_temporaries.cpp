// Out-of-class member template of a class template (two template headers), a full expression with more than
// 16 non-trivial temporaries, and const/volatile member overload ranking on a derived class.
#include <stdio.h>
template <typename T>
struct Box {
	T value;
	Box() : value(0) {}
	template <bool Double = false>
	int set(T v);
};
template <typename T>
template <bool Double>
int Box<T>::set(T v) {
	if constexpr (Double) {
		value = v + v;
	} else {
		value = v;
	}
	return (int)value;
}
struct S {
	int v;
	explicit S(int x) : v(x) {}
	S(const S &o) : v(o.v) {}
	~S() {}
};
int chain() {
	int total = S(1).v + S(2).v + S(3).v + S(4).v + S(5).v + S(6).v + S(7).v + S(8).v + S(9).v + S(10).v + S(11).v + S(12).v + S(13).v + S(14).v + S(15).v + S(16).v + S(17).v + S(18).v + S(19).v + S(20).v;
	return total;
}
struct A {
	int get() const { return 11; }
};
struct B : A {
	using A::get;
	int get() const volatile { return 22; }
};
int pick(const B &b) { return b.get(); }
int pick(B &b) { return b.get(); }
int pick(const volatile B &b) { return b.get(); }
int main() {
	Box<int> box;
	printf("%d %d %d %d\n", box.set<true>(5), box.set<false>(7), chain(), pick(B()));
	B b;
	const volatile B cvb = b;
	printf("%d %d\n", pick(b), pick(cvb));
	return 0;
}
