#include <math.h>
#include <stdlib.h>

#include <atomic>
#include <cstdio>
#include <string>

// libstdc++'s math.h and stdlib.h, ahead of libc's, overload ::abs for double.
static_assert(sizeof(::abs(1.5)) == sizeof(double));

int main() {
    std::atomic<int> counter{40};
    counter.fetch_add(2);
    std::string const message = "flazel stdatomic c++ ok";
    if (counter.load() != 42) {
        std::puts("wrong count");
        return 1;
    }
    std::puts(message.c_str());
    return 0;
}
