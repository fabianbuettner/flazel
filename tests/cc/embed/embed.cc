#include "embed/c_part.h"

#include <cstdio>
#include <string_view>

namespace {
constexpr char source[] = {
#embed <embed/source.txt>
};
}

int main()
{
    const std::string_view s(source, sizeof source);
    const std::string_view g(reinterpret_cast<const char*>(flazel_embed_generated), flazel_embed_generated_size);
    if (s != "flazel source" || g != "flazel generated") {
        std::printf("source '%.*s', generated '%.*s'\n", static_cast<int>(s.size()), s.data(),
            static_cast<int>(g.size()), g.data());
        return 1;
    }
    std::puts("flazel embed ok");
}
