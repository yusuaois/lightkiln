// Tests of DNGs compressed with JPEG XL. The blocks are made here with the encoder of libjxl. With
// arguments it is a tool:
//
//   jxl_test write <folder>             write the kinds of files made here
//   jxl_test fuzz <path> <runs> [seed]  damage or truncate the file at random and run every
//                                       function on it
//   jxl_test dump <path> <output>       write the main image as float32 (little-endian, row-major,
//                                       RGB)
#include "check.h"
#include "lightkiln_raw.h"
#include "jxl_decode.h"
#include "wide_dng.h"

#include <jxl/decode.h>
#include <jxl/encode.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <functional>
#include <limits>
#include <memory>
#include <string>
#include <vector>

using namespace lightkiln::wide;

namespace
{
    using Buffer = std::vector<uint8_t>;

    struct Rng
    {
        uint64_t s;
        explicit Rng(uint64_t seed) : s(seed * 2685821657736338717ULL + 1442695040888963407ULL) {}
        uint32_t below(uint32_t n)
        {
            s ^= s >> 12;
            s ^= s << 25;
            s ^= s >> 27;
            return static_cast<uint32_t>(((s * 2685821657736338717ULL) >> 32) % n);
        }
    };

    std::string temp_path(const char *name)
    {
        const char *dir = std::getenv("TMPDIR");
#ifdef _WIN32
        if (!dir)
            dir = std::getenv("TEMP");
#endif
        return std::string(dir ? dir : "/tmp") + "/" + name;
    }

    bool save(const std::string &path, const Buffer &data)
    {
        lightkiln::File f;
        return f.open(path.c_str(), lightkiln::File::Mode::create) && f.write_at(0, data.data(), data.size());
    }

    bool load(const std::string &path, Buffer &data)
    {
        FileBytes f;
        if (!f.open(path.c_str()))
            return false;
        data.resize(static_cast<size_t>(f.size()));
        return f.read(0, data.data(), data.size());
    }

    struct Memory : Bytes
    {
        Buffer data;
        uint64_t size() const override { return data.size(); }
        bool read(uint64_t offset, void *dst, size_t count) const override
        {
            if (count > data.size() || offset > data.size() - count)
                return false;
            std::memcpy(dst, data.data() + offset, count);
            return true;
        }
    };

    // ---- Encode ----
    //
    // Stored numbers: integers as they are, floating point as the bits of half floats.
    struct Picture
    {
        int width = 0, height = 0;
        bool floating = false;
        int bits = 16;
        std::vector<uint16_t> rgb;
        uint16_t &at(int x, int y, int c)
        {
            return rgb[(static_cast<size_t>(y) * static_cast<size_t>(width) + static_cast<size_t>(x)) * 3 + static_cast<size_t>(c)];
        }
        // Beyond the image, repeats its edge.
        Picture crop(int x0, int y0, int w, int h) const
        {
            Picture out;
            out.width = w;
            out.height = h;
            out.floating = floating;
            out.bits = bits;
            for (int y = 0; y < h; y++)
                for (int x = 0; x < w; x++)
                    for (int c = 0; c < 3; c++)
                        out.rgb.push_back(const_cast<Picture *>(this)->at(std::min(x0 + x, width - 1), std::min(y0 + y, height - 1), c));
            return out;
        }
    };

    // Smooth base with noise. Floating-point pictures go up to 4 and have a few special values.
    Picture picture(int width, int height, bool floating, int bits, uint64_t seed = 1)
    {
        Picture p;
        p.width = width;
        p.height = height;
        p.floating = floating;
        p.bits = bits;
        Rng rng(seed);
        const double top = floating ? 4 : (1 << bits) - 1;
        for (int y = 0; y < height; y++)
            for (int x = 0; x < width; x++)
                for (int c = 0; c < 3; c++)
                {
                    const double v = 0.5 + 0.4 * std::sin(x * 0.02 + c) * std::cos(y * 0.03 - c) + (rng.below(1000) - 500.0) * 1e-5;
                    p.rgb.push_back(floating ? to_half(static_cast<float>(v * top)) : static_cast<uint16_t>(std::lround(v * top)));
                }
        const uint16_t ends[2] = {0, static_cast<uint16_t>(floating ? 0x7bff : (1 << bits) - 1)};
        p.at(3, 2, 0) = ends[0];
        p.at(4, 2, 1) = ends[1];
        if (floating)
            p.at(5, 2, 2) = 0x0001; // smallest positive number
        return p;
    }

    struct Encoding
    {
        // 0: lossless.
        float distance = 0;
        bool container = false;
        // Orientation in the codestream.
        JxlOrientation orientation = JXL_ORIENT_IDENTITY;
        // 1 is gray, 4 has an alpha channel.
        int channels = 3;
        int frames = 1;
    };

    // Linear, with primaries wider than sRGB.
    JxlColorEncoding wide_gamut(bool gray)
    {
        JxlColorEncoding color;
        JxlColorEncodingSetToLinearSRGB(&color, gray);
        if (!gray)
        {
            color.white_point = JXL_WHITE_POINT_CUSTOM;
            color.white_point_xy[0] = 0.3457;
            color.white_point_xy[1] = 0.3585;
            color.primaries = JXL_PRIMARIES_CUSTOM;
            const double red[2] = {0.7347, 0.2653}, green[2] = {0.1596, 0.8404}, blue[2] = {0.0366, 0.0001};
            std::copy(red, red + 2, color.primaries_red_xy);
            std::copy(green, green + 2, color.primaries_green_xy);
            std::copy(blue, blue + 2, color.primaries_blue_xy);
        }
        return color;
    }

