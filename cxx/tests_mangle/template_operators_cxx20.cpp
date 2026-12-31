namespace ops {

template <class T>
struct Box {
    T v;
    Box(T x) : v(x) {}
};

template <class T>
bool operator<(const Box<T>& a, const Box<T>& b) { return a.v < b.v; }

template <class T>
bool operator==(const Box<T>& a, const Box<T>& b) { return a.v == b.v; }

template <class T>
bool operator!=(const Box<T>& a, const Box<T>& b) { return a.v != b.v; }

template <class T>
int operator+(const Box<T>& a, const Box<T>& b) { return (int)(a.v + b.v); }

template <class T>
bool operator>(const Box<T>& a, const Box<T>& b) { return b.v < a.v; }

template <class T>
int operator<=>(const Box<T>& a, const Box<T>& b) {
    return a.v < b.v ? -1 : a.v > b.v ? 1 : 0;
}

int use() {
    Box<int> a(1), b(2);
    return (a < b) + (a > b) + (a == b) + (a != b) + (a + b) + ((a <=> b) < 0 ? 1 : 0);
}

} // namespace ops
