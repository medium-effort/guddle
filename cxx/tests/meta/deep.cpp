// Templates that need each other in a long chain, asked for by many threads at once.
template <int N> struct Deep { static constexpr int v = Deep<N - 1>::v + 1; }; template <> struct Deep<0> { static constexpr int v = 0; };
template <int N> struct Fib { static constexpr long long v = Fib<N - 1>::v + Fib<N - 2>::v; }; template <> struct Fib<0> { static constexpr long long v = 0; }; template <> struct Fib<1> { static constexpr long long v = 1; };
static_assert(Deep<5>::v == 5);
static_assert(Deep<10>::v == 10);
static_assert(Deep<15>::v == 15);
static_assert(Deep<20>::v == 20);
static_assert(Deep<25>::v == 25);
static_assert(Deep<30>::v == 30);
static_assert(Deep<40>::v == 40);
static_assert(Deep<45>::v == 45);
static_assert(Deep<300>::v == 300); static_assert(Deep<299>::v == 299);
static_assert(Fib<40>::v == 102334155);