    Buffer encode(const Picture &p, const Encoding &how = Encoding())
    {
        const std::unique_ptr<JxlEncoder, decltype(&JxlEncoderDestroy)> holder(JxlEncoderCreate(nullptr), &JxlEncoderDestroy);
        JxlEncoder *enc = holder.get();
        const bool gray = how.channels == 1, animated = how.frames > 1;
        JxlBasicInfo info;
        JxlEncoderInitBasicInfo(&info);
        info.xsize = static_cast<uint32_t>(p.width);
        info.ysize = static_cast<uint32_t>(p.height);
        info.bits_per_sample = static_cast<uint32_t>(p.bits);
        info.exponent_bits_per_sample = p.floating ? 5 : 0;
        info.num_color_channels = gray ? 1 : 3;
        info.num_extra_channels = how.channels == 4 ? 1 : 0;
        info.alpha_bits = how.channels == 4 ? info.bits_per_sample : 0;
        info.alpha_exponent_bits = how.channels == 4 ? info.exponent_bits_per_sample : 0;
        info.uses_original_profile = how.distance == 0;
        info.orientation = how.orientation;
        if (animated)
        {
            info.have_animation = JXL_TRUE;
            info.animation.tps_numerator = 10;
            info.animation.tps_denominator = 1;
        }
        const JxlColorEncoding color = wide_gamut(gray);
        bool ok = JxlEncoderUseContainer(enc, how.container) == JXL_ENC_SUCCESS &&
                  JxlEncoderSetBasicInfo(enc, &info) == JXL_ENC_SUCCESS && JxlEncoderSetColorEncoding(enc, &color) == JXL_ENC_SUCCESS;
        JxlEncoderFrameSettings *frame = JxlEncoderFrameSettingsCreate(enc, nullptr);
        ok = ok && JxlEncoderFrameSettingsSetOption(frame, JXL_ENC_FRAME_SETTING_EFFORT, 3) == JXL_ENC_SUCCESS &&
             (how.distance == 0 ? JxlEncoderSetFrameLossless(frame, JXL_TRUE) : JxlEncoderSetFrameDistance(frame, how.distance)) ==
                 JXL_ENC_SUCCESS;
        const JxlBitDepth depth = {JXL_BIT_DEPTH_FROM_CODESTREAM, 0, 0};
        ok = ok && JxlEncoderSetFrameBitDepth(frame, &depth) == JXL_ENC_SUCCESS;
        const bool narrow = !p.floating && p.bits == 8;
        Buffer samples;
        for (size_t i = 0; i < p.rgb.size(); i += 3)
            for (int c = 0; c < how.channels; c++)
            {
                const uint16_t v = p.rgb[i + static_cast<size_t>(c % 3)];
                samples.push_back(static_cast<uint8_t>(v & 255));
                if (!narrow)
                    samples.push_back(static_cast<uint8_t>(v >> 8));
            }
        const JxlPixelFormat format = {static_cast<uint32_t>(how.channels),
                                       p.floating ? JXL_TYPE_FLOAT16 : narrow ? JXL_TYPE_UINT8 : JXL_TYPE_UINT16, JXL_LITTLE_ENDIAN, 0};
        for (int i = 0; i < how.frames; i++)
        {
            JxlFrameHeader header;
            JxlEncoderInitFrameHeader(&header);
            header.duration = animated ? 1 : 0;
            ok = ok && JxlEncoderSetFrameHeader(frame, &header) == JXL_ENC_SUCCESS &&
                 JxlEncoderAddImageFrame(frame, &format, samples.data(), samples.size()) == JXL_ENC_SUCCESS;
        }
        JxlEncoderCloseInput(enc);
        Buffer out(1 << 16);
        size_t used = 0;
        for (JxlEncoderStatus status = JXL_ENC_NEED_MORE_OUTPUT; ok && status != JXL_ENC_SUCCESS;)
        {
            uint8_t *next = out.data() + used;
            size_t left = out.size() - used;
            status = JxlEncoderProcessOutput(enc, &next, &left);
            used = out.size() - left;
            if (status == JXL_ENC_NEED_MORE_OUTPUT)
                out.resize(out.size() * 2);
            else
                ok = status == JXL_ENC_SUCCESS;
        }
        CHECK(ok);
        out.resize(ok ? used : 0);
        return out;
    }

    // Decodes with libjxl directly, without the code under test.
    std::vector<float> reference(const Buffer &data, bool original)
    {
        std::vector<float> out;
        const std::unique_ptr<JxlDecoder, decltype(&JxlDecoderDestroy)> holder(JxlDecoderCreate(nullptr), &JxlDecoderDestroy);
        JxlDecoder *dec = holder.get();
        JxlDecoderSubscribeEvents(dec, JXL_DEC_COLOR_ENCODING | JXL_DEC_FULL_IMAGE);
        JxlDecoderSetInput(dec, data.data(), data.size());
        JxlDecoderCloseInput(dec);
        const JxlPixelFormat format = {3, JXL_TYPE_FLOAT, JXL_NATIVE_ENDIAN, 0};
        for (;;)
            switch (JxlDecoderProcessInput(dec))
            {
            case JXL_DEC_COLOR_ENCODING:
            {
                JxlColorEncoding color = wide_gamut(false);
                if (!original)
                    JxlColorEncodingSetToSRGB(&color, JXL_FALSE);
                CHECK(JxlDecoderSetOutputColorProfile(dec, &color, nullptr, 0) == JXL_DEC_SUCCESS);
                break;
            }
            case JXL_DEC_NEED_IMAGE_OUT_BUFFER:
            {
                size_t bytes = 0;
                JxlDecoderImageOutBufferSize(dec, &format, &bytes);
                out.resize(bytes / sizeof(float));
                JxlDecoderSetImageOutBuffer(dec, &format, out.data(), bytes);
                break;
            }
            case JXL_DEC_FULL_IMAGE:
                return out;
            default:
                CHECK(false);
                return {};
            }
    }

    // ---- Decode a stream ----
    template <class T>
    Status decode(const Buffer &data, const Picture &p, std::vector<T> &out, int threads = 1,
                  const std::function<bool()> &cancelled = nullptr)
    {
        const size_t width = static_cast<size_t>(p.width);
        out.assign(p.rgb.size(), T(-1));
        const JxlImage image = {p.width, p.height, p.floating, p.bits};
        return decode_jxl(data.data(), data.size(), image, threads, cancelled, [&](size_t x, size_t y, size_t n, const void *rgb) {
            std::memcpy(out.data() + (y * width + x) * 3, rgb, n * 3 * sizeof(T));
        });
    }

    std::vector<float> floats(const Picture &p)
    {
        std::vector<float> out;
        for (uint16_t v : p.rgb)
            out.push_back(from_half(v));
        return out;
    }

