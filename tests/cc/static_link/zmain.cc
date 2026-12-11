#include <cstdio>
#include <thread>

#include "static_link/zuse.h"

int main() {
  const char* version = nullptr;
  std::thread worker([&version] { version = zuse_version(); });
  worker.join();
  std::printf("z %s\n", version);
}
