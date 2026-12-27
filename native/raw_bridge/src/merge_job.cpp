// Bracketed RAW files → a wide-range linear DNG: gets linear values from the files, measures
// saturation levels and exposure ratios, calls the core of the merge and writes the file.
//
// Linear value of a frame = 16-bit value after demosaicing ÷ (65535 × white balance multiplier).
// That is camera color without white balance, where the full scale (maximum of LibRaw after black
// subtraction) is 1. Full-size data goes to a temporary file given by the caller (3 uint16 per
// pixel), and only small images stay in memory. The kind of photo matters only when the linear
// values are made. Merging and writing are the same for all kinds.
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#endif
#define LIGHTKILN_BUILDING_DLL
#include "lightkiln_raw.h"
#include "raw_internal.h"

#include "file_io.h"
#include "hdr_merge.h"
#include "wide_dng.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <ctime>
#include <exception>
#include <memory>
#include <new>
#include <string>
#include <vector>

namespace merge = lightkiln::merge;
namespace wide = lightkiln::wide;

int lightkiln::internal::merge_kind(unsigned filters, int colors, bool layered, bool diagonal, bool square, bool dng,
                                bool floating)
{
    if (floating)
        return LIGHTKILN_MERGE_KIND_FLOAT;
    if (layered)
        return LIGHTKILN_MERGE_KIND_LAYERED;
    if (diagonal)
        return LIGHTKILN_MERGE_KIND_DIAGONAL;
    if (!square)
        return LIGHTKILN_MERGE_KIND_NON_SQUARE;
    if (filters)
        return colors == 3 ? LIGHTKILN_MERGE_KIND_MOSAIC : LIGHTKILN_MERGE_KIND_FOUR_COLOR;
    if (colors == 1)
        return LIGHTKILN_MERGE_KIND_MONO;
    if (colors == 3)
        return dng ? LIGHTKILN_MERGE_KIND_LINEAR : LIGHTKILN_MERGE_KIND_DOWNSIZED;
    return LIGHTKILN_MERGE_KIND_FOUR_COLOR;
}

namespace
{
    using lightkiln::internal::CancelScope;
    using lightkiln::internal::RawStream;

    constexpr int kOutOfMemory = LIBRAW_UNSUFFICIENT_MEMORY;
    constexpr int kGrayLevels = 2;
    constexpr int kGrayEdge[kGrayLevels] = {2400, 600};
    constexpr int kPreviewEdge = 1024;
    // Common multiple of the mosaic periods (2, 6, 8, 16).
    constexpr int kPattern = 48;
    // Extra pixels around clipped areas, for the reach of the demosaic: 2 × 2 patterns, larger
    // patterns, no demosaic.
    constexpr int kReachMosaic = 3, kReachWide = 8, kReachPlain = 3;
    // Electrons at the full scale of a 4 µm pixel at ISO 100, for the noise estimate.
    constexpr double kFullWell = 25000;

    // ---- Progress ----
    //
    // The struct is in memory of the caller and other threads only read it. An aligned int32 is
    // written as an atomic.
    static_assert(sizeof(std::atomic<int32_t>) == sizeof(int32_t), "progress slots are plain int32");
    std::atomic<int32_t> &slot(int32_t &value) { return *reinterpret_cast<std::atomic<int32_t> *>(&value); }

    void report(LightkilnMergeProgress *progress, int32_t stage, int32_t done, int32_t total)
    {
        if (!progress)
            return;
        slot(progress->total).store(total, std::memory_order_relaxed);
        slot(progress->done).store(done, std::memory_order_relaxed);
        slot(progress->stage).store(stage, std::memory_order_relaxed);
    }

    bool cancelled(const LightkilnCancel *cancel)
    {
        return cancel && cancel->requested.load(std::memory_order_relaxed) != 0;
    }

    template <size_t N> void set_message(char (&dst)[N], const char *text)
    {
        std::snprintf(dst, N, "%s", text ? text : "");
    }

    template <class T> int32_t fail(T *out, int32_t code, const char *text)
    {
        out->error_code = code != 0 ? code : -1;
        set_message(out->error_message, text);
        return out->error_code;
    }

    // ---- Linear → 8-bit sRGB ----
    constexpr int kCurveSteps = 16384;
    const uint8_t *curve()
    {
        static const std::vector<uint8_t> table = [] {
            std::vector<uint8_t> t(static_cast<size_t>(kCurveSteps) + 1);
            for (int i = 0; i <= kCurveSteps; i++)
            {
                const double v = static_cast<double>(i) / kCurveSteps;
                const double e = v <= 0.0031308 ? 12.92 * v : 1.055 * std::pow(v, 1 / 2.4) - 0.055;
                t[static_cast<size_t>(i)] = static_cast<uint8_t>(std::lround(255 * e));
            }
            return t;
        }();
        return table.data();
    }

    uint8_t encode8(float linear)
    {
        const float v = linear > 0 ? (linear < 1 ? linear : 1.0f) : 0.0f;
        return curve()[static_cast<size_t>(std::lround(v * kCurveSteps))];
    }

    // ---- Reduction by area averaging ----
    //
    // Takes the source row by row (source width × channels floats) and passes the rows of the
    // target to emit(y, row) in order. Target pixel (i, j) covers [i × source width ÷ target width,
    // (i + 1) × source width ÷ target width) of the source, and rows likewise. Only reduces.
    class Shrink
    {
      public:
        Shrink(int src_w, int src_h, int dst_w, int dst_h, int channels)
            : sh_(src_h), dh_(dst_h), n_(channels), first_(static_cast<size_t>(src_w)),
              near_(static_cast<size_t>(src_w)), rest_(static_cast<size_t>(src_w)),
              line_(static_cast<size_t>(dst_w) * static_cast<size_t>(channels)), sum_(line_.size(), 0.0f),
              next_(line_.size(), 0.0f)
        {
            const double f = static_cast<double>(dst_w) / src_w;
            for (int x = 0; x < src_w; x++)
            {
                const double left = x * f, right = (x + 1) * f;
                const int d = std::min(static_cast<int>(left), dst_w - 1);
                const double a = std::min(right, static_cast<double>(d + 1)) - left;
                first_[static_cast<size_t>(x)] = d;
                near_[static_cast<size_t>(x)] = static_cast<float>(a);
                rest_[static_cast<size_t>(x)] =
                    d + 1 < dst_w ? static_cast<float>(std::max(0.0, right - left - a)) : 0.0f;
            }
        }

