// JPEG XL 压缩的 DNG 的测试：块都是这里用 libjxl 的编码器造的。带参数时当小工具用：
//   jxl_test dump <路径> <输出>          把主图按 float32（小端，行优先，RGB）倒出来
#include "check.h"
#include "jxl_decode.h"
#include "wide_dng.h"

#include <jxl/decode.h>
#include <jxl/encode.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <functional>
#include <limits>
#include <memory>
#include <string>
#include <vector>

using namespace e4pix::wide;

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

    bool save(const std::string &path, const Buffer &data)
    {
        e4pix::File f;
        return f.open(path.c_str(), e4pix::File::Mode::create) && f.write_at(0, data.data(), data.size());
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

    // ---------- 编码 ----------
    // 存的数：整数的是它自己，浮点的是半精度的位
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
        // 画面之外的重复最边上的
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

    // 平缓的底加上杂点；浮点的到 4 为止，再放几个特别的数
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
            p.at(5, 2, 2) = 0x0001; // 最小的正数
        return p;
    }

    struct Encoding
    {
        // 0：无损
        float distance = 0;
        bool container = false;
        // 码流里的方向标记
        JxlOrientation orientation = JXL_ORIENT_IDENTITY;
        // 1 是灰度，4 多一个透明通道
        int channels = 3;
        int frames = 1;
    };

    // 线性，原色比 sRGB 宽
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

    // 直接用 libjxl 解，不经过自己的那一层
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

    // ---------- 解一段 ----------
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
        // 方向只记在文件头里：码流里标了的也不转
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
        // 和原来的差不多，和转成 sRGB 的差得远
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
        // 大小不对、整数当浮点、浮点当整数
        CHECK(decode(encode(whole.crop(0, 0, 91, 70)), whole, ints) == Status::corrupt);
        CHECK(decode(encode(whole.crop(0, 0, 90, 69)), whole, ints) == Status::corrupt);
        CHECK(decode(encode(half), whole, ints) == Status::corrupt);
        CHECK(decode(good, half, reals) == Status::corrupt);
        // 灰度、带透明、几帧
        for (int channels : {1, 4})
        {
            Encoding how;
            how.channels = channels;
            CHECK(decode(encode(whole, how), whole, ints) == Status::corrupt);
        }
        Encoding moving;
        moving.frames = 2;
        CHECK(decode(encode(whole, moving), whole, ints) == Status::corrupt);
        // 不完整、不是 JPEG XL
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

    // 一个 IFD。数都用 LONG 存，有理数用 SRATIONAL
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
        // 接在 out 后面写；放不下的数在它的后面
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

    // 整张图上的一个 MapPolynomial
    struct Polynomial
    {
        uint32_t plane, planes;
        std::vector<double> coefficient;
        uint32_t row_pitch = 1;
    };

    // OpcodeList2：先放一条别的，再放这些多项式
    Buffer opcodes(const std::vector<Polynomial> &list, uint32_t width, uint32_t height)
    {
        Buffer d;
        put(d, list.size() + 1, 4, true);
        for (uint32_t v : {9u, 0x01030000u, 1u, 12u, 0u, 0u, 0u}) // GainMap，内容不看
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

    struct Dng
    {
        bool jxl = true;
        Encoding encoding;
        bool big = false;
        // 0：条带，每条 tile_height 行
        int tile_width = 128, tile_height = 96;
        std::vector<uint16_t> black, white, table;
        std::vector<Polynomial> curves;
        bool mosaic = false;
        // 上下左右各裁掉多少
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
        const uint32_t main_at = static_cast<uint32_t>(out.size());
        main.write(out);

        Ifd first(how.big);
        first.raw(271, 2, 6, {'E', '4', 'p', 'i', 'x', 0});
        first.raw(272, 2, 4, {'J', 'x', 'l', 0});
        first.shorts(274, {1});
        first.longs(330, {main_at});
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

    // ---------- 读 ----------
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

    // 存的数 → 线性值，照定义再写一遍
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
        cases[2].tile_width = 0; // 条带，最后一条矮一些
        cases[3].tile_width = 512;
        cases[3].tile_height = 256; // 只有一块，比画面大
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

        // 有损的：一块一块分开解出来的，和直接解一样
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

        // 浮点的里面有负数、无穷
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
        // 多项式：次数太高、只管隔行的
        Dng how;
        how.curves = {{0, 3, std::vector<double>(10, 0.1)}};
        CHECK(read_dng(whole, how, got) == Status::corrupt);
        how.curves = {{0, 3, {0, 1}, 2}};
        CHECK(read_dng(whole, how, got) == Status::unsupported);
        how.curves = {{0, 3, {0, std::numeric_limits<double>::infinity()}}};
        CHECK(read_dng(whole, how, got) == Status::corrupt);
        how.curves = {{3, 1, {0, 1}}};
        CHECK(read_dng(whole, how, got) == Status::corrupt);
        // 不是 JPEG XL 的整数、还有马赛克的，不归这里管
        how = Dng();
        how.jxl = false;
        CHECK(read_dng(whole, how, got) == Status::not_wide);
        how = Dng();
        how.mosaic = true;
        CHECK(read_dng(whole, how, got) == Status::not_wide);

        // 一块坏了、少了一截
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

        // 中途取消
        file.data = make_dng(whole, Dng());
        std::atomic<int> asked{0};
        CHECK(read_all(file, got, layout, 2, [&] { return asked.fetch_add(1) > 4; }) == Status::cancelled);
    }

    // ---------- 小工具 ----------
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
} // namespace

int main(int argc, char **argv)
{
    const std::string mode = argc > 1 ? argv[1] : "";
    if (mode == "dump" && argc > 3)
        return dump(argv[2], argv[3]);
    test_lossless();
    test_lossy();
    test_refused();
    test_cancel();
    test_scan();
    test_bad_dng();
    return check_summary();
}
