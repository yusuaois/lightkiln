// libdeflate: data survives a round trip byte for byte, and bad input is an error.
#include "check.h"

#include <libdeflate.h>

#include <cstdint>
#include <cstring>
#include <vector>

int main()
{
    SECTION("zlib round trip");
    std::vector<uint8_t> src(1 << 20);
    uint32_t s = 12345;
    for (size_t i = 0; i < src.size(); i++)
    {
        s = s * 1664525u + 1013904223u;
        // One half is smooth and the other random: both must come back unchanged.
        src[i] = i < src.size() / 2 ? static_cast<uint8_t>(i / 4096) : static_cast<uint8_t>(s >> 24);
    }
    for (int level : {1, 6, 9})
    {
        libdeflate_compressor *c = libdeflate_alloc_compressor(level);
        CHECK(c != nullptr);
        std::vector<uint8_t> packed(libdeflate_zlib_compress_bound(c, src.size()));
        const size_t n = libdeflate_zlib_compress(c, src.data(), src.size(), packed.data(), packed.size());
        libdeflate_free_compressor(c);
        CHECK(n > 0 && n < src.size());

        libdeflate_decompressor *d = libdeflate_alloc_decompressor();
        std::vector<uint8_t> back(src.size());
        size_t got = 0;
        CHECK(libdeflate_zlib_decompress(d, packed.data(), n, back.data(), back.size(), &got) == LIBDEFLATE_SUCCESS);
        CHECK(got == src.size());
        CHECK(std::memcmp(back.data(), src.data(), src.size()) == 0);

        SECTION("damaged input is refused");
        // Truncated input, output that does not fit, wrong checksum.
        CHECK(libdeflate_zlib_decompress(d, packed.data(), n / 2, back.data(), back.size(), &got) != LIBDEFLATE_SUCCESS);
        CHECK(libdeflate_zlib_decompress(d, packed.data(), n, back.data(), back.size() / 2, &got) ==
              LIBDEFLATE_INSUFFICIENT_SPACE);
        packed[n - 1] ^= 0x55;
        CHECK(libdeflate_zlib_decompress(d, packed.data(), n, back.data(), back.size(), &got) != LIBDEFLATE_SUCCESS);
        libdeflate_free_decompressor(d);
    }
    return check_summary();
}