        template <class Emit> void feed(const float *row, Emit &&emit)
        {
            const size_t n = static_cast<size_t>(n_);
            std::fill(line_.begin(), line_.end(), 0.0f);
            for (size_t x = 0; x < first_.size(); x++)
            {
                float *d = line_.data() + static_cast<size_t>(first_[x]) * n;
                const float a = near_[x], b = rest_[x];
                for (size_t c = 0; c < n; c++)
                    d[c] += a * row[x * n + c];
                if (b > 0)
                    for (size_t c = 0; c < n; c++)
                        d[n + c] += b * row[x * n + c];
            }
            const double f = static_cast<double>(dh_) / sh_;
            const double top = y_ * f, bottom = (y_ + 1) * f;
            const int d = std::min(static_cast<int>(top), dh_ - 1);
            if (d > at_)
            {
                emit(at_, sum_.data());
                sum_.swap(next_);
                std::fill(next_.begin(), next_.end(), 0.0f);
                at_ = d;
            }
            const double a = std::min(bottom, static_cast<double>(d + 1)) - top;
            const float wa = static_cast<float>(a);
            const float wb = d + 1 < dh_ ? static_cast<float>(std::max(0.0, bottom - top - a)) : 0.0f;
            for (size_t i = 0; i < line_.size(); i++)
                sum_[i] += wa * line_[i];
            if (wb > 0)
                for (size_t i = 0; i < line_.size(); i++)
                    next_[i] += wb * line_[i];
            if (++y_ == sh_)
            {
                emit(at_, sum_.data());
                if (at_ + 1 < dh_)
                    emit(at_ + 1, next_.data());
            }
        }

      private:
        int sh_, dh_, n_;
        std::vector<int> first_;
        std::vector<float> near_, rest_;
        std::vector<float> line_, sum_, next_;
        int y_ = 0, at_ = 0;
    };

    // Size with a long edge of at most edge.
    void fit(int w, int h, int edge, int &out_w, int &out_h)
    {
        const int longer = std::max(w, h);
        if (longer <= edge)
        {
            out_w = w;
            out_h = h;
            return;
        }
        const double f = static_cast<double>(edge) / longer;
        out_w = std::max(1, static_cast<int>(std::lround(w * f)));
        out_h = std::max(1, static_cast<int>(std::lround(h * f)));
    }

    // ---- Decode ----
    //
    // Measurements on raw data after black subtraction and before white balance.
    struct Measured
    {
        bool done = false, failed = false;
        int width = 0, height = 0;
        // Full scale and largest value in the data, both after black subtraction.
        unsigned maximum = 0, data_maximum = 0;
        // Histogram per channel (3 × 65536).
        std::vector<uint32_t> histogram;
        // Largest value per cell and channel.
        std::vector<uint16_t> cell_max;
    };

    class MergeRaw : public lightkiln::internal::Raw
    {
      public:
        Measured measured;
        MergeRaw()
        {
            callbacks.pre_scalecolors_cb = &MergeRaw::before_scale;
            callbacks.pre_interpolate_cb = &MergeRaw::before_demosaic;
        }

      private:
        static MergeRaw &of(void *self) { return *static_cast<MergeRaw *>(static_cast<LibRaw *>(self)); }
        static void before_scale(void *self) { of(self).measure(); }
        static void before_demosaic(void *self) { of(self).lift_clipped(); }

        void measure()
        {
            Measured &m = measured;
            try
            {
                const int w = imgdata.sizes.iwidth, h = imgdata.sizes.iheight;
                const size_t cw = static_cast<size_t>(merge::cells(w)), ch = static_cast<size_t>(merge::cells(h));
                m.width = w;
                m.height = h;
                m.maximum = imgdata.color.maximum;
                m.data_maximum = imgdata.color.data_maximum;
                m.histogram.assign(3 * 65536, 0);
                m.cell_max.assign(cw * ch * 3, 0);
                const bool mosaic = imgdata.idata.filters != 0;
                const bool single = imgdata.idata.colors == 1;
                for (int y = 0; y < h; y++)
                {
                    const ushort(*row)[4] = imgdata.image + static_cast<size_t>(y) * static_cast<size_t>(w);
                    uint16_t *cells = m.cell_max.data() + static_cast<size_t>(y / merge::kCell) * cw * 3;
                    for (int x = 0; x < w; x++)
                    {
                        uint16_t *cell = cells + static_cast<size_t>(x / merge::kCell) * 3;
                        if (mosaic)
                        {
                            // The second green is in channel 4.
                            const int at = COLOR(y, x) & 3;
                            const size_t c = at == 3 ? 1 : static_cast<size_t>(at);
                            const uint16_t v = row[x][at];
                            m.histogram[c * 65536 + v]++;
                            cell[c] = std::max(cell[c], v);
                        }
                        else
                        {
                            for (size_t c = 0; c < 3; c++)
                            {
                                const uint16_t v = row[x][single ? 0 : c];
                                m.histogram[c * 65536 + v]++;
                                cell[c] = std::max(cell[c], v);
                            }
                        }
                    }
                }
                m.done = true;
            }
            catch (const std::exception &)
            {
                m.failed = true;
            }
        }

        // Raises mosaic samples near saturation, after white balance, to the median of the other
        // colors in the 3 × 3 around them: red and blue for green, green for red and blue. In this
        // median, samples near saturation count as the brightest one of the 3 × 3, so that blown
        // areas become white. Both set in by smoothstep over the last tenth below saturation, which
        // leaves no step in a surface.
        //
        // Left to the demosaic, clipped green next to dark detail would give a magenta tint.
        // Raising everything to the brightest would give a yellow ring around warm lamps.
        void lift_clipped()
        {
            const Measured &m = measured;
            if (imgdata.idata.filters == 0 || !m.done)
                return;
            const int w = m.width, h = m.height;
            double line[3];
            for (int c = 0; c < 3; c++)
            {
                const int pile = merge::pile_up(m.histogram.data() + static_cast<size_t>(c) * 65536, 65536,
                                                static_cast<int>(m.maximum));
                line[c] = (pile > 0 ? pile : m.maximum) * 65535.0 / m.maximum * imgdata.color.pre_mul[c];
            }
            const auto near_line = [&](double v, int c) {
                const double u = std::min(std::max(10 * v / line[c] - 9, 0.0), 1.0);
                return u * u * (3 - 2 * u);
            };
            const auto own = [&](int y, int x) -> ushort & {
                return imgdata.image[static_cast<size_t>(y) * static_cast<size_t>(w) + static_cast<size_t>(x)][COLOR(y, x)];
            };
            // Rows y − 1 and y without the change.
            std::vector<ushort> before[2] = {std::vector<ushort>(static_cast<size_t>(w)), std::vector<ushort>(static_cast<size_t>(w))};
            for (int y = 0; y < h; y++)
            {
                before[0].swap(before[1]);
                for (int x = 0; x < w; x++)
                    before[1][static_cast<size_t>(x)] = own(y, x);
                for (int x = 0; x < w; x++)
                {
                    const int c = COLOR(y, x);
                    const double v = own(y, x), share = near_line(v, c);
                    if (share <= 0)
                        continue;
                    double beside[8], shares[8], brightest = v;
                    int n = 0;
                    for (int j = std::max(y - 1, 0); j <= std::min(y + 1, h - 1); j++)
                        for (int i = std::max(x - 1, 0); i <= std::min(x + 1, w - 1); i++)
                        {
                            const int color = COLOR(j, i);
                            const double there = j > y ? own(j, i) : before[j - y + 1][static_cast<size_t>(i)];
                            brightest = std::max(brightest, there);
                            if ((color == 1) == (c == 1))
                                continue;
                            beside[n] = there;
                            shares[n++] = near_line(there, color);
                        }
                    if (n == 0)
                        continue;
                    for (int k = 0; k < n; k++)
                        beside[k] += shares[k] * (brightest - beside[k]);
                    std::sort(beside, beside + n);
                    const double around = (beside[(n - 1) / 2] + beside[n / 2]) / 2;
                    own(y, x) = static_cast<ushort>(v + share * std::max(around - v, 0.0));
                }
            }
        }
    };

