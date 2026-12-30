#include <cstdio>
#include <cstring>
#include <vector>
#include <algorithm>
struct Vec3 { float x{}, y{}, z{}; Vec3 operator+(const Vec3& o) const { return {x + o.x, y + o.y, z + o.z}; } float dot(const Vec3& o) const { return x * o.x + y * o.y + z * o.z; } };
template <typename T> class Stack { T* data = nullptr; int n = 0, cap = 0; public: Stack() = default; Stack(const Stack&) = delete; Stack& operator=(const Stack&) = delete; ~Stack() { delete[] data; } void push(T v) { if (n == cap) { cap = cap ? cap * 2 : 2; T* d = new T[cap]; std::copy(data, data + n, d); delete[] data; data = d; } data[n++] = v; } T pop() { return data[--n]; } bool empty() const { return !n; } };
int main() { struct Cmp { bool operator()(int a, int b) const { return a > b; } }; std::vector<int> v{3, 1, 2}; std::sort(v.begin(), v.end(), Cmp{}); for (int x : v) std::printf("%d ", x);
    Stack<Vec3> s; for (int i = 0; i < 5; i++) s.push({(float)i, 1, 2}); Vec3 t; while (!s.empty()) t = t + s.pop(); std::printf("%.1f %.1f\n", t.x, t.dot({1, 2, 3}));
    int (Vec3::*none)() = nullptr; (void)none; auto end = std::remove_if(v.begin(), v.end(), [](int x) { return x % 2; }); v.erase(end, v.end()); std::printf("%zu\n", v.size()); return 0; }
