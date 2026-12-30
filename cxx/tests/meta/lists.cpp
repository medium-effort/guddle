template <class A, class B> struct same { static constexpr bool v = false; }; template <class A> struct same<A, A> { static constexpr bool v = true; };
template <class...> struct ML; template <class A> struct one {}; template <class A, class... R> struct many {}; template <class A, class B> struct two {};
template <class L> struct front_; template <template <class...> class L, class F, class... R> struct front_<L<F, R...>> { using type = F; }; template <class L> using front = typename front_<L>::type;
template <class L> struct pop_; template <template <class...> class L, class F, class... R> struct pop_<L<F, R...>> { using type = L<R...>; }; template <class L> using pop = typename pop_<L>::type;
static_assert(same<front<ML<int, char>>, int>::v);
static_assert(same<front<ML<int>>, int>::v);
static_assert(same<front<one<int>>, int>::v);
static_assert(same<front<many<int, char, long>>, int>::v);
static_assert(same<front<two<int, char>>, int>::v);
static_assert(same<pop<ML<int, char>>, ML<char>>::v);
static_assert(same<pop<ML<int>>, ML<>>::v);

template <class L> struct size_; template <template <class...> class L, class... R> struct size_<L<R...>> { static constexpr int n = sizeof...(R); template <template <class...> class M> using to = M<R...>; };
static_assert(size_<ML<int, char, long>>::n == 3 && size_<many<int, char>>::n == 2 && size_<two<int, char>>::n == 2 && size_<ML<>>::n == 0);
static_assert(same<size_<many<int, char>>::to<ML>, ML<int, char>>::v);
template <template <class...> class L, class... R> constexpr int len(const L<R...>*) { return sizeof...(R); } static_assert(len((many<int, char, long>*)0) == 3);
int main() { return 0; }
