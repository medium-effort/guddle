// CTAD from an array argument for a class template with a member-template constructor taking a reference to array.
typedef unsigned long long size_t;
template <typename T>
class Span {
	const T *_ptr = nullptr;
	size_t _len = 0;
public:
	Span() = default;
	Span(const T *p_ptr, size_t p_len) : _ptr(p_ptr), _len(p_len) {}
	template <size_t N>
	constexpr Span(const T (&p_array)[N]) : _ptr(p_array), _len(N) {}
	size_t size() const { return _len; }
};
template <typename... Args>
void print_line(Args... p_args) {
	int variants[sizeof...(p_args)] = { (int)p_args... };
	(void)Span(variants);
}
int main() {
	int raw[] = { 1, 2, 3 };
	Span s(raw);
	print_line(1, 2, 3);
	return (int)(s.size() + 0);
}