    int kind_of(LibRaw &raw)
    {
        const auto &d = raw.imgdata;
        return lightkiln::internal::merge_kind(d.idata.filters, d.idata.colors, d.idata.is_foveon != 0,
                                           raw.get_internal_data_pointer()->internal_output_params.fuji_width != 0,
                                           std::fabs(d.sizes.pixel_aspect - 1.0) < 1e-3, d.idata.dng_version != 0,
                                           raw.is_floating_point() != 0);
    }

    const char *kind_text(int kind)
    {
        switch (kind)
        {
        case LIGHTKILN_MERGE_KIND_FOUR_COLOR:
            return "Sensors with four filter colors cannot be merged";
        case LIGHTKILN_MERGE_KIND_LAYERED:
            return "Layered sensors cannot be merged";
        case LIGHTKILN_MERGE_KIND_DIAGONAL:
            return "Sensors with diagonal pixels cannot be merged";
        case LIGHTKILN_MERGE_KIND_DOWNSIZED:
            return "RAW files downsized in the camera cannot be merged";
        case LIGHTKILN_MERGE_KIND_NON_SQUARE:
            return "Files with non-square pixels cannot be merged";
        case LIGHTKILN_MERGE_KIND_FLOAT:
            return "Floating-point DNG files cannot be merged";
        default:
            return nullptr;
        }
    }

    // Fingerprint of the mosaic pattern.
    uint32_t pattern_of(const LibRaw &raw)
    {
        const auto &id = raw.imgdata.idata;
        uint32_t h = 2166136261u ^ id.filters;
        if (id.filters && id.filters < 1000)
            for (int i = 0; i < 36; i++)
                h = (h ^ static_cast<uint8_t>(id.xtrans[i / 6][i % 6])) * 16777619u;
        return id.filters ? h : 0;
    }

    void fill_info(LibRaw &raw, LightkilnMergeInfo *info)
    {
        const auto &d = raw.imgdata;
        info->timestamp = static_cast<int64_t>(d.other.timestamp);
        info->kind = kind_of(raw);
        info->width = d.sizes.width;
        info->height = d.sizes.height;
        info->flip = d.sizes.flip;
        info->pattern = pattern_of(raw);
        info->iso = d.other.iso_speed;
        info->shutter = d.other.shutter;
        info->aperture = d.other.aperture;
        info->focal_length = d.other.focal_len;
        set_message(info->make, d.idata.make);
        set_message(info->model, d.idata.model);
        set_message(info->lens, d.lens.Lens[0] ? d.lens.Lens : d.lens.makernotes.Lens);
    }

    // Opens the file and determines its kind. Returns false when it is not supported, with the
    // reason in info.
    bool open_and_check(lightkiln::internal::Raw &raw, const char *path, RawStream &stream, LightkilnMergeInfo *info)
    {
        LightkilnDecodeResult opened;
        std::memset(&opened, 0, sizeof(opened));
        if (!lightkiln::internal::open_raw(raw, path, stream, &opened))
        {
            fail(info, opened.error_code, opened.error_message);
            return false;
        }
        fill_info(raw, info);
        if (const char *text = kind_text(info->kind))
        {
            fail(info, LIGHTKILN_ERR_MERGE_KIND, text);
            return false;
        }
        if (const char *name = lightkiln::internal::missing_decoder(raw))
        {
            fail(info, LIGHTKILN_ERR_UNSUPPORTED_COMPRESSION, name);
            return false;
        }
        if (info->width < merge::kCell || info->height < merge::kCell)
        {
            fail(info, LIGHTKILN_ERR_MERGE_ARGUMENT, "Image is too small");
            return false;
        }
        return true;
    }

    int32_t libraw_failure(LightkilnMergeInfo *info, int code, const LightkilnCancel *cancel)
    {
        if (code == LIBRAW_CANCELLED_BY_CALLBACK || cancelled(cancel))
            return fail(info, LIGHTKILN_ERR_CANCELLED, "Cancelled");
        return fail(info, code, libraw_strerror(code));
    }

    class FileSource : public merge::PixelSource
    {
      public:
        const lightkiln::File *file = nullptr;
        int width = 0;
        bool read(int x, int y, int w, int h, uint16_t *dst) override
        {
            const size_t count = static_cast<size_t>(w) * 3;
            for (int r = 0; r < h; r++)
            {
                const uint64_t at =
                    (static_cast<uint64_t>(y + r) * static_cast<uint64_t>(width) + static_cast<uint64_t>(x)) * 6;
                if (!file->read_at(at, dst + static_cast<size_t>(r) * count, count * sizeof(uint16_t)))
                    return false;
            }
            return true;
        }
    };
} // namespace

struct LightkilnMergeFrame
{
    LightkilnMergeInfo info;
    int width = 0, height = 0;
    int kind = 0;
    // Whether the mosaic pattern is larger than 2 × 2.
    bool large_pattern = false;
    // Value in the temporary file × scale = linear value.
    float scale[3] = {1, 1, 1};
    // White balance multipliers, the largest is 1.
    float wb[3] = {1, 1, 1};
    double rgb_cam[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1};
    // Full scale, largest value in the data and saturation level per channel from the file, in raw
    // units after black subtraction.
    double maximum = 1, data_maximum = 0;
    double file_line[3] = {1, 1, 1};
    // The decoder has fixed the full scale: do not tighten it to the data.
    bool fixed_maximum = false;
    // Channel recorded by each pixel of the mosaic, for one period of kPattern × kPattern. Empty
    // when every pixel has all three channels.
    std::vector<uint8_t> pattern;
    // Exposure from the capture data (shutter × ISO ÷ aperture²), 0 without a shutter speed.
    double shot_exposure = 0;
    // Average of green in the small image (linear value).
    double mean = 0;
    std::vector<uint32_t> histogram;
    std::vector<uint16_t> cell_max, thumb;
    // Gray images for the alignment: linear luminance after white balance × 65535, where neutral
    // full scale is 65535.
    std::vector<uint16_t> gray[kGrayLevels];
    int gray_w[kGrayLevels] = {0, 0}, gray_h[kGrayLevels] = {0, 0};
    std::string temp_path;
    lightkiln::File file;
    mutable FileSource source;
};

