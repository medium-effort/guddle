#include <algorithm>
#include <cstdio>
#include <string>
#include <vector>

int main() {
    std::vector<std::string> words = {"graphics", "a", "on", "compiled", "was", "this"};
    std::reverse(words.begin(), words.end());
    std::string line;
    for (const auto& w : words) line += w + " ";
    std::sort(words.begin(), words.end(), [](const std::string& a, const std::string& b) { return a.size() < b.size(); });
    std::printf("%scard\nShortest word: %s, longest: %s\n", line.c_str(), words.front().c_str(), words.back().c_str());
}
