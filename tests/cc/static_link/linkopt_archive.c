#include <stddef.h>
#include <stdio.h>

size_t cxx_len(const char* s);

int main(void) {
  printf("linkopt archive %zu\n", cxx_len("abc"));
  return 0;
}
