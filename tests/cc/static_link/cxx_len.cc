// Needs libstdc++, which nothing else in the program it links into references.
#include <cstddef>
#include <string>

extern "C" std::size_t cxx_len(const char* s) { return std::string(s).size(); }
