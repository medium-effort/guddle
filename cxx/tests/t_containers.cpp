// Microsoft's <map>, <set>, <unordered_map>, <list>, <deque>, <queue> and <stack>.
#include <deque>
#include <list>
#include <map>
#include <queue>
#include <set>
#include <stack>
#include <stdio.h>
#include <string>
#include <unordered_map>
int main() {
    std::map<int, int> m; for (int i = 0; i < 20; i++) m[i * 7 % 10]++; for (auto& p : m) printf("%d:%d ", p.first, p.second); printf("\n"); std::map<std::string, int> n{{"one", 1}, {"two", 2}}; n["three"] = 3; n.erase("one"); for (auto& [k, v] : n) printf("%s=%d ", k.c_str(), v); printf("%d %d\n", (int)n.count("two"), (int)(n.find("four") == n.end())); std::set<int> s{5, 1, 4, 1}; s.insert(3); for (int x : s) printf("%d ", x); printf("%d\n", (int)s.size());
    std::unordered_map<int, int> u; for (int i = 0; i < 100; i++) u[i % 13] += i; int t = 0; for (auto& p : u) t += p.second; printf("%d %d %d\n", (int)u.size(), u[5], t); std::list<int> l{1, 2, 3}; l.push_front(0); l.remove(2); for (int x : l) printf("%d ", x); printf("\n"); std::deque<int> d; for (int i = 0; i < 10; i++) { d.push_back(i); d.push_front(-i); } printf("%d %d %d\n", d.front(), d.back(), d[10]);
    std::priority_queue<int> q; q.push(3); q.push(9); q.push(4); while (!q.empty()) { printf("%d ", q.top()); q.pop(); } std::stack<int> k; k.push(1); k.push(2); printf("%d ", k.top()); std::queue<int> z; z.push(1); z.push(2); printf("%d\n", z.front()); return 0;
}
