#include "wide_image.h"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <exception>
#include <new>
#include <thread>

namespace
{
    // sRGB 编码函数的直线段到这里为止
    constexpr float kLinearEnd = 0.0031308f;
    // 幂函数那一段查表：每一档 256 格，格内按直线插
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
            const double unit = 65535 / perceptual(e4pix::wide::kTop);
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
            // 负数、NaN 走第一句
            if (!(linear > 0))
                return 0;
            if (linear >= e4pix::wide::kTop)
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
} // namespace

namespace e4pix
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
            // 主图上向右、向下一个像素，在 out 里各走多少字节；first 是可见区左上角那个像素
            const ptrdiff_t along = 8 * (look.flip & 4 ? out_w : 1) * (look.flip & 1 ? -1 : 1);
            const ptrdiff_t down = 8 * (look.flip & 4 ? 1 : out_w) * (look.flip & 2 ? -1 : 1);
            uint8_t *const first =
                out + (along < 0 ? -along * (look.width - 1) : 0) + (down < 0 ? -down * (look.height - 1) : 0);

            std::atomic<size_t> next{0};
            std::atomic<int> status{static_cast<int>(Status::ok)};
            const auto fail = [&status](Status s) {
                int ok = static_cast<int>(Status::ok);
                status.compare_exchange_strong(ok, static_cast<int>(s));
            };
            const auto work = [&] {
                try
                {
                    Reader reader;
                    for (;;)
                    {
                        const size_t index = next.fetch_add(1);
                        if (index >= layout.blocks() || status.load() != static_cast<int>(Status::ok))
                            return;
                        if (cancelled && cancelled())
                            return fail(Status::cancelled);
                        int x = 0, y = 0, w = 0, h = 0;
                        const float *rgb = nullptr;
                        const Status s = reader.block(file, layout, index, x, y, w, h, rgb);
                        if (s != Status::ok)
                            return fail(s);
                        const int x0 = std::max(x, look.left), x1 = std::min(x + w, look.left + look.width);
                        const int y0 = std::max(y, look.top), y1 = std::min(y + h, look.top + look.height);
                        for (int row = y0; row < y1; row++)
                        {
                            const float *in = rgb + (static_cast<size_t>(row - y) * static_cast<size_t>(w) +
                                                     static_cast<size_t>(x0 - x)) * 3;
                            uint8_t *o = first + down * (row - look.top) + along * (x0 - look.left);
                            for (int col = x0; col < x1; col++, in += 3, o += along)
                            {
                                const float r = in[0] * look.gain[0], g = in[1] * look.gain[1], b = in[2] * look.gain[2];
                                for (int c = 0; c < 3; c++)
                                {
                                    const float *m = look.matrix + c * 3;
                                    const uint16_t v = curve.of(m[0] * r + m[1] * g + m[2] * b);
                                    o[c] = static_cast<uint8_t>(v >> 8);
                                    o[4 + c] = static_cast<uint8_t>(v);
                                }
                                o[3] = o[7] = 255;
                            }
                        }
                    }
                }
                catch (const std::bad_alloc &)
                {
                    fail(Status::out_of_memory);
                }
            };

            std::vector<std::thread> pool;
            const int count = std::min<int>(std::max(threads, 1), static_cast<int>(std::min<size_t>(layout.blocks(), 64)));
            // 线程开不出来：就用已经开了的接着做
            for (int i = 1; i < count; i++)
            {
                try
                {
                    pool.emplace_back(work);
                }
                catch (const std::exception &)
                {
                    break;
                }
            }
            work();
            for (std::thread &t : pool)
                t.join();
            return static_cast<Status>(status.load());
        }
    } // namespace wide
} // namespace e4pix
