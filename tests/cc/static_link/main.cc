#include <iostream>
#include <string>
#include <thread>

int main() {
  std::string line;
  std::thread worker([&line] { line = "flazel static ok"; });
  worker.join();
  std::cout << line << '\n';
}