    void test_lossless()
    {
        SECTION("lossless");
        const Picture half = picture(300, 280, true, 16);
        for (bool container : {false, true})
            for (int threads : {1, 3})
            {
                Encoding how;
                how.container = container;
                std::vector<float> got;
                CHECK(decode(encode(half, how), half, got, threads) == Status::ok);
                CHECK(got == floats(half));
            }
        for (int bits : {8, 10, 12, 14, 16})
        {
            const Picture whole = picture(270, 200, false, bits);
            std::vector<uint16_t> got;
            CHECK(decode(encode(whole), whole, got, 2) == Status::ok);
            CHECK(got == whole.rgb);
        }
        // The orientation is only in the file header: one in the codestream is not applied.
        Encoding turned;
        turned.orientation = JXL_ORIENT_ROTATE_90_CW;
        std::vector<float> got;
        CHECK(decode(encode(half, turned), half, got) == Status::ok);
        CHECK(got == floats(half));
    }

    void test_lossy()
    {
        SECTION("lossy");
        const Picture half = picture(600, 520, true, 16);
        Encoding how;
        how.distance = 0.5f;
        const Buffer data = encode(half, how);
        const std::vector<float> direct = reference(data, true), srgb = reference(data, false), source = floats(half);
        std::vector<float> one, four;
        CHECK(decode(data, half, one, 1) == Status::ok);
        CHECK(decode(data, half, four, 4) == Status::ok);
        CHECK(one == direct);
        CHECK(four == direct);
        // Close to the original and far from a version converted to sRGB.
        double near = 0, far = 0;
        for (size_t i = 0; i < source.size(); i++)
        {
            near += std::fabs(static_cast<double>(std::min(source[i], 4.0f) - one[i]));
            far += std::fabs(static_cast<double>(srgb[i] - one[i]));
        }
        CHECK_OP(near / static_cast<double>(source.size()), <, 0.15);
        CHECK_OP(far / static_cast<double>(source.size()), >, 0.5);

        const Picture whole = picture(300, 280, false, 16);
        const Buffer packed = encode(whole, how);
        const std::vector<float> exact = reference(packed, true);
        std::vector<uint16_t> got;
        CHECK(decode(packed, whole, got, 2) == Status::ok);
        double worst = 0;
        for (size_t i = 0; i < got.size(); i++)
            worst = std::max(worst, std::fabs(got[i] - std::min(std::max(static_cast<double>(exact[i]), 0.0), 1.0) * 65535));
        CHECK_OP(worst, <, 0.51);
    }

    void test_refused()
    {
        SECTION("refused");
        const Picture whole = picture(90, 70, false, 16), half = picture(90, 70, true, 16);
        std::vector<uint16_t> ints;
        std::vector<float> reals;
        const Buffer good = encode(whole);
        CHECK(decode(good, whole, ints) == Status::ok);
        // Wrong size, integer as floating point, floating point as integer.
        CHECK(decode(encode(whole.crop(0, 0, 91, 70)), whole, ints) == Status::corrupt);
        CHECK(decode(encode(whole.crop(0, 0, 90, 69)), whole, ints) == Status::corrupt);
        CHECK(decode(encode(half), whole, ints) == Status::corrupt);
        CHECK(decode(good, half, reals) == Status::corrupt);
        // Gray, alpha, several frames.
        for (int channels : {1, 4})
        {
            Encoding how;
            how.channels = channels;
            CHECK(decode(encode(whole, how), whole, ints) == Status::corrupt);
        }
        Encoding moving;
        moving.frames = 2;
        CHECK(decode(encode(whole, moving), whole, ints) == Status::corrupt);
        // Incomplete, or not JPEG XL.
        bool refused = true;
        for (size_t n = 0; n < good.size(); n += 1 + good.size() / 60)
            refused = refused && decode(Buffer(good.begin(), good.begin() + static_cast<std::ptrdiff_t>(n)), whole, ints) == Status::corrupt;
        CHECK(refused);
        CHECK(decode(Buffer(5000, 0x5a), whole, ints) == Status::corrupt);
    }

    void test_cancel()
    {
        SECTION("cancel");
        const Picture whole = picture(1500, 1200, false, 16);
        const Buffer data = encode(whole);
        std::vector<uint16_t> got;
        for (int threads : {1, 4})
            for (int after : {0, 3, 9})
            {
                std::atomic<int> asked{0};
                CHECK(decode(data, whole, got, threads, [&] { return asked.fetch_add(1) >= after; }) == Status::cancelled);
                CHECK_OP(asked.load(), <=, after + threads);
            }
    }

    // ---------- DNG ----------
    void put(Buffer &d, uint64_t v, int bytes, bool big)
    {
        for (int i = 0; i < bytes; i++)
            d.push_back(static_cast<uint8_t>(v >> (8 * (big ? bytes - 1 - i : i))));
    }

    // An IFD. Numbers are stored as LONG, fractions as SRATIONAL.
    class Ifd
    {
      public:
        explicit Ifd(bool big) : big_(big) {}
        void raw(uint16_t tag, uint16_t type, uint32_t count, const Buffer &data) { entries_.push_back({tag, type, count, data}); }
        void longs(uint16_t tag, const std::vector<uint32_t> &v)
        {
            Buffer d;
            for (uint32_t x : v)
                put(d, x, 4, big_);
            raw(tag, 4, static_cast<uint32_t>(v.size()), d);
        }
        void shorts(uint16_t tag, const std::vector<uint16_t> &v)
        {
            Buffer d;
            for (uint16_t x : v)
                put(d, x, 2, big_);
            raw(tag, 3, static_cast<uint32_t>(v.size()), d);
        }
        void reals(uint16_t tag, const std::vector<double> &v)
        {
            Buffer d;
            for (double x : v)
            {
                put(d, static_cast<uint32_t>(static_cast<int32_t>(std::lround(x * 1e6))), 4, big_);
                put(d, 1000000, 4, big_);
            }
            raw(tag, 10, static_cast<uint32_t>(v.size()), d);
        }
        // Appends to out. Values that do not fit follow it.
        void write(Buffer &out)
        {
            std::sort(entries_.begin(), entries_.end(), [](const Entry &a, const Entry &b) { return a.tag < b.tag; });
            Buffer extra;
            const size_t extra_at = out.size() + 2 + entries_.size() * 12 + 4;
            put(out, entries_.size(), 2, big_);
            for (Entry &e : entries_)
            {
                put(out, e.tag, 2, big_);
                put(out, e.type, 2, big_);
                put(out, e.count, 4, big_);
                if (e.data.size() > 4)
                {
                    put(out, extra_at + extra.size(), 4, big_);
                    e.data.resize((e.data.size() + 1) & ~size_t(1));
                    extra.insert(extra.end(), e.data.begin(), e.data.end());
                }
                else
                {
                    e.data.resize(4);
                    out.insert(out.end(), e.data.begin(), e.data.end());
                }
            }
            put(out, 0, 4, big_);
            out.insert(out.end(), extra.begin(), extra.end());
        }

