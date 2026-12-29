// Deeply nested template arguments: the work must not multiply with every level.
template <class T> struct B { static constexpr int depth = B<T>::x; }; template <class T> struct Id { using type = T; static constexpr int v = 1; }; template <int N> struct V { static constexpr int v = N; };
template <class A, class C> constexpr bool same = false; template <class A> constexpr bool same<A, A> = true;
static_assert(same<Id<Id<Id<Id<Id<Id<Id<Id<Id<Id<Id<Id<int>>>>>>>>>>>>::type::type, Id<Id<Id<Id<Id<Id<Id<Id<Id<Id<int>>>>>>>>>>>);
static_assert(V<V<V<V<V<V<V<V<V<V<V<V<7>::v + 1>::v + 1>::v + 1>::v + 1>::v + 1>::v + 1>::v + 1>::v + 1>::v + 1>::v + 1>::v + 1>::v == 18);
