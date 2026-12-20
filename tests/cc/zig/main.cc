#include <cmath>
#include <print>

#include <zlib.h>

int main(int argc, char**) { std::println("flazel zig {} {}", zlibVersion(), std::hypot(3.0 * argc, 4.0)); }