      private:
        struct Entry
        {
            uint16_t tag, type;
            uint32_t count;
            Buffer data;
        };
        bool big_;
        std::vector<Entry> entries_;
    };

    // A MapPolynomial for the whole image.
    struct Polynomial
    {
        uint32_t plane, planes;
        std::vector<double> coefficient;
        uint32_t row_pitch = 1;
    };

    // OpcodeList2: another opcode first, then these polynomials.
    Buffer opcodes(const std::vector<Polynomial> &list, uint32_t width, uint32_t height)
    {
        Buffer d;
        put(d, list.size() + 1, 4, true);
        for (uint32_t v : {9u, 0x01030000u, 1u, 12u, 0u, 0u, 0u}) // GainMap, whose content is not read
            put(d, v, 4, true);
        for (const Polynomial &p : list)
        {
            for (uint32_t v : {8u, 0x01030000u, 0u, static_cast<uint32_t>(36 + 8 * p.coefficient.size()), 0u, 0u, height, width, p.plane,
                               p.planes, p.row_pitch, 1u, static_cast<uint32_t>(p.coefficient.size() - 1)})
                put(d, v, 4, true);
            for (double c : p.coefficient)
            {
                uint64_t bits;
                std::memcpy(&bits, &c, sizeof bits);
                put(d, bits, 8, true);
            }
        }
        return d;
    }

    // Small preview with 16 × 12 pixels.
    Buffer small_rgb()
    {
        Buffer rgb(16 * 12 * 3);
        for (size_t i = 0; i < rgb.size(); i++)
            rgb[i] = static_cast<uint8_t>(i * 37 % 251);
        return rgb;
    }

    struct Dng
    {
        bool jxl = true;
        Encoding encoding;
        bool big = false;
        // 0: strips with tile_height rows each.
        int tile_width = 128, tile_height = 96;
        std::vector<uint16_t> black, white, table;
        std::vector<Polynomial> curves;
        bool mosaic = false;
        // 8-bit preview in JPEG XL, besides a small uncompressed one (small_rgb).
        Buffer preview;
        int preview_width = 0, preview_height = 0;
        bool small_preview = false;
        uint16_t orientation = 1;
        // Pixels cropped on every side.
        int margin = 0;
        double exposure = 0;
    };

    Buffer make_dng(const Picture &p, const Dng &how)
    {
        Buffer out = {static_cast<uint8_t>(how.big ? 'M' : 'I'), static_cast<uint8_t>(how.big ? 'M' : 'I')};
        put(out, 42, 2, how.big);
        put(out, 0, 4, how.big);
        std::vector<uint32_t> offsets, counts;
        const int across = how.tile_width ? how.tile_width : p.width;
        for (int y = 0; y < p.height; y += how.tile_height)
            for (int x = 0; x < p.width; x += across)
            {
                const Picture part = p.crop(x, y, across, how.tile_width ? how.tile_height : std::min(how.tile_height, p.height - y));
                Buffer data;
                if (how.jxl)
                    data = encode(part, how.encoding);
                else
                    for (uint16_t v : part.rgb)
                        put(data, v, 2, how.big);
                offsets.push_back(static_cast<uint32_t>(out.size()));
                counts.push_back(static_cast<uint32_t>(data.size()));
                out.insert(out.end(), data.begin(), data.end());
                out.resize((out.size() + 1) & ~size_t(1));
            }
        const uint32_t width = static_cast<uint32_t>(p.width), height = static_cast<uint32_t>(p.height);
        const uint16_t samples = how.mosaic ? 1 : 3;

        Ifd main(how.big);
        main.longs(254, {0});
        main.longs(256, {width});
        main.longs(257, {height});
        main.shorts(258, std::vector<uint16_t>(samples, static_cast<uint16_t>(p.bits)));
        main.shorts(259, {static_cast<uint16_t>(how.jxl ? 52546 : 1)});
        main.shorts(262, {static_cast<uint16_t>(how.mosaic ? 32803 : 34892)});
        main.shorts(277, {samples});
        main.shorts(284, {1});
        main.shorts(339, std::vector<uint16_t>(samples, p.floating ? 3 : 1));
        if (how.tile_width)
        {
            main.longs(322, {static_cast<uint32_t>(how.tile_width)});
            main.longs(323, {static_cast<uint32_t>(how.tile_height)});
        }
        else
            main.longs(278, {static_cast<uint32_t>(how.tile_height)});
        main.longs(how.tile_width ? 324 : 273, offsets);
        main.longs(how.tile_width ? 325 : 279, counts);
        if (how.mosaic)
        {
            main.shorts(33421, {2, 2});
            main.raw(33422, 1, 4, {0, 1, 1, 2});
        }
        if (!how.table.empty())
            main.shorts(50712, how.table);
        if (!how.black.empty())
            main.shorts(50714, how.black);
        if (!how.white.empty())
            main.shorts(50717, how.white);
        if (!how.curves.empty())
        {
            const Buffer list = opcodes(how.curves, width, height);
            main.raw(51009, 7, static_cast<uint32_t>(list.size()), list);
        }
        if (how.margin)
        {
            const uint32_t m = static_cast<uint32_t>(how.margin);
            main.longs(50829, {m, m, height - m, width - m});
        }
        std::vector<uint32_t> children = {static_cast<uint32_t>(out.size())};
        main.write(out);
        if (!how.preview.empty())
        {
            const uint32_t at = static_cast<uint32_t>(out.size());
            out.insert(out.end(), how.preview.begin(), how.preview.end());
            out.resize((out.size() + 1) & ~size_t(1));
            Ifd preview(how.big);
            preview.longs(254, {1});
            preview.longs(256, {static_cast<uint32_t>(how.preview_width)});
            preview.longs(257, {static_cast<uint32_t>(how.preview_height)});
            preview.shorts(258, {8, 8, 8});
            preview.shorts(259, {52546});
            preview.shorts(262, {2});
            preview.longs(273, {at});
            preview.shorts(277, {3});
            preview.longs(278, {static_cast<uint32_t>(how.preview_height)});
            preview.longs(279, {static_cast<uint32_t>(how.preview.size())});
            children.push_back(static_cast<uint32_t>(out.size()));
            preview.write(out);
        }

        Ifd first(how.big);
        if (how.small_preview)
        {
            first.longs(254, {1});
            first.longs(256, {16});
            first.longs(257, {12});
            first.shorts(258, {8, 8, 8});
            first.shorts(259, {1});
            first.shorts(262, {2});
            first.longs(273, {static_cast<uint32_t>(out.size())});
            first.shorts(277, {3});
            first.longs(278, {12});
            first.longs(279, {16 * 12 * 3});
            const Buffer rgb = small_rgb();
            out.insert(out.end(), rgb.begin(), rgb.end());
        }
        first.raw(271, 2, 6, {'E', '4', 'p', 'i', 'x', 0});
        first.raw(272, 2, 4, {'J', 'x', 'l', 0});
        first.shorts(274, {how.orientation});
        first.longs(330, children);
        first.raw(50706, 1, 4, {1, 7, 0, 0});
        first.raw(50707, 1, 4, {1, 7, 0, 0});
        first.raw(50708, 2, 10, {'E', '4', 'p', 'i', 'x', ' ', 'J', 'x', 'l', 0});
        first.reals(50721, {0.7034, -0.0804, -0.1014, -0.442, 1.2564, 0.2058, -0.0851, 0.1994, 0.5758});
        first.reals(50728, {0.5, 1, 0.625});
        first.reals(50730, {how.exposure});
        first.shorts(50778, {21});
        const uint32_t at = static_cast<uint32_t>(out.size());
        first.write(out);
        Buffer head;
        put(head, at, 4, how.big);
        std::copy(head.begin(), head.end(), out.begin() + 4);
        return out;
    }

