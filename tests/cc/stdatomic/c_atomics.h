#ifndef STDATOMIC_C_ATOMICS_H
#define STDATOMIC_C_ATOMICS_H
#include <stdatomic.h>

static inline int c_atomics_add(atomic_int *counter, int n) { return atomic_fetch_add(counter, n) + n; }
#endif
