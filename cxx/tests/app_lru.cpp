#include <cstdio>
#include <list>
#include <string>
#include <unordered_map>
#include <utility>
template <typename K, typename V> class LruCache {
    using Item = std::pair<K, V>; std::list<Item> items; std::unordered_map<K, typename std::list<Item>::iterator> where; std::size_t cap;
public:
    explicit LruCache(std::size_t n) : cap(n) {}
    void put(const K& k, V v) { auto it = where.find(k); if (it != where.end()) items.erase(it->second); items.emplace_front(k, std::move(v)); where[k] = items.begin(); if (items.size() > cap) { where.erase(items.back().first); items.pop_back(); } }
    const V* get(const K& k) { auto it = where.find(k); if (it == where.end()) return nullptr; items.splice(items.begin(), items, it->second); return &it->second->second; }
    std::size_t size() const { return items.size(); }
};
int main() {
    LruCache<std::string, int> c(3); c.put("a", 1); c.put("b", 2); c.put("c", 3); c.get("a"); c.put("d", 4);
    for (const char* k : {"a", "b", "c", "d"}) { if (auto p = c.get(k)) std::printf("%s=%d ", k, *p); else std::printf("%s gone ", k); }
    std::printf("size %zu\n", c.size()); return 0;
}