    // ---- Read ----
    Status read_all(const Bytes &file, std::vector<float> &rgb, Layout &layout, int threads = 1,
                    const std::function<bool()> &cancelled = nullptr)
    {
        const Status status = probe(file, layout);
        if (status != Status::ok)
            return status;
        const size_t width = static_cast<size_t>(layout.width);
        rgb.assign(width * static_cast<size_t>(layout.height) * 3, -1);
        return scan(file, layout, threads, cancelled, [&](int x, int y, int n, const float *row) {
            std::copy(row, row + n * 3, rgb.data() + (static_cast<size_t>(y) * width + static_cast<size_t>(x)) * 3);
        });
    }

    Status read_dng(const Picture &p, const Dng &how, std::vector<float> &rgb, int threads = 1)
    {
        Memory file;
        file.data = make_dng(p, how);
        Layout layout;
        return read_all(file, rgb, layout, threads);
    }

    // Stored numbers → linear values, written a second time from the definition.
    std::vector<float> expected(const Picture &p, const Dng &how)
    {
        std::vector<float> out;
        const double top = p.floating ? 1 : (1 << p.bits) - 1;
        for (size_t i = 0; i < p.rgb.size(); i++)
        {
            const uint32_t c = static_cast<uint32_t>(i % 3);
            double v = p.floating ? static_cast<double>(from_half(p.rgb[i])) : p.rgb[i];
            if (!how.table.empty())
                v = how.table[std::min<size_t>(p.rgb[i], how.table.size() - 1)];
            const double black = how.black.empty() ? 0 : how.black[c], white = how.white.empty() ? top : how.white[c];
            v = std::max(0.0, (v - black) / (white - black));
            for (const Polynomial &poly : how.curves)
                if (c >= poly.plane && c < poly.plane + poly.planes)
                {
                    double y = 0;
                    for (size_t k = 0; k < poly.coefficient.size(); k++)
                        y += poly.coefficient[k] * std::pow(v, static_cast<double>(k));
                    v = std::max(0.0, y);
                }
            out.push_back(static_cast<float>(v));
        }
        return out;
    }

    double difference(const std::vector<float> &a, const std::vector<float> &b)
    {
        if (a.size() != b.size())
            return 1e9;
        double worst = 0;
        for (size_t i = 0; i < a.size(); i++)
            worst = std::max(worst, std::fabs(static_cast<double>(a[i] - b[i])) / std::max(1.0, std::fabs(static_cast<double>(b[i]))));
        return worst;
    }

    void test_scan()
    {
        SECTION("scan");
        const Picture half = picture(300, 200, true, 16), whole = picture(300, 200, false, 16), ten = picture(300, 200, false, 10);
        const std::vector<Polynomial> cubic = {{0, 1, {0.01, 0.5, 0.2, 0.3}}, {1, 2, {-0.05, 1.05}}, {2, 1, {0, 0, 1}}};
        std::vector<uint16_t> table;
        for (int i = 0; i < 700; i++)
            table.push_back(static_cast<uint16_t>(i * i / 8));
        std::vector<Dng> cases(7);
        cases[1].big = true;
        cases[2].tile_width = 0; // strips, the last one shorter
        cases[3].tile_width = 512;
        cases[3].tile_height = 256; // a single block, larger than the image
        cases[4].black = {100, 200, 300};
        cases[4].white = {1000, 900, 800};
        cases[5].curves = cubic;
        cases[6].curves = cubic;
        cases[6].black = {3, 2, 1};
        cases[6].white = {60000, 50000, 40000};
        for (size_t i = 0; i < cases.size(); i++)
            for (const Picture *p : {&half, &whole, &ten})
            {
                Dng how = cases[i];
                if (i == 6 && p == &ten)
                    how.table = table;
                std::vector<float> got, again;
                CHECK(read_dng(*p, how, got) == Status::ok);
                CHECK_OP(difference(got, expected(*p, how)), <, 2e-6);
                for (int threads : {2, 3, 16})
                {
                    CHECK(read_dng(*p, how, again, threads) == Status::ok);
                    CHECK(again == got);
                }
            }

        // Lossy: block by block gives the same as decoding directly.
        Dng lossy;
        lossy.encoding.distance = 1;
        lossy.tile_width = 300;
        lossy.tile_height = 200;
        std::vector<float> got;
        CHECK(read_dng(half, lossy, got, 4) == Status::ok);
        std::vector<float> direct = reference(encode(half, lossy.encoding), true);
        for (float &v : direct)
            v = std::max(v, 0.0f);
        CHECK(got == direct);

        // Floating point with negative values and infinity.
        Picture odd = half;
        odd.at(7, 7, 0) = 0xc000;
        odd.at(8, 7, 0) = 0x7c00;
        CHECK(read_dng(odd, Dng(), got) == Status::ok);
        CHECK(std::all_of(got.begin(), got.end(), [](float v) { return v >= 0 && std::isfinite(v); }));
    }