namespace
{
    // Goes through the decoded image of LibRaw: writes the temporary file and makes the small image
    // at 1/4 size and the gray images.
    int32_t store(MergeRaw &raw, LightkilnMergeFrame &f, const LightkilnCancel *cancel, LightkilnMergeProgress *progress)
    {
        const int w = f.width, h = f.height;
        const size_t sw = static_cast<size_t>(w);
        const int cw = merge::cells(w), ch = merge::cells(h);
        const bool single = f.kind == LIGHTKILN_MERGE_KIND_MONO;
        constexpr int kChunk = 64;
        std::vector<uint16_t> chunk(sw * 3 * kChunk);
        std::vector<uint32_t> sums(static_cast<size_t>(cw) * 3, 0);
        std::vector<float> luma(sw);
        f.thumb.assign(static_cast<size_t>(cw) * static_cast<size_t>(ch) * 3, 0);
        for (int level = 0; level < kGrayLevels; level++)
        {
            fit(w, h, kGrayEdge[level], f.gray_w[level], f.gray_h[level]);
            f.gray[level].assign(static_cast<size_t>(f.gray_w[level]) * static_cast<size_t>(f.gray_h[level]), 0);
        }
        // Gray is (R + 2G + B) / 4 after white balance (smallest multiplier = 1).
        const float to_gray = 0.25f / std::min(f.wb[0], std::min(f.wb[1], f.wb[2]));
        const auto put = [](std::vector<uint16_t> &dst, int width, int y, const float *row) {
            uint16_t *d = dst.data() + static_cast<size_t>(y) * static_cast<size_t>(width);
            for (int x = 0; x < width; x++)
                d[x] = static_cast<uint16_t>(std::lround(std::min(std::max(row[x], 0.0f), 65535.0f)));
        };
        Shrink coarse(f.gray_w[0], f.gray_h[0], f.gray_w[1], f.gray_h[1], 1);
        Shrink fine(w, h, f.gray_w[0], f.gray_h[0], 1);
        const auto fine_row = [&](int y, const float *row) {
            put(f.gray[0], f.gray_w[0], y, row);
            coarse.feed(row, [&](int cy, const float *crow) { put(f.gray[1], f.gray_w[1], cy, crow); });
        };
        double green = 0;
        const ushort(*image)[4] = raw.imgdata.image;
        for (int y = 0; y < h; y++)
        {
            if (y % kChunk == 0)
            {
                if (cancelled(cancel))
                    return LIGHTKILN_ERR_CANCELLED;
                report(progress, LIGHTKILN_MERGE_STAGE_STORE, y, h);
            }
            const ushort(*row)[4] = image + static_cast<size_t>(y) * sw;
            uint16_t *out = chunk.data() + static_cast<size_t>(y % kChunk) * sw * 3;
            for (size_t x = 0; x < sw; x++)
            {
                const uint16_t r = row[x][0], g = single ? r : row[x][1], b = single ? r : row[x][2];
                out[x * 3] = r;
                out[x * 3 + 1] = g;
                out[x * 3 + 2] = b;
                uint32_t *s = sums.data() + (x / merge::kCell) * 3;
                s[0] += r;
                s[1] += g;
                s[2] += b;
                luma[x] = (static_cast<float>(r) + 2 * static_cast<float>(g) + static_cast<float>(b)) * to_gray;
            }
            fine.feed(luma.data(), fine_row);
            if (y % merge::kCell == merge::kCell - 1 || y == h - 1)
            {
                const int cy = y / merge::kCell;
                const uint32_t rows = static_cast<uint32_t>(y - cy * merge::kCell + 1);
                uint16_t *t = f.thumb.data() + static_cast<size_t>(cy) * static_cast<size_t>(cw) * 3;
                for (int cx = 0; cx < cw; cx++)
                {
                    const uint32_t n = rows * static_cast<uint32_t>(std::min(merge::kCell, w - cx * merge::kCell));
                    for (size_t c = 0; c < 3; c++)
                        t[static_cast<size_t>(cx) * 3 + c] =
                            static_cast<uint16_t>((sums[static_cast<size_t>(cx) * 3 + c] + n / 2) / n);
                    green += t[static_cast<size_t>(cx) * 3 + 1];
                }
                std::fill(sums.begin(), sums.end(), 0u);
            }
            if (y % kChunk == kChunk - 1 || y == h - 1)
            {
                const int y0 = y - y % kChunk;
                const size_t bytes = static_cast<size_t>(y - y0 + 1) * sw * 3 * sizeof(uint16_t);
                if (!f.file.write_at(static_cast<uint64_t>(y0) * sw * 6, chunk.data(), bytes))
                    return LIGHTKILN_ERR_MERGE_IO;
            }
        }
        f.mean = green * f.scale[1] / (static_cast<double>(cw) * ch);
        report(progress, LIGHTKILN_MERGE_STAGE_STORE, h, h);
        return 0;
    }

