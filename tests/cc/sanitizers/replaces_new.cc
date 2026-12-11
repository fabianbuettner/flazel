// Replaces the global operator new and delete, which the sanitizer runtimes'
// C++ part also defines.
#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <new>

static int news;

void* operator new(std::size_t size) {
    ++news;
    if (void* p = std::malloc(size ? size : 1)) return p;
    throw std::bad_alloc();
}

void operator delete(void* p) noexcept { std::free(p); }

void operator delete(void* p, std::size_t) noexcept { std::free(p); }

int main() {
    const int before = news;
    // A volatile pointer escapes, so the allocation cannot be elided.
    int* volatile p = new int(0);
    delete p;
    std::puts(news == before + 1 ? "flazel replaces_new ok" : "flazel replaces_new bypassed");
    return 0;
}
