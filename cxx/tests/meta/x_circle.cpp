template <int N> struct B; template <int N> struct A { static constexpr int v = B<N>::v; }; template <int N> struct B { static constexpr int v = A<N>::v; };
static_assert(A<1>::v == 0);