    int32_t decode_frame(const char *path, LightkilnMergeFrame &f, LightkilnCancel *cancel, LightkilnMergeProgress *progress)
    {
        LightkilnMergeInfo *info = &f.info;
        RawStream stream;
        // The decoder object takes several hundred KB, more than the stack of a calling thread may
        // have, so it goes on the heap.
        const std::unique_ptr<MergeRaw> holder(new MergeRaw);
        MergeRaw &raw = *holder;
        CancelScope scope(cancel, raw);
        if (!open_and_check(raw, path, stream, info))
            return cancelled(cancel) ? fail(info, LIGHTKILN_ERR_CANCELLED, "Cancelled") : info->error_code;
        f.kind = info->kind;
        f.large_pattern = raw.imgdata.idata.filters != 0 && raw.imgdata.idata.filters < 1000;
        const bool single = f.kind == LIGHTKILN_MERGE_KIND_MONO;

        auto &p = raw.imgdata.params;
        p.highlight = 1;
        p.adjust_maximum_thr = 0;
        p.output_color = 0;
        p.no_auto_bright = 1;
        p.gamm[0] = p.gamm[1] = 1;
        p.user_qual = 3;
        p.output_bps = 16;
        p.use_auto_wb = 0;
        p.use_camera_wb = single ? 0 : 1;
        if (single)
            for (float &m : p.user_mul)
                m = 1;

        // The saturation level in the file includes the black level, which is the maximum after
        // opening − the maximum after black subtraction.
        const double open_maximum = raw.imgdata.color.maximum;
        double file_line[3];
        for (int c = 0; c < 3; c++)
            file_line[c] = static_cast<double>(raw.imgdata.color.linear_max[c]);
        libraw_decoder_info_t decoder;
        std::memset(&decoder, 0, sizeof(decoder));
        raw.get_decoder_info(&decoder);
        f.fixed_maximum = (decoder.decoder_flags & LIBRAW_DECODER_FIXEDMAXC) != 0;

        report(progress, LIGHTKILN_MERGE_STAGE_UNPACK, 0, 0);
        int code = raw.unpack();
        if (code != LIBRAW_SUCCESS)
            return libraw_failure(info, code, cancel);
        report(progress, LIGHTKILN_MERGE_STAGE_DEVELOP, 0, 0);
        code = raw.dcraw_process();
        if (code != LIBRAW_SUCCESS)
            return libraw_failure(info, code, cancel);
        Measured &m = raw.measured;
        if (m.failed)
            return fail(info, kOutOfMemory, "Out of memory");
        // Corrupt file whose white level is not above the black level: the difference is 0 or wraps
        // to a large number.
        if (!m.done || !raw.imgdata.image || m.maximum == 0 || m.maximum > 65535 ||
            m.width != raw.imgdata.sizes.iwidth || m.height != raw.imgdata.sizes.iheight)
            return fail(info, LIBRAW_UNSPECIFIED_ERROR, "Unexpected decoder state");

        f.width = info->width = m.width;
        f.height = info->height = m.height;
        f.maximum = m.maximum;
        f.data_maximum = m.data_maximum;
        if (raw.imgdata.idata.filters != 0)
        {
            f.pattern.resize(kPattern * kPattern);
            for (int y = 0; y < kPattern; y++)
                for (int x = 0; x < kPattern; x++)
                {
                    // The second green counts as green.
                    const int at = raw.COLOR(y, x) & 3;
                    f.pattern[static_cast<size_t>(y * kPattern + x)] = static_cast<uint8_t>(at == 3 ? 1 : at);
                }
        }
        const double black = open_maximum - f.maximum;
        for (int c = 0; c < 3; c++)
        {
            const double line = file_line[c] - black;
            f.file_line[c] = file_line[c] > 0 && line > 0.5 * f.maximum && line < f.maximum ? line : f.maximum;
        }
        for (int c = 0; c < 3; c++)
        {
            const float mul = single ? 1.0f : raw.imgdata.color.pre_mul[c];
            if (!(mul > 0))
                return fail(info, LIBRAW_UNSPECIFIED_ERROR, "Unexpected white balance");
            f.wb[c] = mul;
            f.scale[c] = 1.0f / (65535.0f * mul);
            for (int k = 0; k < 3; k++)
                f.rgb_cam[c * 3 + k] =
                    single ? (c == k ? 1.0 : 0.0) : static_cast<double>(raw.imgdata.color.rgb_cam[c][k]);
        }
        const double shutter = info->shutter, iso = info->iso > 0 ? info->iso : 100.0;
        const double stop = info->aperture > 0 ? info->aperture : 1.0;
        f.shot_exposure = shutter > 0 ? shutter * iso / (stop * stop) : 0;
        f.histogram.swap(m.histogram);
        f.cell_max.swap(m.cell_max);

        if (!f.file.open(f.temp_path.c_str(), lightkiln::File::Mode::create))
            return fail(info, LIGHTKILN_ERR_MERGE_IO, "Cannot create the temporary file");
        f.source.file = &f.file;
        f.source.width = f.width;
        code = store(raw, f, cancel, progress);
        if (code == LIGHTKILN_ERR_CANCELLED)
            return fail(info, code, "Cancelled");
        if (code != 0)
            return fail(info, code, "Cannot write the temporary file");
        return 0;
    }

    // ---- Reference, exposure ratios, saturation level ----
    struct Plan
    {
        int reference = 0;
        double exposure[merge::kMaxFrames] = {};
        int measured[merge::kMaxFrames] = {};
        merge::Frame frames[merge::kMaxFrames];
    };

    bool is_identity(const double *m)
    {
        static const double kOne[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1};
        for (int i = 0; i < 9; i++)
            if (m[i] != kOne[i])
                return false;
        return true;
    }

    template <class T>
    int32_t make_plan(const LightkilnMergeFrame *const *frames, int count, const double *matrices, Plan &plan, T *out)
    {
        if (!frames || count < 1 || count > merge::kMaxFrames)
            return fail(out, LIGHTKILN_ERR_MERGE_ARGUMENT, "Between 1 and 9 frames are needed");
        for (int i = 0; i < count; i++)
            if (!frames[i])
                return fail(out, LIGHTKILN_ERR_MERGE_ARGUMENT, "Missing frame");
        const LightkilnMergeFrame &first = *frames[0];
        for (int i = 1; i < count; i++)
        {
            const LightkilnMergeFrame &f = *frames[i];
            if (f.kind != first.kind || f.width != first.width || f.height != first.height ||
                f.info.pattern != first.info.pattern || std::strcmp(f.info.make, first.info.make) != 0 ||
                std::strcmp(f.info.model, first.info.model) != 0)
                return fail(out, LIGHTKILN_ERR_MERGE_MISMATCH, "The photos differ in camera, size or sensor layout");
        }

        // Sort by exposure from the capture data when every frame has a shutter speed, otherwise by
        // average brightness of the small image.
        bool shot = true;
        for (int i = 0; i < count; i++)
            shot = shot && frames[i]->shot_exposure > 0;
        const auto key = [&](int i) { return shot ? frames[i]->shot_exposure : frames[i]->mean; };
        int order[merge::kMaxFrames];
        for (int i = 0; i < count; i++)
            order[i] = i;
        std::stable_sort(order, order + count, [&](int a, int b) { return key(a) < key(b); });
        const int middle = (count - 1) / 2;
        plan.reference = order[middle];

        // Saturation level: the lower one of the level in the file and the pile-up measured on the
        // longest frame.
        const LightkilnMergeFrame &longest = *frames[order[count - 1]];
        double pile[3];
        for (int c = 0; c < 3; c++)
        {
            const int at = merge::pile_up(longest.histogram.data() + static_cast<size_t>(c) * 65536, 65536,
                                          static_cast<int>(longest.maximum));
            pile[c] = at > 0 ? at / longest.maximum : 1.0;
        }
        for (int i = 0; i < count; i++)
        {
            const LightkilnMergeFrame &f = *frames[i];
            merge::Frame &m = plan.frames[i];
            m.pixels = &f.source;
            m.thumb = f.thumb.data();
            m.cell_max = f.cell_max.data();
            m.full_well = kFullWell * 100 / (f.info.iso > 0 ? f.info.iso : 100);
            const double *matrix = matrices ? matrices + static_cast<size_t>(i) * 9 : nullptr;
            m.identity = i == plan.reference || !matrix || is_identity(matrix);
            if (!m.identity)
                std::copy(matrix, matrix + 9, m.matrix);
            for (int c = 0; c < 3; c++)
            {
                m.scale[c] = f.scale[c];
                m.cell_scale[c] = static_cast<float>(1.0 / f.maximum);
                m.sat[c] = static_cast<float>(std::min(f.file_line[c] / f.maximum, pile[c]));
            }
        }

        // Measure neighboring frames from their pixels and multiply. A pair that cannot be measured
        // uses the capture data, or else the average brightness.
        double step[merge::kMaxFrames] = {};
        plan.measured[order[0]] = 1;
        for (int k = 0; k + 1 < count; k++)
        {
            const int a = order[k], b = order[k + 1];
            double ratio = merge::exposure_ratio(plan.frames[a], plan.frames[b], first.width, first.height).ratio;
            plan.measured[b] = ratio > 0 ? 1 : 0;
            if (!(ratio > 0))
                ratio = key(a) > 0 ? key(b) / key(a) : 0;
            if (!(ratio > 0) || !std::isfinite(ratio))
                return fail(out, LIGHTKILN_ERR_MERGE_MISMATCH, "The exposure of the photos cannot be compared");
            step[k] = ratio;
        }
        plan.exposure[order[middle]] = 1;
        for (int k = middle; k + 1 < count; k++)
            plan.exposure[order[k + 1]] = plan.exposure[order[k]] * step[k];
        for (int k = middle; k > 0; k--)
            plan.exposure[order[k - 1]] = plan.exposure[order[k]] / step[k - 1];
        for (int i = 0; i < count; i++)
            plan.frames[i].exposure = plan.exposure[i];
        plan.frames[plan.reference].exposure = 1;
        return 0;
    }

