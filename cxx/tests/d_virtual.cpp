#include <stdio.h>
struct Shape { int id; Shape(int i) : id(i) {} virtual double area() const = 0; virtual int sides() { return 0; } virtual ~Shape() { printf("~Shape%d ", id); } int twice() { return sides() * 2; } };
struct Sq : public Shape { double s; Sq(double a) : Shape(1), s(a) {} double area() const override { return s * s; } int sides() override { return 4; } ~Sq() { printf("~Sq "); } };
struct Circle : public Shape { double r; Circle(double a) : Shape(2), r(a) {} double area() const override { return 3.0 * r * r; } };
double total(Shape* a, Shape& b) { return a->area() + b.area(); }
int main() { Shape* a = new Sq(3.0); Circle c(2.0); printf("%.1f %d %d\n", total(a, c), a->twice(), c.sides()); delete a; printf("\n"); return 0; }
