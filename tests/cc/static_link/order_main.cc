#include <cstdio>

extern "C" int order_a();

int main() { std::printf("order %d\n", order_a()); }