    // ---- Values written to the file ----
    bool invert(const double *m, double *out)
    {
        const double a = m[4] * m[8] - m[5] * m[7], b = m[5] * m[6] - m[3] * m[8], c = m[3] * m[7] - m[4] * m[6];
        const double det = m[0] * a + m[1] * b + m[2] * c;
        if (!(std::fabs(det) > 1e-12))
            return false;
        out[0] = a / det;
        out[1] = (m[2] * m[7] - m[1] * m[8]) / det;
        out[2] = (m[1] * m[5] - m[2] * m[4]) / det;
        out[3] = b / det;
        out[4] = (m[0] * m[8] - m[2] * m[6]) / det;
        out[5] = (m[2] * m[3] - m[0] * m[5]) / det;
        out[6] = c / det;
        out[7] = (m[1] * m[6] - m[0] * m[7]) / det;
        out[8] = (m[0] * m[4] - m[1] * m[3]) / det;
        return true;
    }

    // ColorMatrix1 (XYZ → camera) = (camera → sRGB)⁻¹ × (sRGB → XYZ)⁻¹, from which LibRaw computes
    // exactly the rgb_cam of the reference again.
    void color_matrix(const double *rgb_cam, double *out)
    {
        static const double kXyz[9] = {0.4124564, 0.3575761, 0.1804375, 0.2126729, 0.7151522,
                                       0.0721750, 0.0193339, 0.1191920, 0.9503041};
        double cam[9], rgb[9];
        static const double kOne[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1};
        if (!invert(rgb_cam, cam))
            std::copy(kOne, kOne + 9, cam);
        invert(kXyz, rgb);
        for (int i = 0; i < 3; i++)
            for (int j = 0; j < 3; j++)
                out[i * 3 + j] = cam[i * 3] * rgb[j] + cam[i * 3 + 1] * rgb[3 + j] + cam[i * 3 + 2] * rgb[6 + j];
    }

    // A normal decode lowers the full scale to the largest value in the data when that is 0.75–1 of
    // it. Returns by how much this brightens the picture.
    double tighten(const LightkilnMergeFrame &f)
    {
        if (f.fixed_maximum || !(f.data_maximum > 0.75 * f.maximum) || !(f.data_maximum < f.maximum))
            return 1;
        return f.maximum / f.data_maximum;
    }

    // Look of the reference at first view: linear value × gain × white balance (smallest multiplier
    // = 1), clipped to 1, reduced and converted to sRGB.
    //
    // Clips before reducing and before interpolating: a mosaic pixel gives only the channel it
    // recorded. In the other order, highlights next to dark detail would turn magenta, with red and
    // blue clipped but green not.
    int32_t preview(const LightkilnMergeFrame &f, double gain, const LightkilnCancel *cancel, std::vector<uint8_t> &out,
                    int &out_w, int &out_h)
    {
        const int w = f.width, h = f.height;
        const size_t sw = static_cast<size_t>(w);
        const int cw = merge::cells(w), ch = merge::cells(h);
        fit(cw, ch, kPreviewEdge, out_w, out_h);
        out.assign(static_cast<size_t>(out_w) * static_cast<size_t>(out_h) * 3, 0);
        // Values in the temporary file already include white balance, so all channels have the same
        // factor and clipping level.
        const float least = std::min(f.wb[0], std::min(f.wb[1], f.wb[2]));
        const double mul = gain / (65535.0 * least);
        const uint32_t top = static_cast<uint32_t>(std::min(65535.0, std::floor(1 / mul)));
        float cam[9];
        for (int i = 0; i < 9; i++)
            cam[i] = static_cast<float>(f.rgb_cam[i]);
        const uint8_t *pattern = f.pattern.empty() ? nullptr : f.pattern.data();

        // Sum (after clipping) and count of the recorded values per cell and channel.
        std::vector<uint32_t> sums(static_cast<size_t>(cw) * 3), counts(static_cast<size_t>(cw) * 3);
        // Row for the reduction, per cell: sums of the three channels (linear 0–1 × count) and the
        // three counts.
        std::vector<float> row(static_cast<size_t>(cw) * 6);
        Shrink shrink(cw, ch, out_w, out_h, 6);
        const auto emit = [&](int y, const float *line) {
            uint8_t *d = out.data() + static_cast<size_t>(y) * static_cast<size_t>(out_w) * 3;
            for (size_t x = 0; x < static_cast<size_t>(out_w); x++)
            {
                const float *p = line + x * 6;
                // An incomplete cell at the edge may lack a channel: use the average of the others.
                float v[3], known = 0;
                int n = 0;
                for (size_t c = 0; c < 3; c++)
                    if (p[3 + c] > 0)
                    {
                        v[c] = p[c] / p[3 + c];
                        known += v[c];
                        n++;
                    }
                for (size_t c = 0; c < 3; c++)
                    if (!(p[3 + c] > 0))
                        v[c] = n > 0 ? known / static_cast<float>(n) : 0.0f;
                for (size_t c = 0; c < 3; c++)
                    d[x * 3 + c] = encode8(cam[c * 3] * v[0] + cam[c * 3 + 1] * v[1] + cam[c * 3 + 2] * v[2]);
            }
        };
        constexpr int kChunk = 64;
        std::vector<uint16_t> chunk(sw * 3 * kChunk);
        for (int y0 = 0; y0 < h; y0 += kChunk)
        {
            if (cancelled(cancel))
                return LIGHTKILN_ERR_CANCELLED;
            const int rows = std::min(kChunk, h - y0);
            if (!f.file.read_at(static_cast<uint64_t>(y0) * sw * 6, chunk.data(), static_cast<size_t>(rows) * sw * 6))
                return LIGHTKILN_ERR_MERGE_IO;
            for (int y = y0; y < y0 + rows; y++)
            {
                const uint16_t *t = chunk.data() + static_cast<size_t>(y - y0) * sw * 3;
                const uint8_t *shot = pattern ? pattern + static_cast<size_t>(y % kPattern) * kPattern : nullptr;
                for (size_t x = 0; x < sw; x++)
                {
                    const size_t cell = (x / merge::kCell) * 3;
                    if (shot)
                    {
                        const size_t c = shot[x % kPattern];
                        sums[cell + c] += std::min<uint32_t>(t[x * 3 + c], top);
                        counts[cell + c]++;
                    }
                    else
                        for (size_t c = 0; c < 3; c++)
                        {
                            sums[cell + c] += std::min<uint32_t>(t[x * 3 + c], top);
                            counts[cell + c]++;
                        }
                }
                if (y % merge::kCell == merge::kCell - 1 || y == h - 1)
                {
                    for (size_t cx = 0; cx < static_cast<size_t>(cw); cx++)
                        for (size_t c = 0; c < 3; c++)
                        {
                            row[cx * 6 + c] = static_cast<float>(sums[cx * 3 + c] * mul);
                            row[cx * 6 + 3 + c] = static_cast<float>(counts[cx * 3 + c]);
                        }
                    std::fill(sums.begin(), sums.end(), 0u);
                    std::fill(counts.begin(), counts.end(), 0u);
                    shrink.feed(row.data(), emit);
                }
            }
        }
        return 0;
    }

