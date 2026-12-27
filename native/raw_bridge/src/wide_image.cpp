#include "wide_image.h"

#include <algorithm>
#include <cmath>
#include <cstring>

namespace
{
    // End of the linear segment of the sRGB encoding function.
    constexpr float kLinearEnd = 0.0031308f;
    // The power segment uses a table with 256 cells per stop and linear interpolation inside a
    // cell.
    constexpr int kFirstExponent = -9;
    constexpr int kLastExponent = 4;
    constexpr int kStepBits = 8;
    constexpr int kSteps = 1 << kStepBits;

    double perceptual(double linear)
    {
        return linear <= kLinearEnd ? linear * 12.92 : 1.055 * std::pow(linear, 1 / 2.4) - 0.055;
    }

    struct Table
    {
        float slope;
        float value[(kLastExponent - kFirstExponent) * kSteps + 2];

        Table()
        {
            const double unit = 65535 / perceptual(lightkiln::wide::kTop);
            slope = static_cast<float>(12.92 * unit);
            const int count = static_cast<int>(sizeof(value) / sizeof(value[0]));
            for (int i = 0; i < count; i++)
            {
                const double x = std::ldexp(1 + static_cast<double>(i % kSteps) / kSteps, kFirstExponent + i / kSteps);
                value[i] = static_cast<float>(perceptual(x) * unit);
            }
        }

        uint16_t of(float linear) const
        {
            // Negative values and NaN return here.
            if (!(linear > 0))
                return 0;
            if (linear >= lightkiln::wide::kTop)
                return 65535;
            if (linear <= kLinearEnd)
                return static_cast<uint16_t>(linear * slope + 0.5f);
            uint32_t bits;
            std::memcpy(&bits, &linear, 4);
            const uint32_t cell = (bits >> (23 - kStepBits)) - (static_cast<uint32_t>(127 + kFirstExponent) << kStepBits);
            const uint32_t rest = bits & ((1u << (23 - kStepBits)) - 1);
            const float t = static_cast<float>(rest) / static_cast<float>(1u << (23 - kStepBits));
            return static_cast<uint16_t>(value[cell] + (value[cell + 1] - value[cell]) * t + 0.5f);
        }
    };

    const Table &table()
    {
        static const Table t;
        return t;
    }

    // Over this last part below the white level a channel counts more and more as clipped.
    constexpr float kClipSpan = 0.1f;

    // Fills in the clipped channels of a pixel. file has its values in the file, where clipped
    // channels are all 1, and rgb the same after white balance, which would show them magenta.
    //
    // A clipped channel becomes at least the average of the other two. When all three are clipped,
    // the pixel becomes white, as bright as its brightest channel.
    void fill_clipped(const float *file, float *rgb)
    {
        float clipped[3];
        for (int c = 0; c < 3; c++)
        {
            const float u = std::min(std::max((file[c] - 1) / kClipSpan + 1, 0.0f), 1.0f);
            clipped[c] = u * u * (3 - 2 * u);
        }
        const float all = std::min(clipped[0], std::min(clipped[1], clipped[2]));
        const float top = std::max(rgb[0], std::max(rgb[1], rgb[2])), sum = rgb[0] + rgb[1] + rgb[2];
        for (int c = 0; c < 3; c++)
        {
            const float filled = rgb[c] + std::max((sum - rgb[c]) / 2 - rgb[c], 0.0f) * clipped[c];
            rgb[c] = filled + (top - filled) * all;
        }
    }
} // namespace

namespace lightkiln
{
    namespace wide
    {
        uint16_t encode(float linear) { return table().of(linear); }

        Status develop(const Bytes &file, const Layout &layout, const Look &look, int threads,
                       const std::function<bool()> &cancelled, uint8_t *out)
        {
            if (!out || look.left < 0 || look.top < 0 || look.width < 1 || look.height < 1 ||
                look.width > layout.width - look.left || look.height > layout.height - look.top)
                return Status::bad_argument;
            const Table &curve = table();
            const ptrdiff_t out_w = look.flip & 4 ? look.height : look.width;
            // Bytes in out for one pixel to the right and one down in the main image. first is the
            // upper left pixel of the visible area.
            const ptrdiff_t along = 8 * (look.flip & 4 ? out_w : 1) * (look.flip & 1 ? -1 : 1);
            const ptrdiff_t down = 8 * (look.flip & 4 ? 1 : out_w) * (look.flip & 2 ? -1 : 1);
            uint8_t *const first =
                out + (along < 0 ? -along * (look.width - 1) : 0) + (down < 0 ? -down * (look.height - 1) : 0);

            return scan(file, layout, threads, cancelled, [&](int x, int y, int n, const float *rgb) {
                if (y < look.top || y >= look.top + look.height)
                    return;
                const int x0 = std::max(x, look.left), x1 = std::min(x + n, look.left + look.width);
                const float *in = rgb + static_cast<ptrdiff_t>(x0 - x) * 3;
                uint8_t *o = first + down * (y - look.top) + along * (x0 - look.left);
                for (int col = x0; col < x1; col++, in += 3, o += along)
                {
                    float cam[3] = {in[0] * look.gain[0], in[1] * look.gain[1], in[2] * look.gain[2]};
                    if (std::max(in[0], std::max(in[1], in[2])) > 1 - kClipSpan)
                        fill_clipped(in, cam);
                    for (int c = 0; c < 3; c++)
                    {
                        const float *m = look.matrix + c * 3;
                        const uint16_t v = curve.of(m[0] * cam[0] + m[1] * cam[1] + m[2] * cam[2]);
                        o[c] = static_cast<uint8_t>(v >> 8);
                        o[4 + c] = static_cast<uint8_t>(v);
                    }
                    o[3] = o[7] = 255;
                }
            });
        }
    } // namespace wide
} // namespace lightkiln
