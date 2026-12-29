// Templates without any header: specialization, SFINAE, packs, aliases, namespaces, constants.
namespace n { namespace in { struct A { typedef int T; enum { five = 5, six }; static constexpr int k = 3; }; } using in::A; template <class T> struct Box { using type = T; template <class U> struct rebind { using other = Box<U>; }; }; }
template <class T, class U> constexpr bool same = false; template <class T> constexpr bool same<T, T> = true;
static_assert(same<n::A::T, int>); static_assert(!same<n::A::T, long>); static_assert(n::A::six == 6); static_assert(n::in::A::k * 2 + 1 == 7);
static_assert(same<n::Box<int>::rebind<char>::other::type, char>);
template <class T> struct Kind { static constexpr int v = 0; }; template <class T> struct Kind<T*> { static constexpr int v = 1 + Kind<T>::v; }; template <class T> struct Kind<const T> { static constexpr int v = 100; };
template <class T, int N> struct Kind<T[N]> { static constexpr int v = 1000 + N; }; template <> struct Kind<char> { static constexpr int v = -1; }; template <class R, class... A> struct Kind<R(A...)> { static constexpr int v = 5000 + sizeof...(A); };
static_assert(Kind<int>::v == 0); static_assert(Kind<int***>::v == 3); static_assert(Kind<const int>::v == 100); static_assert(Kind<char*>::v == 0); static_assert(Kind<long[7]>::v == 1007); static_assert(Kind<void(int, char, long)>::v == 5003);
template <bool B, class T = void> struct enable {}; template <class T> struct enable<true, T> { using type = T; }; template <class...> using void_t = void;
template <class T, class = void> constexpr bool has_type = false; template <class T> constexpr bool has_type<T, void_t<typename T::type>> = true;
static_assert(has_type<n::Box<int>>); static_assert(!has_type<int>); static_assert(!has_type<n::A>); static_assert(has_type<enable<true>>); static_assert(!has_type<enable<false>>);
template <int N, class = void> struct Fib { static constexpr long long v = Fib<N - 1>::v + Fib<N - 2>::v; }; template <int N> struct Fib<N, typename enable<(N < 2)>::type> { static constexpr long long v = N; };
static_assert(Fib<20>::v == 6765); static_assert(Fib<1>::v == 1);
template <class T, class... R> struct Count { static constexpr int v = 1 + Count<R...>::v; }; template <class T> struct Count<T> { static constexpr int v = 1; }; static_assert(Count<int, char, long, int*>::v == 4);
template <class... T> struct List { template <class U> static constexpr int has = (0 + ... + (same<T, U> ? 1 : 0)); static constexpr bool all = (same<T, int> && ...); static constexpr bool any = (same<T, int> || ...); }; static_assert(List<int, char, int>::has<int> == 2);
static_assert(List<int, int>::all && !List<int, char>::all && List<char, int>::any && !List<char>::any && List<>::all && !List<>::any);
template <template <class...> class F, class... A> struct Apply { using type = F<A...>; }; static_assert(same<Apply<List, int, char>::type, List<int, char>>); static_assert(!same<Apply<List, int>::type, List<char>>);
template <class T> struct Un; template <template <class> class F, class A> struct Un<F<A>> { using arg = A; using swap = F<A*>; }; static_assert(same<Un<n::Box<long>>::swap, n::Box<long*>>);
template <class A, class B> struct Two { static constexpr int v = 0; }; template <class A> struct Two<A, A> { static constexpr int v = 1; }; template <class A> struct Two<A*, A*> { static constexpr int v = 2; }; template <class A, class B> struct Two<A*, B*> { static constexpr int v = 3; };
static_assert(Two<int, char>::v == 0 && Two<int, int>::v == 1 && Two<int*, int*>::v == 2 && Two<int*, char*>::v == 3);
template <class T> T&& make(); static_assert(same<decltype(make<int>()), int&&>); static_assert(same<decltype(make<int&>()), int&>); static_assert(same<decltype(make<int>() + make<double>()), double>); static_assert(same<decltype(*make<const char*>()), const char&>);
template <class T, class = decltype(*make<T>())> constexpr int deref(int) { return 1; }
template <class T, class = void> struct can_deref { static constexpr bool v = false; }; template <class T> struct can_deref<T, void_t<decltype(*make<T>())>> { static constexpr bool v = true; }; static_assert(can_deref<int*>::v && !can_deref<int>::v);
struct D1 : n::A { char c; short s; double d; }; struct Em {}; struct D2 : Em { int x[3]; char c; }; union Uu { char c[9]; int i; }; static_assert(sizeof(D1) == 16 && alignof(D1) == 8 && sizeof(Em) == 1 && sizeof(D2) == 16 && sizeof(Uu) == 12); static_assert(D1::k == 3);
enum class Color : unsigned char { red = 3, green, blue = red + 10 }; static_assert(sizeof(Color) == 1 && static_cast<int>(Color::green) == 4 && (int)Color::blue == 13);
static_assert(-1 > 0u && (unsigned char)300 == 44 && (1 ? -7 / 2 : 0) == -3 && -7 % 3 == -1 && (5 & 3 | 8) == 9 && 1 << 4 == 16 && 0xFFull == 255 && 'a' + 1 == 98 && 1'000 == 1000 && ~0 == -1 && !false);
