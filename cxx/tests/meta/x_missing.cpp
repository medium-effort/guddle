template <bool B, class T = void> struct enable {}; template <class T> struct enable<true, T> { using type = T; };
static_assert(sizeof(typename enable<false, int>::type) == 4);
