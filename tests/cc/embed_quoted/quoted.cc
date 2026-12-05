// A quoted #embed: clang looks the file up beside the includer's real path,
// outside the sandbox; gcc beside the symlink.
static const unsigned char data[] = {
#embed "data.bin"
};

unsigned char quoted_embed_first() {
    return data[0];
}
