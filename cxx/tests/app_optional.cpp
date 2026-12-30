#include <cstdio>
#include <functional>
#include <optional>
#include <string>
#include <tuple>
#include <variant>
#include <vector>
struct Num { double v; }; struct Neg { int depth; }; using Tok = std::variant<Num, Neg, std::string>;
std::optional<int> parse(const std::string& s) { int v = 0; for (char c : s) { if (c < '0' || c > '9') return std::nullopt; v = v * 10 + (c - '0'); } if (s.empty()) return {}; return v; }
template <class... Ts> struct overloaded : Ts... { using Ts::operator()...; }; template <class... Ts> overloaded(Ts...) -> overloaded<Ts...>;
int main() {
    for (const char* s : {"42", "4x", ""}) { auto r = parse(s); std::printf("[%s] %d %d\n", s, r.has_value(), r.value_or(-1)); }
    std::vector<Tok> t{Num{1.5}, Neg{2}, std::string("abc")};
    for (auto& x : t) std::visit([](auto& y) { using T = std::decay_t<decltype(y)>; if constexpr (std::is_same_v<T, Num>) std::printf("num %.1f\n", y.v); else if constexpr (std::is_same_v<T, Neg>) std::printf("neg %d\n", y.depth); else std::printf("str %s\n", y.c_str()); }, x);
    std::vector<std::function<int(int)>> f; for (int i = 1; i <= 3; i++) f.push_back([i](int x) { return x * i; }); int s = 0; for (auto& g : f) s = g(s + 1); auto [a, b] = std::make_tuple(s, std::string("end")); std::printf("%d %s\n", a, b.c_str());
    int k = std::visit(overloaded{[](Num) { return 1; }, [](Neg) { return 2; }, [](const std::string&) { return 3; }}, t[2]); std::printf("%d\n", k); return 0;
}
