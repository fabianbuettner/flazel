#include <cstdio>

int hook_user();

int main() {
  std::printf("hook %d\n", hook_user());
  return 0;
}
