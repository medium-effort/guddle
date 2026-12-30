#include <cstdint>
#include <cstdio>
#include <string>
#include <string_view>
#include <vector>
#include <algorithm>
namespace bank {
class Account { public: Account(std::string owner, std::int64_t cents) : owner_(std::move(owner)), cents_(cents) { ++count_; } Account(const Account& o) : owner_(o.owner_), cents_(o.cents_) { ++count_; } ~Account() { --count_; }
    Account& operator+=(std::int64_t c) { cents_ += c; return *this; } bool operator<(const Account& o) const noexcept { return cents_ < o.cents_; } std::string_view owner() const { return owner_; } std::int64_t cents() const { return cents_; } static int count() { return count_; }
private: std::string owner_; std::int64_t cents_; static inline int count_ = 0; };
std::string money(std::int64_t c) { std::string s = std::to_string(c / 100) + "." + (c % 100 < 10 ? "0" : "") + std::to_string(c % 100); for (int i = (int)s.find('.') - 3; i > 0; i -= 3) s.insert(i, ","); return s; } }
int main() { using namespace bank; std::vector<Account> a; a.reserve(4); a.emplace_back("Ada", 1234567); a.emplace_back("Bob", 905); a.emplace_back("Cy", 100000000); a[1] += 95;
    std::stable_sort(a.begin(), a.end()); for (const Account& x : a) std::printf("%.*s %s\n", (int)x.owner().size(), x.owner().data(), money(x.cents()).c_str()); std::printf("%d ", Account::count()); a.clear(); std::printf("%d\n", Account::count()); return 0; }