    void test_bad_dng()
    {
        SECTION("bad dng");
        const Picture whole = picture(300, 200, false, 16);
        std::vector<float> got;
        // Polynomials with a degree too high, or for every second row only.
        Dng how;
        how.curves = {{0, 3, std::vector<double>(10, 0.1)}};
        CHECK(read_dng(whole, how, got) == Status::corrupt);
        how.curves = {{0, 3, {0, 1}, 2}};
        CHECK(read_dng(whole, how, got) == Status::unsupported);
        how.curves = {{0, 3, {0, std::numeric_limits<double>::infinity()}}};
        CHECK(read_dng(whole, how, got) == Status::corrupt);
        how.curves = {{3, 1, {0, 1}}};
        CHECK(read_dng(whole, how, got) == Status::corrupt);
        // Integers without JPEG XL and files with a mosaic do not belong here.
        how = Dng();
        how.jxl = false;
        CHECK(read_dng(whole, how, got) == Status::not_wide);
        how = Dng();
        how.mosaic = true;
        CHECK(read_dng(whole, how, got) == Status::not_wide);

        // A damaged block and a truncated file.
        Memory file;
        file.data = make_dng(whole, Dng());
        Layout layout;
        CHECK(probe(file, layout) == Status::ok);
        CHECK_OP(layout.blocks(), ==, 9);
        for (size_t i = 0; i < 40; i++)
            file.data[static_cast<size_t>(layout.offsets[4]) + 20 + i] ^= 0x55;
        CHECK(read_all(file, got, layout, 3) == Status::corrupt);
        CHECK(probe(file, layout) == Status::ok);
        layout.counts[8] /= 2;
        const auto ignore = [](int, int, int, const float *) {};
        CHECK(scan(file, layout, 3, nullptr, ignore) == Status::corrupt);
        layout.offsets[0] = file.data.size();
        CHECK(scan(file, layout, 3, nullptr, ignore) == Status::corrupt);

        // Cancelled halfway.
        file.data = make_dng(whole, Dng());
        std::atomic<int> asked{0};
        CHECK(read_all(file, got, layout, 2, [&] { return asked.fetch_add(1) > 4; }) == Status::cancelled);
    }

    // ---- Exported functions ----
    struct Result
    {
        int error = 0;
        std::string message;
        int width = 0, height = 0, channels = 0, wide = 0, format = 0;
        Buffer pixels;
        bool operator==(const Result &o) const
        {
            return error == o.error && message == o.message && width == o.width && height == o.height && channels == o.channels &&
                   wide == o.wide && format == o.format && pixels == o.pixels;
        }
    };

    Result take(LightkilnDecodeResult *r)
    {
        Result out;
        out.error = r->error_code;
        out.message = r->error_message;
        out.width = r->width;
        out.height = r->height;
        out.channels = r->channels;
        out.wide = r->wide;
        out.format = r->thumb_format;
        if (r->pixels)
            out.pixels.assign(r->pixels, r->pixels + r->pixels_size);
        lightkiln_free_result(r);
        return out;
    }

    // The highest of the 8 bits are enough to compare: a square root curve.
    const Buffer &lut()
    {
        static const Buffer table = [] {
            Buffer t(65536);
            for (size_t i = 0; i < t.size(); i++)
                t[i] = static_cast<uint8_t>(std::lround(std::sqrt(static_cast<double>(i) / 65535) * 255));
            return t;
        }();
        return table;
    }

    Result rgba8(const std::string &path, LightkilnCancel *cancel = nullptr) { return take(lightkiln_decode_rgba8(path.c_str(), 0, lut().data(), cancel)); }

    // Lossless JPEG XL and uncompressed data decode to the same.
    void test_same_as_plain()
    {
        SECTION("same as plain");
        const std::string path = temp_path("lightkiln_jxl.dng");
        for (const bool floating : {false, true})
            for (const int margin : {0, 10})
            {
                const Picture p = picture(300, 200, floating, 16);
                Dng how;
                how.margin = margin;
                how.exposure = 0.5;
                if (!floating)
                {
                    how.black = {100, 200, 300};
                    how.white = {60000, 60000, 60000};
                }
                CHECK(save(path, make_dng(p, how)));
                const Result packed = rgba8(path);
                how.jxl = false;
                CHECK(save(path, make_dng(p, how)));
                const Result plain = rgba8(path);
                CHECK_OP(plain.error, ==, 0);
                CHECK_OP(plain.width, ==, 300 - 2 * margin);
                CHECK_OP(plain.wide, ==, floating ? 1 : 0);
                CHECK_OP(plain.channels, ==, floating ? 8 : 4);
                CHECK(packed == plain);
            }

        // Fewer than 16 bits: the same as storing these numbers with 16 bits and stating the
        // maximum.
        for (const int bits : {8, 12})
        {
            Picture p = picture(300, 200, false, bits);
            CHECK(save(path, make_dng(p, Dng())));
            const Result narrow = rgba8(path);
            Dng how;
            how.white = std::vector<uint16_t>(3, static_cast<uint16_t>((1 << bits) - 1));
            p.bits = 16;
            how.jxl = false;
            CHECK(save(path, make_dng(p, how)));
            CHECK_OP(narrow.error, ==, 0);
            CHECK(narrow == rgba8(path));
        }

        // Polynomials: applying them differs by less than one level from storing computed values.
        const Picture source = picture(300, 200, false, 16);
        Picture shaped = source;
        Dng how;
        how.curves = {{0, 3, {0, 0.4, 0.6}}};
        const std::vector<float> values = expected(source, how);
        for (size_t i = 0; i < values.size(); i++)
            shaped.rgb[i] = static_cast<uint16_t>(std::lround(static_cast<double>(values[i]) * 65535));
        CHECK(save(path, make_dng(source, how)));
        const Result curved = rgba8(path);
        CHECK(save(path, make_dng(shaped, Dng())));
        const Result stored = rgba8(path);
        CHECK_OP(curved.error, ==, 0);
        CHECK(curved.pixels.size() == stored.pixels.size() && !curved.pixels.empty());
        int worst = 0;
        for (size_t i = 0; i < std::min(curved.pixels.size(), stored.pixels.size()); i++)
            worst = std::max(worst, std::abs(curved.pixels[i] - stored.pixels[i]));
        CHECK_OP(worst, <=, 1);
        std::remove(path.c_str());
    }

