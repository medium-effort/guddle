#include <cstdio>
#include <memory>
#include <vector>
#include <string>
#include <cmath>
class Shape { public: virtual ~Shape() = default; virtual double area() const = 0; virtual std::string name() const { return "shape"; } };
class Circle : public Shape { double r; public: explicit Circle(double r) : r(r) {} double area() const override { return 3.14159265358979 * r * r; } std::string name() const override { return "circle"; } };
class Rect : public Shape { protected: double w, h; public: Rect(double w, double h) : w(w), h(h) {} double area() const override { return w * h; } std::string name() const override { return "rect"; } };
class Square final : public Rect { public: explicit Square(double s) : Rect(s, s) {} std::string name() const override { return "square"; } };
int main() {
    std::vector<std::unique_ptr<Shape>> shapes;
    shapes.push_back(std::make_unique<Circle>(1.5)); shapes.push_back(std::make_unique<Rect>(2.0, 3.5)); shapes.emplace_back(new Square(4));
    double total = 0; for (const auto& s : shapes) { std::printf("%-8s %.3f\n", s->name().c_str(), s->area()); total += s->area(); }
    std::printf("total %.3f, root %.4f\n", total, std::sqrt(total)); return 0;
}
