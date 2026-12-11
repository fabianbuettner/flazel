#include <cmakeonly.h>

#include <cstdio>

int main() {
  std::puts(CMAKEONLY_LINE);
  return 0;
}
