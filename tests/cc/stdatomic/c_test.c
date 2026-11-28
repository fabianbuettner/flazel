#include <stdatomic.h>
#include <stdio.h>

int main(void) {
    atomic_int counter = 40;
    atomic_fetch_add(&counter, 2);
    if (atomic_load(&counter) != 42) {
        puts("wrong count");
        return 1;
    }
    puts("flazel stdatomic c ok");
    return 0;
}
