template <class T> struct A { static constexpr int v = 1; }; template <class T> struct A<T*> { static constexpr int v = 2; };
static_assert(A<int*>::v == 1);
