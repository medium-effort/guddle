#include <climits>
#include <cstdio>
#include <queue>
#include <set>
#include <vector>
struct Edge { int to; int cost; };
class Graph { std::vector<std::vector<Edge>> adj; public: explicit Graph(int n) : adj(n) {} void add(int a, int b, int c) { adj[a].push_back({b, c}); adj[b].push_back({a, c}); }
    std::vector<int> shortest(int from) const { std::vector<int> d(adj.size(), INT_MAX); using P = std::pair<int, int>; std::priority_queue<P, std::vector<P>, std::greater<P>> q; d[from] = 0; q.push({0, from});
        while (!q.empty()) { auto [dist, u] = q.top(); q.pop(); if (dist > d[u]) continue; for (const Edge& e : adj[u]) if (dist + e.cost < d[e.to]) { d[e.to] = dist + e.cost; q.push({d[e.to], e.to}); } } return d; } };
int main() { Graph g(6); g.add(0, 1, 7); g.add(0, 2, 9); g.add(0, 5, 14); g.add(1, 2, 10); g.add(1, 3, 15); g.add(2, 3, 11); g.add(2, 5, 2); g.add(3, 4, 6); g.add(4, 5, 9);
    for (int d : g.shortest(0)) std::printf("%d ", d); std::set<std::pair<int, char>> s{{2, 'b'}, {1, 'z'}, {2, 'a'}}; for (auto [n, c] : s) std::printf("%d%c ", n, c); std::printf("\n"); return 0; }