    // The linear values used for merging are the same too: merged, they give the same file.
    void test_merge_decode()
    {
        SECTION("merge decode");
        const std::string path = temp_path("lightkiln_jxl.dng"), merged = temp_path("lightkiln_jxl.merged.dng");
        const Picture p = picture(300, 200, false, 16);
        Buffer files[2];
        for (int jxl = 0; jxl < 2; jxl++)
        {
            Dng how;
            how.jxl = jxl == 1;
            CHECK(save(path, make_dng(p, how)));
            LightkilnMergeFrame *frames[2];
            for (int i = 0; i < 2; i++)
            {
                const std::string values = temp_path(i == 0 ? "lightkiln_jxl.0" : "lightkiln_jxl.1");
                LightkilnMergeInfo info;
                CHECK(lightkiln_merge_probe(path.c_str(), &info) == 0);
                frames[i] = lightkiln_merge_decode(path.c_str(), values.c_str(), nullptr, nullptr, &info);
                CHECK(frames[i] != nullptr);
            }
            LightkilnMergeResult result;
            CHECK_OP(lightkiln_merge_run(frames, 2, nullptr, 0, 1, merged.c_str(), nullptr, nullptr, &result), ==, 0);
            CHECK(load(merged, files[jxl]));
            for (LightkilnMergeFrame *frame : frames)
                lightkiln_merge_frame_free(frame);
        }
        CHECK(!files[0].empty());
        CHECK(files[0] == files[1]);
        std::remove(merged.c_str());
        std::remove(path.c_str());
    }

    void test_api_errors()
    {
        SECTION("api errors");
        const std::string path = temp_path("lightkiln_jxl.dng");
        for (const bool floating : {false, true})
        {
            const Picture p = picture(300, 200, floating, 16);
            Buffer good = make_dng(p, Dng());
            // A damaged block does not affect the next decode of another photo.
            Memory file;
            file.data = good;
            Layout layout;
            CHECK(probe(file, layout) == Status::ok);
            Buffer bad = good;
            std::fill_n(bad.begin() + static_cast<std::ptrdiff_t>(layout.offsets[5]) + 16, 60, uint8_t(0xff));
            CHECK(save(path, bad));
            const Result broken = rgba8(path);
            CHECK(broken.error != 0 && broken.error != LIGHTKILN_ERR_UNSUPPORTED_COMPRESSION);
            CHECK(broken.pixels.empty());
            CHECK(save(path, good));
            CHECK_OP(rgba8(path).error, ==, 0);

            // A cancelled token.
            LightkilnCancel *cancel = lightkiln_cancel_new();
            lightkiln_cancel_request(cancel);
            CHECK_OP(rgba8(path, cancel).error, ==, LIGHTKILN_ERR_CANCELLED);
            lightkiln_cancel_free(cancel);
        }
        // With a mosaic: the error names what is not supported, and the size is still available.
        Dng how;
        how.mosaic = true;
        CHECK(save(path, make_dng(picture(300, 200, false, 16), how)));
        const Result mosaic = rgba8(path);
        CHECK_OP(mosaic.error, ==, LIGHTKILN_ERR_UNSUPPORTED_COMPRESSION);
        CHECK(mosaic.message == "JPEG XL mosaic DNG");
        const Result metadata = take(lightkiln_read_metadata(path.c_str()));
        CHECK_OP(metadata.error, ==, 0);
        CHECK_OP(metadata.width, ==, 300);
        std::remove(path.c_str());
    }

    void test_thumb()
    {
        SECTION("thumb");
        const std::string path = temp_path("lightkiln_jxl.dng");
        const Picture p = picture(300, 200, false, 16), small = picture(150, 100, false, 8);
        const Buffer bytes(small.rgb.begin(), small.rgb.end());
        Dng how;
        how.preview = encode(small);
        how.preview_width = small.width;
        how.preview_height = small.height;
        const auto thumb = [&] {
            CHECK(save(path, make_dng(p, how)));
            return take(lightkiln_extract_thumb(path.c_str()));
        };
        // JPEG XL only, and with a second small one, where the larger is taken.
        for (const bool another : {false, true})
        {
            how.small_preview = another;
            const Result got = thumb();
            CHECK_OP(got.error, ==, 0);
            CHECK_OP(got.format, ==, 0);
            CHECK_OP(got.width, ==, small.width);
            CHECK_OP(got.height, ==, small.height);
            CHECK_OP(got.channels, ==, 3);
            CHECK(got.pixels == bytes);
        }
        how.small_preview = true;
        // Damaged: use the other one, or report an error without one.
        std::fill(how.preview.begin() + 20, how.preview.end(), uint8_t(0x5a));
        const Result other = thumb();
        CHECK_OP(other.error, ==, 0);
        CHECK_OP(other.width, ==, 16);
        CHECK(other.pixels == small_rgb());
        how.small_preview = false;
        CHECK(thumb().error != 0);
        std::remove(path.c_str());
    }

