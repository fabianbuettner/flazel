#include <limits.h>
#include <stdio.h>

static volatile int big = INT_MAX;

int main(void) {
    volatile int sum = big + 1;
    (void)sum;
    puts("flazel signed_overflow unchecked");
    return 0;
}
