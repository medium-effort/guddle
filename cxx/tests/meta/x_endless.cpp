template <int N> struct Endless { static constexpr int v = Endless<N + 1>::v; };
static_assert(Endless<0>::v == 0);
