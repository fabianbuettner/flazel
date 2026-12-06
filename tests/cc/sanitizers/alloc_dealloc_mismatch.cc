// Frees with free() what new[] allocated: ASan finds it through its operator new.
#include <cstdio>
#include <cstdlib>

static char *volatile block;

int main() {
    block = new char[8];
    std::free(block);
    std::puts("flazel alloc_dealloc_mismatch unchecked");
    return 0;
}
