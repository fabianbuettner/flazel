#include <cstdio>
#include <cstring>

// Runs the tool argv[1] names and expects its "z <version>" line.
int main(int argc, char** argv) {
  if (argc != 2) return 2;
  FILE* tool = popen(argv[1], "r");
  if (tool == nullptr) return 3;
  char line[64] = {};
  const bool read = std::fgets(line, sizeof line, tool) != nullptr;
  const int status = pclose(tool);
  std::printf("tool printed: %s", line);
  return read && status == 0 && std::strncmp(line, "z ", 2) == 0 ? 0 : 1;
}
