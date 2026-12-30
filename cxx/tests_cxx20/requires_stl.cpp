#include <stdio.h>
#include <type_traits>
#include <atomic>

static_assert(std::is_integral_v<char8_t>);
static_assert(!std::is_same_v<char8_t, unsigned char>);

int main() {
    std::atomic<int> value{4};
    value.store(7);
    printf("%d\n", value.load(std::memory_order_seq_cst));
    return 0;
}
