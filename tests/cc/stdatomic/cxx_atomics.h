#ifndef STDATOMIC_CXX_ATOMICS_H
#define STDATOMIC_CXX_ATOMICS_H
#include <atomic>
#include <string>

inline std::string cxx_atomics_add(std::atomic<int>& counter, int n) { return std::to_string(counter.fetch_add(n) + n); }
#endif
