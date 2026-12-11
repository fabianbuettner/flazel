#include "static_link/zuse.h"

#include <zlib.h>

const char* zuse_version() { return zlibVersion(); }
