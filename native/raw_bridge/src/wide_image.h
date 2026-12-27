// Wide-range linear DNG → "wide image" for rendering: upright, white balance, linear sRGB, encoded,
// split into high and low bytes.
#ifndef LIGHTKILN_WIDE_IMAGE_H
#define LIGHTKILN_WIDE_IMAGE_H

#include "wide_dng.h"

namespace lightkiln
{
    namespace wide
    {
        // Brightest linear value it can hold, where 1 is white at first view.
        constexpr float kTop = 16;

        // How to get linear sRGB from the values in the file, which part of it is the picture, and
        // how to rotate that.
        struct Look
        {
            // Upper left corner and size of the visible area in the main image, without rotation.
            int left = 0, top = 0, width = 0, height = 0;
            // flip of LibRaw: 0, 3, 5 or 6
            int flip = 0;
            // Multiplier per channel, applied first. Then clipped channels are filled in.
            float gain[3] = {1, 1, 1};
            // Matrix applied next (camera → linear sRGB, row-major).
            float matrix[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1};
        };

        // Linear value → 16 bits: P(linear) ÷ P(kTop), where P is the sRGB encoding function,
        // extended above 1 by its power function.
        uint16_t encode(float linear);

        // Reads the whole image into out with 8 bytes per pixel: high bytes of the three channels,
        // 255, their low bytes, 255. Row-major and upright (width and height are swapped when flip
        // contains 4). Several threads each decode their own blocks.
        Status develop(const Bytes &file, const Layout &layout, const Look &look, int threads,
                       const std::function<bool()> &cancelled, uint8_t *out);
    } // namespace wide
} // namespace lightkiln

#endif // LIGHTKILN_WIDE_IMAGE_H
