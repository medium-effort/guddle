#include <stdio.h>
#include <string>
#include <vector>
#include <list>
#include <algorithm>
#include <compare>

int main() {
    std::list<int> xs;
    xs.push_back(1);
    xs.push_back(2);
    xs.push_back(3);
    std::list<int>::iterator last = std::prev(xs.end());
    std::list<int>::iterator first = std::next(xs.begin());
    std::list<int>::iterator adv = xs.begin();
    std::advance(adv, 2);

    std::vector<std::string> v;
    v.push_back("pear");
    v.push_back("apple");
    v.push_back("orange");
    std::sort(v.begin(), v.end());

    std::string x = "apple", y = "banana";
    int lt = (x < y) ? 1 : 0;
    int le = (x <= y) ? 1 : 0;
    int gt = (x > y) ? 1 : 0;
    int ge = (x >= y) ? 1 : 0;
    int eq = (x == y) ? 1 : 0;
    int ne = (x != y) ? 1 : 0;
    std::strong_ordering ord = x <=> y;
    int neg = (ord < 0) ? 1 : 0;
    int a = 3, b = 3;
    std::strong_ordering same = a <=> b;
    int zero = (same == 0) ? 1 : 0;

    printf("%d %d %d %s %s %s %d %d %d %d %d %d %d %d\n",
           *last + *first, *adv, 3, v[0].c_str(), v[1].c_str(), v[2].c_str(),
           lt, le, gt, ge, eq, ne, neg, zero);
    return 0;
}
