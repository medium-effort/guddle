#include <stdio.h>
#include <memory>

namespace A {
namespace B {
template <class T>
struct Box {
    static constexpr int value = 0;
};
}
}

template <>
struct A::B::Box<int> {
    static constexpr int value = 7;
};

static_assert(A::B::Box<int>::value == 7);

struct Resource;
static int freed = 0;
static char storage[1];

Resource *make_resource() {
    return reinterpret_cast<Resource *>(storage);
}

void free_resource(Resource *p) {
    if (p) {
        ++freed;
    }
}

template <>
struct std::default_delete<Resource> {
    void operator()(Resource *p) const {
        free_resource(p);
    }
};

int main() {
    {
        std::unique_ptr<Resource> p(make_resource());
    }
    printf("%d\n", freed);
    return freed == 1 ? 0 : 1;
}
