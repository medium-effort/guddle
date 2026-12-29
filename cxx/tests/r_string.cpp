// Microsoft's <string> and <string_view>.
#include <stdio.h>
#include <string>
#include <string_view>
#include <vector>
std::string join(const std::vector<std::string>& v, const std::string& sep) { std::string r; for (size_t i = 0; i < v.size(); i++) { if (i) r += sep; r += v[i]; } return r; } int count(std::string_view s, char c) { int n = 0; for (char x : s) n += x == c; return n; }
int main() {
    std::string s = "hello"; s += ", world"; std::string t = s + "!"; printf("%s %d %d %d\n", t.c_str(), (int)t.size(), (int)t.find("world"), (int)t.find('z')); std::string u = t.substr(7, 5); u[0] = 'W'; u.insert(0, "big "); u.append(3, '.'); printf("%s %c %c\n", u.c_str(), u.front(), u.back());
    printf("%s\n", join({"a", "bc", "a much longer text than fits into the object itself", "d"}, " - ").c_str()); printf("%d %d %d %d\n", s == "hello, world", s < t, t.compare(s) > 0, count("mississippi", 's')); std::string n = std::to_string(12345) + "/" + std::to_string(-7); printf("%s %d %.2f\n", n.c_str(), std::stoi("42") + 1, std::stod("2.5"));
    t.replace(0, 5, "HELLO"); t.erase(5, 1); printf("%s\n", t.c_str()); t.clear(); printf("%d\n", (int)t.empty()); std::string m = std::move(s); printf("%s %d\n", m.c_str(), (int)s.size()); std::wstring w = L"wide"; w += L" text"; printf("%d %d\n", (int)w.size(), (int)w[5]); std::string_view v = "a view"; printf("%d %d\n", (int)v.size(), (int)v.substr(2).find('e')); std::vector<std::string> l{"pear", "fig", "apple"}; for (auto& x : l) printf("%s ", x.c_str()); printf("\n"); return 0;
}
