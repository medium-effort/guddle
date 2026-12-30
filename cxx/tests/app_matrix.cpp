#include <array>
#include <cstdio>
#include <numeric>
#include <stdexcept>
#include <vector>
template <typename T, int R, int C> struct Matrix {
    std::array<std::array<T, C>, R> m{};
    T& operator()(int r, int c) { return m[r][c]; } const T& operator()(int r, int c) const { return m[r][c]; }
    template <int K> Matrix<T, R, K> operator*(const Matrix<T, C, K>& o) const { Matrix<T, R, K> x; for (int i = 0; i < R; i++) for (int j = 0; j < K; j++) for (int k = 0; k < C; k++) x(i, j) += (*this)(i, k) * o(k, j); return x; }
    friend bool operator==(const Matrix& a, const Matrix& b) { return a.m == b.m; }
    static constexpr Matrix identity() { static_assert(R == C); Matrix x; for (int i = 0; i < R; i++) x.m[i][i] = T(1); return x; }
};
enum class Op { Add, Mul };
template <class It> auto fold(It b, It e, Op op) { switch (op) { case Op::Add: return std::accumulate(b, e, 0LL); case Op::Mul: return std::accumulate(b, e, 1LL, [](long long a, long long x) { return a * x; }); } return -1LL; }
int main() {
    Matrix<double, 2, 3> a; Matrix<double, 3, 2> b; for (int i = 0; i < 2; i++) for (int j = 0; j < 3; j++) { a(i, j) = i + j; b(j, i) = i * j + 1; }
    auto c = a * b; std::printf("%.1f %.1f %.1f %.1f %d\n", c(0, 0), c(0, 1), c(1, 0), c(1, 1), c * Matrix<double, 2, 2>::identity() == c);
    std::vector<int> v(6); std::iota(v.begin(), v.end(), 1); std::printf("%lld %lld\n", fold(v.begin(), v.end(), Op::Add), fold(v.begin(), v.end(), Op::Mul)); return 0;
}