    // Exif orientations 1 to 8 for normal and wide images with both kinds of preview: always
    // returned upright.
    void test_thumb_orientation()
    {
        SECTION("thumb orientation");
        const std::string path = temp_path("lightkiln_jxl.dng");
        const Picture small = picture(150, 100, false, 8);
        for (const bool wide : {false, true})
            for (const bool plain : {false, true})
                for (uint16_t turn = 1; turn <= 8; turn++)
                {
                    Dng how;
                    how.orientation = turn;
                    how.small_preview = plain;
                    if (!plain)
                        how.preview = encode(small);
                    how.preview_width = small.width;
                    how.preview_height = small.height;
                    CHECK(save(path, make_dng(picture(300, 200, wide, 16), how)));
                    const Buffer stored = plain ? small_rgb() : Buffer(small.rgb.begin(), small.rgb.end());
                    const int w = plain ? 16 : small.width, h = plain ? 12 : small.height;
                    CHECK_OP(take(lightkiln_read_metadata(path.c_str())).wide, ==, wide ? 1 : 0);
                    const Result got = take(lightkiln_extract_thumb(path.c_str()));
                    CHECK_OP(got.error, ==, 0);
                    CHECK_OP(got.format, ==, 0);
                    CHECK_OP(got.width, ==, turn > 4 ? h : w);
                    CHECK_OP(got.height, ==, turn > 4 ? w : h);
                    // (x, y) is the upright position.
                    bool same = got.pixels.size() == stored.size();
                    for (int y = 0; same && y < got.height; y++)
                        for (int x = 0; same && x < got.width; x++)
                        {
                            const int at[8][2] = {{x, y}, {w - 1 - x, y}, {w - 1 - x, h - 1 - y}, {x, h - 1 - y},
                                                  {y, x}, {y, h - 1 - x}, {w - 1 - y, h - 1 - x}, {w - 1 - y, x}};
                            const size_t from = static_cast<size_t>(at[turn - 1][1] * w + at[turn - 1][0]) * 3;
                            const size_t to = static_cast<size_t>(y * got.width + x) * 3;
                            same = std::equal(&stored[from], &stored[from] + 3, &got.pixels[to]);
                        }
                    CHECK(same);
                }
        std::remove(path.c_str());
    }

    // ---- Tools ----
    int write_samples(const std::string &folder)
    {
        bool ok = true;
        for (const bool floating : {false, true})
            for (const float distance : {0.0f, 1.0f})
            {
                Dng how;
                how.encoding.distance = distance;
                how.curves = {{0, 3, {0, 0.4, 0.6}}};
                how.preview = encode(picture(75, 50, false, 8));
                how.preview_width = 75;
                how.preview_height = 50;
                how.small_preview = true;
                ok = save(folder + (floating ? "/float_" : "/int_") + (distance > 0 ? "lossy.dng" : "lossless.dng"),
                          make_dng(picture(300, 200, floating, 16), how)) && ok;
            }
        return ok ? 0 : 1;
    }

    int dump(const std::string &from, const std::string &to)
    {
        FileBytes file;
        Layout layout;
        std::vector<float> rgb;
        if (!file.open(from.c_str()) || read_all(file, rgb, layout, 4) != Status::ok)
            return 1;
        Buffer bytes(rgb.size() * sizeof(float));
        std::memcpy(bytes.data(), rgb.data(), bytes.size());
        std::printf("%d %d\n", layout.width, layout.height);
        return save(to, bytes) ? 0 : 1;
    }

    // Four kinds of damage: a few bytes, a range set to one value, truncation, and changes only
    // near the header.
    int fuzz(const std::string &from, int runs, uint64_t seed)
    {
        Buffer source;
        if (!load(from, source) || source.size() < 100)
            return 1;
        const std::string path = temp_path(("lightkiln_jxl_fuzz_" + std::to_string(seed) + ".dng").c_str());
        Rng rng(seed);
        int opened = 0, refused = 0;
        double slowest = 0;
        for (int i = 0; i < runs; i++)
        {
            Buffer data = source;
            const uint32_t size = static_cast<uint32_t>(data.size()), kind = rng.below(4);
            if (kind == 2)
                data.resize(rng.below(size));
            else
                for (uint32_t n = 1 + rng.below(kind == 1 ? 2 : 12); n > 0; n--)
                {
                    const uint32_t from_end = rng.below(2) ? 0 : size - std::min(size, 4096u);
                    const uint32_t at = kind == 3 ? from_end + rng.below(std::min(size, 4096u)) : rng.below(size);
                    const uint32_t run = kind == 1 ? 1 + rng.below(2000) : 1;
                    const uint8_t value = static_cast<uint8_t>(rng.below(4) ? rng.below(256) : rng.below(2) * 255);
                    std::fill_n(data.begin() + static_cast<std::ptrdiff_t>(at), std::min(run, size - at), value);
                }
            if (!save(path, data))
                return 1;
            const auto start = std::chrono::steady_clock::now();
            const Result results[] = {rgba8(path), take(lightkiln_extract_thumb(path.c_str())), take(lightkiln_read_metadata(path.c_str()))};
            const double seconds = std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count();
            if (seconds > slowest)
            {
                slowest = seconds;
                if (seconds > 2)
                    save(path + ".slow", data);
            }
            (results[0].error == 0 ? opened : refused)++;
        }
        std::remove(path.c_str());
        std::printf("%d runs, %d opened, %d refused, slowest %.3f s\n", runs, opened, refused, slowest);
        return 0;
    }
} // namespace

int main(int argc, char **argv)
{
    const std::string mode = argc > 1 ? argv[1] : "";
    if (mode == "write" && argc > 2)
        return write_samples(argv[2]);
    if (mode == "dump" && argc > 3)
        return dump(argv[2], argv[3]);
    if (mode == "fuzz" && argc > 3)
        return fuzz(argv[2], std::atoi(argv[3]), argc > 4 ? std::strtoull(argv[4], nullptr, 10) : 1);
    test_lossless();
    test_lossy();
    test_refused();
    test_cancel();
    test_scan();
    test_bad_dng();
    test_same_as_plain();
    test_merge_decode();
    test_api_errors();
    test_thumb();
    test_thumb_orientation();
    return check_summary();
}
