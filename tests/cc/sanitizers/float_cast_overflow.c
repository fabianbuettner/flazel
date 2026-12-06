#include <stdio.h>

static volatile double big = 1e10;

int main(void) {
    volatile int converted = (int)big;
    (void)converted;
    puts("flazel float_cast_overflow unchecked");
    return 0;
}
