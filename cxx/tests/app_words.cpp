#include <algorithm>
#include <cctype>
#include <cstdio>
#include <map>
#include <string>
#include <vector>
static std::vector<std::string> split(const std::string& text) {
    std::vector<std::string> out; std::string cur;
    for (char c : text) { if (std::isalpha((unsigned char)c)) cur += (char)std::tolower((unsigned char)c); else if (!cur.empty()) { out.push_back(cur); cur.clear(); } }
    if (!cur.empty()) out.push_back(std::move(cur)); return out;
}
int main() {
    const std::string text = "The quick brown fox jumps over the lazy dog. The dog sleeps; the fox does not!";
    std::map<std::string, int> count; for (const auto& w : split(text)) ++count[w];
    std::vector<std::pair<std::string, int>> v(count.begin(), count.end());
    std::sort(v.begin(), v.end(), [](const auto& a, const auto& b) { return a.second != b.second ? a.second > b.second : a.first < b.first; });
    for (size_t i = 0; i < v.size() && i < 5; ++i) std::printf("%s: %d\n", v[i].first.c_str(), v[i].second);
    auto longest = std::max_element(v.begin(), v.end(), [](auto& a, auto& b) { return a.first.size() < b.first.size(); });
    std::printf("longest: %s\n", longest->first.c_str()); return (int)v.size();
}
