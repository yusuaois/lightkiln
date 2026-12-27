// Decodes the JPEG XL data in a DNG, as a bare codestream or in a container. Returns the colors
// tagged in the stream, without conversion.
#ifndef LIGHTKILN_JXL_DECODE_H
#define LIGHTKILN_JXL_DECODE_H

#include "wide_dng.h"

namespace lightkiln
{
    namespace wide
    {
        // Expected properties. A stream that does not match them is corrupt.
        struct JxlImage
        {
            int width = 0, height = 0;
            // true: float. false: uint16_t with a full scale of 2^bits − 1.
            bool floating = false;
            int bits = 16;
        };

        // Receives n pixels of row y, starting at x, as 3 floats or 3 uint16_t each. Called on
        // several threads at once, with different pixels.
        using JxlRow = std::function<void(size_t x, size_t y, size_t n, const void *rgb)>;

        // Memory is limited in proportion to the number of pixels. The result does not depend on
        // threads.
        Status decode_jxl(const uint8_t *data, size_t size, const JxlImage &image, int threads,
                          const std::function<bool()> &cancelled, const JxlRow &on_row);
    } // namespace wide
} // namespace lightkiln

#endif // LIGHTKILN_JXL_DECODE_H
