// Reads the byte after a heap block: a read, so no allocator's own checks trip.
#include <stdio.h>
#include <stdlib.h>

static volatile size_t size = 7;

int main(void) {
    char *const block = malloc(size);
    if (!block) return 1;
    volatile char past = block[size];
    (void)past;
    free(block);
    puts("flazel heap_overflow unchecked");
    return 0;
}