    std::string date_text(int64_t timestamp)
    {
        if (timestamp <= 0)
            return std::string();
        const std::time_t t = static_cast<std::time_t>(timestamp);
        std::tm tm;
#ifdef _WIN32
        if (localtime_s(&tm, &t) != 0)
            return std::string();
#else
        if (!localtime_r(&t, &tm))
            return std::string();
#endif
        char text[80];
        std::snprintf(text, sizeof(text), "%04d:%02d:%02d %02d:%02d:%02d", tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday,
                      tm.tm_hour, tm.tm_min, tm.tm_sec);
        return text;
    }

    class TileSink : public merge::StripSink
    {
      public:
        explicit TileSink(wide::Writer &writer) : writer_(writer) {}
        void *encode(int y0, int y1, const float *rgb) override { return writer_.encode(y0, y1, rgb); }
        bool commit(int y0, int y1, void *encoded) override { return writer_.commit(y0, y1, encoded); }
        void discard(void *encoded) override { writer_.discard(encoded); }

      private:
        wide::Writer &writer_;
    };

    int32_t run(const LightkilnMergeFrame *const *frames, int count, const double *matrices, int deghost, int threads,
                const char *output_path, LightkilnCancel *cancel, LightkilnMergeProgress *progress, LightkilnMergeResult *result)
    {
        report(progress, LIGHTKILN_MERGE_STAGE_PREPARE, 0, 0);
        Plan plan;
        if (make_plan(frames, count, matrices, plan, result) != 0)
            return result->error_code;
        if (!output_path || deghost < 0 || deghost > 3)
            return fail(result, LIGHTKILN_ERR_MERGE_ARGUMENT, "Bad argument");
        const LightkilnMergeFrame &ref = *frames[plan.reference];

        // Divide by 2ⁿ before storing, so that the full scale of the shortest frame is within 1.
        double least = 1;
        for (int i = 0; i < count; i++)
            least = std::min(least, plan.exposure[i]);
        const int halvings = std::max(0, static_cast<int>(std::ceil(std::log2(1 / least) - 1e-9)));
        const double gain = tighten(ref);

        std::vector<uint8_t> first_look;
        wide::Meta meta;
        const int32_t drawn = preview(ref, gain, cancel, first_look, meta.preview_width, meta.preview_height);
        if (drawn != 0)
            return fail(result, drawn, drawn == LIGHTKILN_ERR_CANCELLED ? "Cancelled" : "Cannot read a temporary file");
        meta.preview = first_look.data();
        meta.width = ref.width;
        meta.height = ref.height;
        meta.scale = std::ldexp(1.0f, -halvings);
        meta.baseline_exposure = halvings + std::log2(gain);
        static const int kOrientation[8] = {1, 2, 4, 3, 5, 8, 6, 7};
        meta.orientation = kOrientation[ref.info.flip & 7];
        color_matrix(ref.rgb_cam, meta.color_matrix);
        const float least_wb = std::min(ref.wb[0], std::min(ref.wb[1], ref.wb[2]));
        for (int c = 0; c < 3; c++)
            meta.neutral[c] = least_wb / ref.wb[c];
        meta.make = ref.info.make;
        meta.model = ref.info.model;
        meta.lens = ref.info.lens;
        meta.software = "Lightkiln";
        meta.date_time = date_text(ref.info.timestamp);
        meta.exposure_time = ref.info.shutter > 0 ? ref.info.shutter : 0;
        meta.f_number = ref.info.aperture > 0 ? ref.info.aperture : 0;
        meta.focal_length = ref.info.focal_length > 0 ? ref.info.focal_length : 0;
        meta.iso = ref.info.iso > 0 ? static_cast<uint32_t>(std::lround(ref.info.iso)) : 0;

        merge::Options options;
        options.width = ref.width;
        options.height = ref.height;
        options.reference = plan.reference;
        options.deghost = static_cast<merge::Deghost>(deghost);
        const int reach = ref.kind != LIGHTKILN_MERGE_KIND_MOSAIC ? kReachPlain
                          : ref.large_pattern                 ? kReachWide
                                                              : kReachMosaic;
        options.clip_grow_cells = (reach + merge::kCell - 1) / merge::kCell + 1;
        for (int c = 0; c < 3; c++)
        {
            options.wb[c] = ref.wb[c];
            options.luma[c] = (c == 1 ? 0.5f : 0.25f) * ref.wb[c] / least_wb;
        }
        options.strip_rows = wide::kTile;
        options.threads = std::min(std::max(threads, 1), 64);

        wide::Writer writer;
        const wide::Status opened = writer.open(output_path, meta);
        if (opened != wide::Status::ok)
            return fail(result, opened == wide::Status::out_of_memory ? kOutOfMemory : LIGHTKILN_ERR_MERGE_IO,
                        "Cannot create the output file");
        TileSink sink(writer);
        merge::Result merged;
        report(progress, LIGHTKILN_MERGE_STAGE_MERGE, 0, ref.height);
        const merge::Status status =
            merge::merge(plan.frames, count, options, sink, cancel ? &cancel->requested : nullptr,
                         progress ? &slot(progress->done) : nullptr, &merged);
        if (status != merge::Status::ok)
        {
            writer.abandon();
            switch (status)
            {
            case merge::Status::cancelled:
                return fail(result, LIGHTKILN_ERR_CANCELLED, "Cancelled");
            case merge::Status::out_of_memory:
                return fail(result, kOutOfMemory, "Out of memory");
            case merge::Status::read_failed:
                return fail(result, LIGHTKILN_ERR_MERGE_IO, "Cannot read a temporary file");
            case merge::Status::write_failed:
                return fail(result, LIGHTKILN_ERR_MERGE_IO, "Cannot write the output file");
            default:
                return fail(result, LIGHTKILN_ERR_MERGE_ARGUMENT, "Bad argument");
            }
        }
        report(progress, LIGHTKILN_MERGE_STAGE_FINISH, ref.height, ref.height);
        if (cancelled(cancel))
        {
            writer.abandon();
            return fail(result, LIGHTKILN_ERR_CANCELLED, "Cancelled");
        }
        if (writer.finish() != wide::Status::ok)
            return fail(result, LIGHTKILN_ERR_MERGE_IO, "Cannot write the output file");

        std::copy(merged.histogram, merged.histogram + merge::kHistBins, result->histogram);
        for (int i = 0; i < count; i++)
        {
            result->exposure[i] = plan.exposure[i];
            result->measured[i] = plan.measured[i];
        }
        result->moved_share = merged.moved_share;
        result->baseline_exposure = meta.baseline_exposure;
        result->reference = plan.reference;
        result->deghost_dropped = merged.deghost_dropped ? 1 : 0;
        return 0;
    }
} // namespace

