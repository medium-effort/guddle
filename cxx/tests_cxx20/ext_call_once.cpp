#include <stdio.h>
#include <mutex>

int main() {
    std::once_flag once;
    int value = 0;
    std::call_once(once, [&value]() { value += 1; });
    std::call_once(once, [&value]() { value += 10; });
    printf("%d\n", value);
    return value == 1 ? 0 : 1;
}