static_assert(LIGHTKILN_MERGE_MAX_FRAMES == merge::kMaxFrames, "frame limit");
static_assert(LIGHTKILN_MERGE_HIST_BINS == merge::kHistBins, "histogram bins");
static_assert(sizeof(LightkilnMergeInfo) == 560 && sizeof(LightkilnMergeProgress) == 16, "layout");
static_assert(sizeof(LightkilnMergePlan) == 376 && sizeof(LightkilnMergeResult) == 1944, "layout");

extern "C" int64_t lightkiln_free_space(const char *dir)
{
    return lightkiln::File::free_space(dir);
}

extern "C" int32_t lightkiln_merge_sizeof(int32_t which)
{
    static const size_t kSizes[4] = {sizeof(LightkilnMergeInfo), sizeof(LightkilnMergeProgress), sizeof(LightkilnMergePlan),
                                     sizeof(LightkilnMergeResult)};
    return which >= 0 && which < 4 ? static_cast<int32_t>(kSizes[which]) : 0;
}

extern "C" int32_t lightkiln_merge_probe(const char *path, LightkilnMergeInfo *info)
{
    if (!info)
        return LIGHTKILN_ERR_MERGE_ARGUMENT;
    std::memset(info, 0, sizeof(*info));
    if (!path)
        return fail(info, LIGHTKILN_ERR_MERGE_ARGUMENT, "Bad argument");
    try
    {
        RawStream stream;
        const std::unique_ptr<lightkiln::internal::Raw> holder(new lightkiln::internal::Raw);
        lightkiln::internal::Raw &raw = *holder;
        open_and_check(raw, path, stream, info);
        return info->error_code;
    }
    catch (const std::exception &)
    {
        return fail(info, kOutOfMemory, "Out of memory");
    }
}

extern "C" LightkilnMergeFrame *lightkiln_merge_decode(const char *path, const char *temp_path, LightkilnCancel *cancel,
                                               LightkilnMergeProgress *progress, LightkilnMergeInfo *info)
{
    if (!info)
        return nullptr;
    std::memset(info, 0, sizeof(*info));
    if (!path || !temp_path)
    {
        fail(info, LIGHTKILN_ERR_MERGE_ARGUMENT, "Bad argument");
        return nullptr;
    }
    LightkilnMergeFrame *frame = nullptr;
    int32_t code;
    try
    {
        frame = new LightkilnMergeFrame();
        std::memset(&frame->info, 0, sizeof(frame->info));
        frame->temp_path = temp_path;
        code = decode_frame(path, *frame, cancel, progress);
    }
    catch (const std::exception &)
    {
        code = frame ? fail(&frame->info, kOutOfMemory, "Out of memory") : kOutOfMemory;
    }
    if (!frame)
    {
        fail(info, kOutOfMemory, "Out of memory");
        return nullptr;
    }
    *info = frame->info;
    if (code != 0)
    {
        lightkiln_merge_frame_free(frame);
        return nullptr;
    }
    return frame;
}

extern "C" void lightkiln_merge_frame_free(LightkilnMergeFrame *frame)
{
    if (!frame)
        return;
    const bool created = frame->file.is_open();
    frame->file.close();
    if (created)
        lightkiln::File::remove(frame->temp_path.c_str());
    delete frame;
}

extern "C" int32_t lightkiln_merge_gray_size(const LightkilnMergeFrame *frame, int32_t level, int32_t *width, int32_t *height)
{
    if (!frame || !width || !height || level < 0 || level >= kGrayLevels)
        return LIGHTKILN_ERR_MERGE_ARGUMENT;
    *width = frame->gray_w[level];
    *height = frame->gray_h[level];
    return 0;
}

extern "C" int32_t lightkiln_merge_gray(const LightkilnMergeFrame *frame, int32_t level, float gain, uint8_t *out)
{
    if (!frame || !out || level < 0 || level >= kGrayLevels || !(gain > 0))
        return LIGHTKILN_ERR_MERGE_ARGUMENT;
    const std::vector<uint16_t> &gray = frame->gray[level];
    const float k = gain / 65535.0f;
    for (size_t i = 0; i < gray.size(); i++)
        out[i] = encode8(static_cast<float>(gray[i]) * k);
    return 0;
}

extern "C" int32_t lightkiln_merge_plan(const LightkilnMergeFrame *const *frames, int32_t count, LightkilnMergePlan *out)
{
    if (!out)
        return LIGHTKILN_ERR_MERGE_ARGUMENT;
    std::memset(out, 0, sizeof(*out));
    try
    {
        Plan plan;
        if (make_plan(frames, count, nullptr, plan, out) != 0)
            return out->error_code;
        for (int i = 0; i < count; i++)
        {
            out->exposure[i] = plan.exposure[i];
            out->measured[i] = plan.measured[i];
        }
        out->reference = plan.reference;
        return 0;
    }
    catch (const std::exception &)
    {
        return fail(out, kOutOfMemory, "Out of memory");
    }
}

extern "C" int32_t lightkiln_merge_run(const LightkilnMergeFrame *const *frames, int32_t count, const double *matrices,
                                   int32_t deghost, int32_t threads, const char *output_path, LightkilnCancel *cancel,
                                   LightkilnMergeProgress *progress, LightkilnMergeResult *result)
{
    if (!result)
        return LIGHTKILN_ERR_MERGE_ARGUMENT;
    std::memset(result, 0, sizeof(*result));
    try
    {
        return run(frames, count, matrices, deghost, threads, output_path, cancel, progress, result);
    }
    catch (const std::exception &)
    {
        return fail(result, kOutOfMemory, "Out of memory");
    }
}
