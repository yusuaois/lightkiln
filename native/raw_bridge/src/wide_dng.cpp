#include "wide_dng.h"

#include "jxl_decode.h"
#include "libdeflate.h"
#include "threads.h"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <limits>
#include <memory>
#include <new>

namespace lightkiln
{
    namespace wide
    {
        namespace
        {
            // Mantissa bits kept in half floats (10 = all).
            constexpr int kMantissaBits = 10;
            constexpr int kDeflateLevel = 6;
            // Writer: largest side of the image and of the preview.
            constexpr int kMaxSide = 1 << 20, kMaxPreviewSide = 8192;

            // Reader: files that exceed these limits count as corrupt.
            constexpr size_t kMaxIfds = 64, kMaxEntries = 4096, kMaxSubIfds = 16, kMaxBlocks = size_t(1) << 20;
            // Largest decoded size of a block in bytes.
            constexpr uint64_t kMaxBlockBytes = uint64_t(1) << 30;
            // Largest number of bytes that deflate can compress into one.
            constexpr uint64_t kMaxDeflateRatio = 1032;
            // JPEG XL has no such ratio: limit for the whole decoded image in bytes.
            constexpr uint64_t kMaxJxlBytes = uint64_t(1) << 31;
            // Limits for OpcodeList2: entries read, polynomials accepted and their degree.
            constexpr uint32_t kMaxOpcodes = 1024, kMaxCurves = 16, kMaxDegree = 8;

            constexpr int kCompressionNone = 1, kCompressionDeflate = 8, kCompressionDeflateOld = 32946, kCompressionJxl = 52546;
            constexpr int kPredictorNone = 1, kPredictorFloat = 3, kPredictorFloatX2 = 34894, kPredictorFloatX4 = 34895;
            constexpr int kLinearRaw = 34892, kFormatFloat = 3;

            // ---- Half floats ----
            inline uint32_t bits_of(float f)
            {
                uint32_t x;
                std::memcpy(&x, &f, sizeof x);
                return x;
            }
            inline float float_of(uint32_t x)
            {
                float f;
                std::memcpy(&f, &x, sizeof f);
                return f;
            }

            inline uint16_t half_of(float f)
            {
                if (!(f > 0))
                    return 0;
                const uint32_t x = bits_of(f);
                uint32_t h;
                // Everything that would round to infinity becomes the largest finite number.
                if (x >= 0x477FF000u)
                    h = 0x7BFF;
                else if (x >= 0x38800000u)
                {
                    h = (((x >> 23) - 112) << 10) | ((x >> 13) & 0x3FF);
                    const uint32_t rest = x & 0x1FFF;
                    if (rest > 0x1000 || (rest == 0x1000 && (h & 1)))
                        h++;
                }
                else if (x >= 0x33000000u)
                {
                    // Below the smallest normal number: value = h × 2⁻²⁴.
                    const uint32_t mantissa = (x & 0x7FFFFF) | 0x800000;
                    const uint32_t shift = 126 - (x >> 23);
                    const uint32_t rest = mantissa & ((1u << shift) - 1), middle = 1u << (shift - 1);
                    h = mantissa >> shift;
                    if (rest > middle || (rest == middle && (h & 1)))
                        h++;
                }
                else
                    h = 0;
                // With fewer mantissa bits, round to those kept.
                constexpr uint32_t kStep = 1u << (10 - kMantissaBits), kMask = ~(kStep - 1);
                if (kStep > 1)
                    h = std::min((h + kStep / 2) & kMask, 0x7BFFu & kMask);
                return static_cast<uint16_t>(h);
            }

            inline uint32_t half_bits(uint16_t h)
            {
                const uint32_t sign = (h & 0x8000u) << 16;
                uint32_t exponent = (h >> 10) & 31, mantissa = h & 0x3FF;
                if (exponent == 0)
                {
                    if (mantissa == 0)
                        return sign;
                    uint32_t shifts = 0;
                    while (!(mantissa & 0x400))
                    {
                        mantissa <<= 1;
                        shifts++;
                    }
                    return sign | ((113 - shifts) << 23) | ((mantissa & 0x3FF) << 13);
                }
                if (exponent == 31)
                    return sign | 0x7F800000u | (mantissa << 13);
                return sign | ((exponent + 112) << 23) | (mantissa << 13);
            }

            // Values of all 65536 half floats.
            const float *half_table()
            {
                static const std::vector<float> table = [] {
                    std::vector<float> t(65536);
                    for (uint32_t h = 0; h < 65536; h++)
                        t[h] = float_of(half_bits(static_cast<uint16_t>(h)));
                    return t;
                }();
                return table.data();
            }

            // 24-bit float: 1 sign bit, 7 exponent bits (bias 63), 16 mantissa bits.
            inline float float24(uint32_t v)
            {
                const uint32_t sign = (v & 0x800000u) << 8;
                uint32_t exponent = (v >> 16) & 0x7F, mantissa = v & 0xFFFF;
                if (exponent == 0)
                {
                    if (mantissa == 0)
                        return float_of(sign);
                    uint32_t shifts = 0;
                    while (!(mantissa & 0x10000))
                    {
                        mantissa <<= 1;
                        shifts++;
                    }
                    return float_of(sign | ((65 - shifts) << 23) | ((mantissa & 0xFFFF) << 7));
                }
                if (exponent == 127)
                    return float_of(sign | 0x7F800000u | (mantissa << 7));
                return float_of(sign | ((exponent + 64) << 23) | (mantissa << 7));
            }

            // ---- Writing TIFF directories (little-endian) ----
            inline void put16(std::vector<uint8_t> &out, uint32_t v)
            {
                out.push_back(static_cast<uint8_t>(v & 0xFF));
                out.push_back(static_cast<uint8_t>((v >> 8) & 0xFF));
            }
            inline void put32(std::vector<uint8_t> &out, uint32_t v)
            {
                put16(out, v & 0xFFFF);
                put16(out, v >> 16);
            }

            uint32_t gcd(uint32_t a, uint32_t b)
            {
                while (b)
                {
                    const uint32_t r = a % b;
                    a = b;
                    b = r;
                }
                return a ? a : 1;
            }

            // Decimal number → fraction. digits > 0 first rounds to that many significant digits
            // and writes 1/n as such, for capture data. 0 is as exact as possible.
            void rational(double v, bool is_signed, int digits, uint32_t &numerator, uint32_t &denominator)
            {
                if (!std::isfinite(v) || (!is_signed && v < 0))
                    v = 0;
                double a = std::fabs(v);
                const double limit = is_signed ? 2e9 : 4e9;
                double n = 0, d = 1;
                if (a > limit)
                    a = limit;
                if (digits > 0 && a > 0)
                {
                    const double unit = std::pow(10.0, digits - 1 - static_cast<int>(std::floor(std::log10(a))));
                    if (std::isfinite(unit) && unit > 0 && std::isfinite(a * unit))
                        a = std::round(a * unit) / unit;
                }
                const double inverse = a > 0 && a < 1 ? std::round(1 / a) : 0;
                if (digits > 0 && inverse >= 2 && inverse <= limit && std::fabs(1 / inverse - a) <= 1e-6 * a)
                {
                    n = 1;
                    d = inverse;
                }
                else
                {
                    // Decimal denominators: stop when exact enough.
                    for (;;)
                    {
                        n = std::round(a * d);
                        if (std::fabs(a * d - n) <= 1e-9 * a * d || d >= 1e9 || a * d * 10 > limit)
                            break;
                        d *= 10;
                    }
                }
                const uint32_t top = static_cast<uint32_t>(n), bottom = static_cast<uint32_t>(d), g = gcd(top, bottom);
                numerator = top / g;
                denominator = bottom / g;
                if (v < 0)
                    numerator = static_cast<uint32_t>(-static_cast<int32_t>(numerator));
            }

            class Ifd
            {
              public:
                void add(uint16_t tag, uint16_t type, uint32_t count, std::vector<uint8_t> data)
                {
                    entries_.push_back(Entry{tag, type, count, std::move(data)});
                }
                void bytes(uint16_t tag, uint16_t type, const void *data, size_t count)
                {
                    const uint8_t *p = static_cast<const uint8_t *>(data);
                    add(tag, type, static_cast<uint32_t>(count), std::vector<uint8_t>(p, p + count));
                }
                void ascii(uint16_t tag, const std::string &text) { bytes(tag, 2, text.c_str(), text.size() + 1); }
                void shorts(uint16_t tag, std::initializer_list<uint16_t> values)
                {
                    std::vector<uint8_t> data;
                    for (uint16_t v : values)
                        put16(data, v);
                    add(tag, 3, static_cast<uint32_t>(values.size()), std::move(data));
                }
                void longs(uint16_t tag, const uint32_t *values, size_t count)
                {
                    std::vector<uint8_t> data;
                    data.reserve(count * 4);
                    for (size_t i = 0; i < count; i++)
                        put32(data, values[i]);
                    add(tag, 4, static_cast<uint32_t>(count), std::move(data));
                }
                void one_long(uint16_t tag, uint32_t value) { longs(tag, &value, 1); }
                void rationals(uint16_t tag, const double *values, size_t count, bool is_signed, int digits)
                {
                    std::vector<uint8_t> data;
                    for (size_t i = 0; i < count; i++)
                    {
                        uint32_t n, d;
                        rational(values[i], is_signed, digits, n, d);
                        put32(data, n);
                        put32(data, d);
                    }
                    add(tag, is_signed ? 10 : 5, static_cast<uint32_t>(count), std::move(data));
                }

                // Size in bytes (even) of the directory including values that do not fit into its
                // entries.
                size_t size() const
                {
                    size_t n = 2 + 12 * entries_.size() + 4;
                    for (const Entry &e : entries_)
                        if (e.data.size() > 4)
                            n += e.data.size() + (e.data.size() & 1);
                    return n;
                }

                // Appends to out.
                void write(std::vector<uint8_t> &out) const
                {
                    std::vector<const Entry *> sorted;
                    for (const Entry &e : entries_)
                        sorted.push_back(&e);
                    std::sort(sorted.begin(), sorted.end(), [](const Entry *a, const Entry *b) { return a->tag < b->tag; });
                    size_t extra = out.size() + 2 + 12 * sorted.size() + 4;
                    put16(out, static_cast<uint32_t>(sorted.size()));
                    for (const Entry *e : sorted)
                    {
                        put16(out, e->tag);
                        put16(out, e->type);
                        put32(out, e->count);
                        if (e->data.size() <= 4)
                        {
                            for (size_t i = 0; i < 4; i++)
                                out.push_back(i < e->data.size() ? e->data[i] : uint8_t(0));
                        }
                        else
                        {
                            put32(out, static_cast<uint32_t>(extra));
                            extra += e->data.size() + (e->data.size() & 1);
                        }
                    }
                    put32(out, 0);
                    for (const Entry *e : sorted)
                        if (e->data.size() > 4)
                        {
                            out.insert(out.end(), e->data.begin(), e->data.end());
                            if (e->data.size() & 1)
                                out.push_back(0);
                        }
                }

              private:
                struct Entry
                {
                    uint16_t tag, type;
                    uint32_t count;
                    std::vector<uint8_t> data;
                };
                std::vector<Entry> entries_;
            };

            // A compressed row of tiles.
            struct Encoded
            {
                // All tiles one after another, each padded to an even number of bytes.
                std::vector<uint8_t> data;
                std::vector<uint32_t> sizes;
            };
        } // namespace

        uint16_t to_half(float value) { return half_of(value); }
        float from_half(uint16_t half) { return half_table()[half]; }

        // ---- Writer ----
        struct Writer::Impl
        {
            File file;
            std::string path;
            Meta meta;
            int across = 0, down = 0;
            // Size of the header (directories) and position of the preview.
            size_t head_size = 0;
            uint32_t preview_at = 0;
            // Position of the next tile, and first image row of the next row of tiles.
            uint64_t at = 0;
            int next_row = 0;
            bool failed = false;
            std::vector<uint32_t> offsets, counts;

            // Header: 8 bytes, IFD0 (preview and tags for the whole file), Exif directory,
            // directory of the main image.
            std::vector<uint8_t> head() const
            {
                const Meta &k = meta;
                const uint32_t preview_bytes = static_cast<uint32_t>(k.preview_width) * static_cast<uint32_t>(k.preview_height) * 3;
                const size_t blocks = static_cast<size_t>(across) * static_cast<size_t>(down);
                std::vector<uint32_t> zeros;
                if (offsets.size() != blocks)
                    zeros.assign(blocks, 0);
                const uint32_t *block_offsets = offsets.size() == blocks ? offsets.data() : zeros.data();
                const uint32_t *block_counts = offsets.size() == blocks ? counts.data() : zeros.data();
                std::string unique = k.make;
                if (!k.model.empty())
                    unique += (unique.empty() ? "" : " ") + k.model;
                if (unique.empty())
                    unique = "Lightkiln";
                const uint8_t version[4] = {1, 4, 0, 0};

                Ifd first, exif, image;
                auto build = [&](uint32_t exif_at, uint32_t main_at) {
                    first = Ifd();
                    first.one_long(254, 1);
                    first.one_long(256, static_cast<uint32_t>(k.preview_width));
                    first.one_long(257, static_cast<uint32_t>(k.preview_height));
                    first.shorts(258, {8, 8, 8});
                    first.shorts(259, {1});
                    first.shorts(262, {2});
                    if (!k.make.empty())
                        first.ascii(271, k.make);
                    if (!k.model.empty())
                        first.ascii(272, k.model);
                    first.one_long(273, preview_at);
                    first.shorts(274, {static_cast<uint16_t>(k.orientation)});
                    first.shorts(277, {3});
                    first.one_long(278, static_cast<uint32_t>(k.preview_height));
                    first.one_long(279, preview_bytes);
                    first.shorts(284, {1});
                    if (!k.software.empty())
                        first.ascii(305, k.software);
                    if (!k.date_time.empty())
                        first.ascii(306, k.date_time);
                    first.one_long(330, main_at);
                    first.one_long(34665, exif_at);
                    first.bytes(50706, 1, version, 4);
                    first.bytes(50707, 1, version, 4);
                    first.ascii(50708, unique);
                    first.rationals(50721, k.color_matrix, 9, true, 0);
                    first.rationals(50728, k.neutral, 3, false, 0);
                    first.rationals(50730, &k.baseline_exposure, 1, true, 0);
                    // D65
                    first.shorts(50778, {21});
                };
                if (k.exposure_time > 0)
                    exif.rationals(33434, &k.exposure_time, 1, false, 7);
                if (k.f_number > 0)
                    exif.rationals(33437, &k.f_number, 1, false, 7);
                if (k.iso > 0)
                {
                    exif.shorts(34855, {static_cast<uint16_t>(std::min<uint32_t>(k.iso, 65535))});
                    if (k.iso > 65535)
                    {
                        // Beyond 16 bits: SensitivityType = 3 (ISO speed), with the number in
                        // ISOSpeed.
                        exif.shorts(34864, {3});
                        exif.one_long(34867, k.iso);
                    }
                }
                exif.bytes(36864, 7, "0231", 4);
                if (!k.date_time.empty())
                    exif.ascii(36867, k.date_time);
                if (k.focal_length > 0)
                    exif.rationals(37386, &k.focal_length, 1, false, 7);
                if (!k.lens.empty())
                    exif.ascii(42036, k.lens);

                image.one_long(254, 0);
                image.one_long(256, static_cast<uint32_t>(k.width));
                image.one_long(257, static_cast<uint32_t>(k.height));
                image.shorts(258, {16, 16, 16});
                image.shorts(259, {static_cast<uint16_t>(kCompressionDeflate)});
                image.shorts(262, {static_cast<uint16_t>(kLinearRaw)});
                image.shorts(277, {3});
                image.shorts(284, {1});
                image.shorts(317, {static_cast<uint16_t>(kPredictorFloat)});
                image.one_long(322, kTile);
                image.one_long(323, kTile);
                image.longs(324, block_offsets, blocks);
                image.longs(325, block_counts, blocks);
                image.shorts(339, {kFormatFloat, kFormatFloat, kFormatFloat});

                build(0, 0);
                const size_t exif_at = 8 + first.size(), main_at = exif_at + exif.size();
                build(static_cast<uint32_t>(exif_at), static_cast<uint32_t>(main_at));
                std::vector<uint8_t> out;
                out.reserve(main_at + image.size());
                out.push_back('I');
                out.push_back('I');
                put16(out, 42);
                put32(out, 8);
                first.write(out);
                exif.write(out);
                image.write(out);
                return out;
            }
        };

        Writer::Writer() : impl_(new Impl) {}

        Writer::~Writer()
        {
            abandon();
            delete impl_;
        }

        Status Writer::open(const char *utf8_path, const Meta &meta)
        {
            Impl &m = *impl_;
            if (m.file.is_open() || !utf8_path || !*utf8_path)
                return Status::bad_argument;
            bool sane = meta.width >= 1 && meta.height >= 1 && meta.width <= kMaxSide && meta.height <= kMaxSide &&
                        meta.scale > 0 && std::isfinite(meta.scale) && std::isfinite(meta.baseline_exposure) &&
                        meta.orientation >= 1 && meta.orientation <= 8 && meta.preview && meta.preview_width >= 1 &&
                        meta.preview_height >= 1 && meta.preview_width <= kMaxPreviewSide && meta.preview_height <= kMaxPreviewSide;
            for (double v : meta.color_matrix)
                sane = sane && std::isfinite(v);
            for (double v : meta.neutral)
                sane = sane && v > 0 && std::isfinite(v);
            const uint64_t blocks = (static_cast<uint64_t>(meta.width) + kTile - 1) / kTile *
                                    ((static_cast<uint64_t>(meta.height) + kTile - 1) / kTile);
            if (!sane || blocks > kMaxBlocks)
                return Status::bad_argument;
            try
            {
                m.path = utf8_path;
                m.meta = meta;
                m.across = (meta.width + kTile - 1) / kTile;
                m.down = (meta.height + kTile - 1) / kTile;
                m.offsets.clear();
                m.counts.clear();
                m.offsets.reserve(static_cast<size_t>(blocks));
                m.counts.reserve(static_cast<size_t>(blocks));
                m.failed = false;
                m.next_row = 0;
                m.head_size = m.head().size();
                m.preview_at = static_cast<uint32_t>(m.head_size);
                const std::vector<uint8_t> head = m.head();
                const size_t preview_bytes = static_cast<size_t>(meta.preview_width) * static_cast<size_t>(meta.preview_height) * 3;
                if (!m.file.open(utf8_path, File::Mode::create))
                    return Status::io_failed;
                const bool ok = m.file.write_at(0, head.data(), head.size()) &&
                                m.file.write_at(m.preview_at, meta.preview, preview_bytes);
                m.meta.preview = nullptr;
                m.at = m.preview_at + preview_bytes + (preview_bytes & 1);
                if (!ok)
                {
                    abandon();
                    return Status::io_failed;
                }
            }
            catch (const std::bad_alloc &)
            {
                abandon();
                return Status::out_of_memory;
            }
            return Status::ok;
        }

        void *Writer::encode(int y0, int y1, const float *rgb) const
        {
            const Impl &m = *impl_;
            const int width = m.meta.width, height = m.meta.height;
            if (!m.file.is_open() || !rgb || y0 < 0 || y0 % kTile != 0 || y0 >= height || y1 != std::min(y0 + kTile, height))
                return nullptr;
            libdeflate_compressor *compressor = nullptr;
            Encoded *encoded = nullptr;
            try
            {
                encoded = new Encoded;
                compressor = libdeflate_alloc_compressor(kDeflateLevel);
                if (!compressor)
                    throw std::bad_alloc();
                // A row has the high bytes of all samples first and then the low bytes. The third
                // byte before is then subtracted from each byte.
                const size_t samples = static_cast<size_t>(kTile) * 3, row_bytes = samples * 2, plain_size = row_bytes * kTile;
                std::vector<uint8_t> plain(plain_size), packed(libdeflate_zlib_compress_bound(compressor, plain_size));
                const float scale = m.meta.scale;
                for (int tx = 0; tx < m.across; tx++)
                {
                    for (int r = 0; r < kTile; r++)
                    {
                        // Fill beyond the image with the values at its edge.
                        const int y = std::min(y0 + r, y1 - 1);
                        const float *row = rgb + static_cast<size_t>(y - y0) * static_cast<size_t>(width) * 3;
                        uint8_t *high = plain.data() + static_cast<size_t>(r) * row_bytes, *low = high + samples;
                        for (int k = 0; k < kTile; k++)
                        {
                            const float *p = row + static_cast<size_t>(std::min(tx * kTile + k, width - 1)) * 3;
                            for (size_t c = 0; c < 3; c++)
                            {
                                const uint16_t h = half_of(p[c] * scale);
                                high[static_cast<size_t>(k) * 3 + c] = static_cast<uint8_t>(h >> 8);
                                low[static_cast<size_t>(k) * 3 + c] = static_cast<uint8_t>(h & 0xFF);
                            }
                        }
                        for (size_t i = row_bytes - 1; i >= 3; i--)
                            high[i] = static_cast<uint8_t>(high[i] - high[i - 3]);
                    }
                    const size_t n = libdeflate_zlib_compress(compressor, plain.data(), plain_size, packed.data(), packed.size());
                    if (n == 0)
                        throw std::bad_alloc();
                    encoded->sizes.push_back(static_cast<uint32_t>(n));
                    encoded->data.insert(encoded->data.end(), packed.begin(), packed.begin() + static_cast<std::ptrdiff_t>(n));
                    if (n & 1)
                        encoded->data.push_back(0);
                }
            }
            catch (const std::bad_alloc &)
            {
                delete encoded;
                encoded = nullptr;
            }
            if (compressor)
                libdeflate_free_compressor(compressor);
            return encoded;
        }

        bool Writer::commit(int y0, int y1, void *encoded)
        {
            const std::unique_ptr<Encoded> e(static_cast<Encoded *>(encoded));
            Impl &m = *impl_;
            const bool expected = e && !m.failed && m.file.is_open() && y0 == m.next_row &&
                                  y1 == std::min(y0 + kTile, m.meta.height) && e->sizes.size() == static_cast<size_t>(m.across);
            // Positions have 32 bits, so the file is limited to 4 GB.
            if (!expected || m.at + e->data.size() > 0xFFFFFFFFull || !m.file.write_at(m.at, e->data.data(), e->data.size()))
            {
                m.failed = true;
                return false;
            }
            for (uint32_t size : e->sizes)
            {
                m.offsets.push_back(static_cast<uint32_t>(m.at));
                m.counts.push_back(size);
                m.at += size + (size & 1);
            }
            m.next_row = y1;
            return true;
        }

        void Writer::discard(void *encoded) const { delete static_cast<Encoded *>(encoded); }

        Status Writer::finish()
        {
            Impl &m = *impl_;
            if (!m.file.is_open())
                return Status::bad_argument;
            Status status = m.failed || m.next_row != m.meta.height ? Status::io_failed : Status::ok;
            if (status == Status::ok)
            {
                try
                {
                    const std::vector<uint8_t> head = m.head();
                    if (head.size() != m.head_size || !m.file.write_at(0, head.data(), head.size()) || !m.file.sync())
                        status = Status::io_failed;
                }
                catch (const std::bad_alloc &)
                {
                    status = Status::out_of_memory;
                }
            }
            if (status != Status::ok)
                abandon();
            m.file.close();
            return status;
        }

        void Writer::abandon()
        {
            Impl &m = *impl_;
            if (!m.file.is_open())
                return;
            m.file.close();
            File::remove(m.path.c_str());
        }

        // ---- Reader ----
        bool FileBytes::open(const char *utf8_path)
        {
            if (!file_.open(utf8_path, File::Mode::read))
                return false;
            size_ = file_.size();
            return true;
        }

        namespace
        {
            // Reads numbers from a file in its byte order. Fails beyond the end of the file.
            struct Tiff
            {
                const Bytes &file;
                uint64_t size = 0;
                bool big = false;
                // A read inside the file has failed.
                mutable bool io_failed = false;

                bool get(uint64_t at, void *dst, size_t count) const
                {
                    if (count > size || at > size - count)
                        return false;
                    if (!file.read(at, dst, count))
                    {
                        io_failed = true;
                        return false;
                    }
                    return true;
                }
                uint32_t u16(const uint8_t *p) const
                {
                    return big ? (static_cast<uint32_t>(p[0]) << 8) | p[1] : (static_cast<uint32_t>(p[1]) << 8) | p[0];
                }
                uint32_t u32(const uint8_t *p) const { return big ? (u16(p) << 16) | u16(p + 2) : (u16(p + 2) << 16) | u16(p); }
            };

            struct Entry
            {
                uint32_t tag = 0, type = 0, count = 0;
                uint8_t value[4] = {};
            };

            // Numbers of an entry in any numeric type, at most limit.
            bool numbers(const Tiff &t, const Entry &e, size_t limit, std::vector<double> &out)
            {
                static const uint8_t kSize[14] = {0, 1, 0, 2, 4, 8, 1, 0, 2, 4, 8, 4, 8, 4};
                out.clear();
                if (e.type >= 14 || kSize[e.type] == 0 || e.count == 0 || e.count > limit)
                    return false;
                const size_t unit = kSize[e.type], total = unit * e.count;
                const uint64_t at = t.u32(e.value);
                if (total > 4 && (total > t.size || at > t.size - total))
                    return false;
                std::vector<uint8_t> data(total);
                if (total <= 4)
                    std::memcpy(data.data(), e.value, total);
                else if (!t.get(at, data.data(), total))
                    return false;
                out.reserve(e.count);
                for (size_t i = 0; i < e.count; i++)
                {
                    const uint8_t *p = data.data() + i * unit;
                    double v = 0;
                    switch (e.type)
                    {
                    case 1:
                        v = p[0];
                        break;
                    case 6:
                        v = static_cast<int8_t>(p[0]);
                        break;
                    case 3:
                        v = t.u16(p);
                        break;
                    case 8:
                        v = static_cast<int16_t>(t.u16(p));
                        break;
                    case 4:
                    case 13:
                        v = t.u32(p);
                        break;
                    case 9:
                        v = static_cast<int32_t>(t.u32(p));
                        break;
                    case 5:
                        v = t.u32(p + 4) ? static_cast<double>(t.u32(p)) / t.u32(p + 4) : 0.0;
                        break;
                    case 10:
                        v = t.u32(p + 4) ? static_cast<double>(static_cast<int32_t>(t.u32(p))) / static_cast<int32_t>(t.u32(p + 4)) : 0.0;
                        break;
                    case 11:
                        v = float_of(t.u32(p));
                        break;
                    default:
                    {
                        const uint64_t hi = t.big ? t.u32(p) : t.u32(p + 4), lo = t.big ? t.u32(p + 4) : t.u32(p);
                        const uint64_t bits = (hi << 32) | lo;
                        std::memcpy(&v, &bits, sizeof v);
                    }
                    }
                    out.push_back(v);
                }
                return true;
            }

            // The tags of a directory that matter here.
            struct Image
            {
                double subfile = 0, width = 0, height = 0, compression = 1, photometric = -1, samples = 1, planar = 1,
                       predictor = 1, rows_per_strip = -1, tile_width = 0, tile_height = 0;
                std::vector<double> bits, format, strip_offsets, strip_counts, tile_offsets, tile_counts, table, black, white, children;
                // Position and size in bytes of OpcodeList2.
                uint64_t opcodes = 0, opcode_bytes = 0;

                bool is_float() const
                {
                    return !format.empty() && std::all_of(format.begin(), format.end(), [](double f) { return f == kFormatFloat; });
                }
                // Integer images are accepted only with JPEG XL.
                bool is_main() const
                {
                    return photometric == kLinearRaw && subfile == 0 && (is_float() || compression == kCompressionJxl);
                }
            };

            inline bool whole(double v, double low, double high) { return v >= low && v <= high && v == std::floor(v); }

            // Reads a directory. next gets the position of the following one.
            bool read_ifd(const Tiff &t, uint64_t at, Image &image, uint32_t &next)
            {
                uint8_t count_bytes[2];
                if (!t.get(at, count_bytes, 2))
                    return false;
                const size_t count = t.u16(count_bytes);
                if (count == 0 || count > kMaxEntries)
                    return false;
                std::vector<uint8_t> raw(count * 12 + 4);
                if (!t.get(at + 2, raw.data(), raw.size()))
                    return false;
                next = t.u32(raw.data() + count * 12);
                std::vector<double> one;
                for (size_t i = 0; i < count; i++)
                {
                    const uint8_t *p = raw.data() + i * 12;
                    Entry e;
                    e.tag = t.u16(p);
                    e.type = t.u16(p + 2);
                    e.count = t.u32(p + 4);
                    std::memcpy(e.value, p + 8, 4);
                    double *single = nullptr;
                    std::vector<double> *many = nullptr;
                    size_t limit = kMaxBlocks;
                    switch (e.tag)
                    {
                    case 254:
                        single = &image.subfile;
                        break;
                    case 256:
                        single = &image.width;
                        break;
                    case 257:
                        single = &image.height;
                        break;
                    case 258:
                        many = &image.bits;
                        limit = 8;
                        break;
                    case 259:
                        single = &image.compression;
                        break;
                    case 262:
                        single = &image.photometric;
                        break;
                    case 273:
                        many = &image.strip_offsets;
                        break;
                    case 277:
                        single = &image.samples;
                        break;
                    case 278:
                        single = &image.rows_per_strip;
                        break;
                    case 279:
                        many = &image.strip_counts;
                        break;
                    case 284:
                        single = &image.planar;
                        break;
                    case 317:
                        single = &image.predictor;
                        break;
                    case 322:
                        single = &image.tile_width;
                        break;
                    case 323:
                        single = &image.tile_height;
                        break;
                    case 324:
                        many = &image.tile_offsets;
                        break;
                    case 325:
                        many = &image.tile_counts;
                        break;
                    case 330:
                        many = &image.children;
                        limit = kMaxSubIfds;
                        break;
                    case 339:
                        many = &image.format;
                        limit = 8;
                        break;
                    case 50712:
                        many = &image.table;
                        limit = 65536;
                        break;
                    case 51009:
                        image.opcodes = t.u32(e.value);
                        image.opcode_bytes = e.count;
                        continue;
                    case 50714:
                        many = &image.black;
                        limit = 64;
                        break;
                    case 50717:
                        many = &image.white;
                        limit = 8;
                        break;
                    default:
                        continue;
                    }
                    if (many)
                    {
                        if (!numbers(t, e, limit, *many))
                            return false;
                    }
                    else
                    {
                        if (!numbers(t, e, 1, one))
                            return false;
                        *single = one[0];
                    }
                }
                return true;
            }

            // Reads OpcodeList2, which is big-endian: a count, then for every entry its id,
            // version, flags, size of the parameters and parameters. Accepts MapPolynomial and
            // skips others.
            Status read_curves(const Tiff &t, const Image &image, std::vector<Curve> &curves)
            {
                constexpr uint32_t kMapPolynomial = 8;
                // Has only a count, so it is empty.
                if (image.opcode_bytes <= 4)
                    return Status::ok;
                if (image.opcode_bytes > t.size || image.opcodes > t.size - image.opcode_bytes)
                    return Status::corrupt;
                const Tiff list{t.file, t.size, true};
                uint64_t at = image.opcodes, left = image.opcode_bytes;
                const auto take = [&](uint8_t *dst, uint32_t count) {
                    if (count > left || !list.get(at, dst, count))
                        return false;
                    at += count;
                    left -= count;
                    return true;
                };
                const auto broken = [&list] { return list.io_failed ? Status::io_failed : Status::corrupt; };
                uint8_t head[16];
                if (!take(head, 4) || list.u32(head) > kMaxOpcodes)
                    return broken();
                for (uint32_t todo = list.u32(head); todo > 0; todo--)
                {
                    if (!take(head, 16))
                        return broken();
                    const uint32_t bytes = list.u32(head + 12);
                    if (bytes > left)
                        return broken();
                    if (list.u32(head) != kMapPolynomial)
                    {
                        at += bytes;
                        left -= bytes;
                        continue;
                    }
                    // Top, left, bottom, right, first channel, number of channels, row pitch,
                    // column pitch, degree, then the coefficients.
                    uint8_t area[36], factors[8 * (kMaxDegree + 1)];
                    if (!take(area, sizeof area))
                        return broken();
                    const uint32_t first = list.u32(area + 16), planes = list.u32(area + 20), degree = list.u32(area + 32);
                    if (degree > kMaxDegree || bytes != sizeof area + 8 * (degree + 1) || first > 2 || planes < 1 ||
                        curves.size() >= kMaxCurves || !take(factors, 8 * (degree + 1)))
                        return broken();
                    // Accept only those for the whole image.
                    if (list.u32(area) != 0 || list.u32(area + 4) != 0 || list.u32(area + 8) < image.height ||
                        list.u32(area + 12) < image.width || list.u32(area + 24) != 1 || list.u32(area + 28) != 1)
                        return Status::unsupported;
                    Curve curve;
                    curve.first = static_cast<int>(first);
                    curve.end = static_cast<int>(first + std::min(planes, 3 - first));
                    curve.degree = static_cast<int>(degree);
                    for (uint32_t k = 0; k <= degree; k++)
                    {
                        const uint8_t *p = factors + 8 * k;
                        const uint64_t bits = (static_cast<uint64_t>(list.u32(p)) << 32) | list.u32(p + 4);
                        std::memcpy(&curve.coefficient[k], &bits, sizeof bits);
                        if (!std::isfinite(curve.coefficient[k]))
                            return Status::corrupt;
                    }
                    curves.push_back(curve);
                }
                return Status::ok;
            }

            // Numbers of a directory → Layout. Checks every one of them.
            Status to_layout(const Tiff &t, const Image &image, Layout &layout)
            {
                layout = Layout();
                layout.big_endian = t.big;
                layout.compression = whole(image.compression, 0, 65535) ? static_cast<int>(image.compression) : 0;
                if (!whole(image.width, 1, kMaxSide) || !whole(image.height, 1, kMaxSide))
                    return Status::corrupt;
                layout.width = static_cast<int>(image.width);
                layout.height = static_cast<int>(image.height);
                layout.floating = image.is_float();
                if (image.samples != 3 || image.planar != 1 || image.bits.size() != 3 ||
                    (layout.floating ? image.format.size() != 3
                                     : std::any_of(image.format.begin(), image.format.end(), [](double f) { return f != 1; })))
                    return Status::unsupported;
                if (image.bits[1] != image.bits[0] || image.bits[2] != image.bits[0] ||
                    (layout.floating ? image.bits[0] != 16 && image.bits[0] != 24 && image.bits[0] != 32 : !whole(image.bits[0], 8, 16)))
                    return Status::unsupported;
                layout.bits = static_cast<int>(image.bits[0]);
                if (layout.compression == kCompressionDeflateOld)
                    layout.compression = kCompressionDeflate;
                const bool jxl = layout.compression == kCompressionJxl;
                if (layout.compression != kCompressionNone && layout.compression != kCompressionDeflate && !jxl)
                    return Status::unsupported;
                if (image.predictor != kPredictorNone && image.predictor != kPredictorFloat &&
                    image.predictor != kPredictorFloatX2 && image.predictor != kPredictorFloatX4)
                    return Status::unsupported;
                layout.predictor = static_cast<int>(image.predictor);

                const std::vector<double> *offsets, *counts;
                uint64_t across = 1, down;
                if (!image.tile_offsets.empty() || image.tile_width != 0)
                {
                    if (!whole(image.tile_width, 1, 65536) || !whole(image.tile_height, 1, 65536))
                        return Status::corrupt;
                    layout.tiled = true;
                    layout.block_width = static_cast<int>(image.tile_width);
                    layout.block_height = static_cast<int>(image.tile_height);
                    across = (static_cast<uint64_t>(layout.width) + static_cast<uint64_t>(layout.block_width) - 1) /
                             static_cast<uint64_t>(layout.block_width);
                    offsets = &image.tile_offsets;
                    counts = &image.tile_counts;
                }
                else
                {
                    const double rows = image.rows_per_strip < 0 || image.rows_per_strip > layout.height ? layout.height
                                                                                                      : image.rows_per_strip;
                    if (!whole(rows, 1, layout.height))
                        return Status::corrupt;
                    layout.block_width = layout.width;
                    layout.block_height = static_cast<int>(rows);
                    offsets = &image.strip_offsets;
                    counts = &image.strip_counts;
                }
                down = (static_cast<uint64_t>(layout.height) + static_cast<uint64_t>(layout.block_height) - 1) /
                       static_cast<uint64_t>(layout.block_height);
                if (across * down > kMaxBlocks || offsets->size() != across * down || counts->size() != offsets->size())
                    return Status::corrupt;
                const uint64_t pixel = 3 * static_cast<uint64_t>((layout.bits + 7) / 8);
                const uint64_t unit = static_cast<uint64_t>(layout.block_width) * pixel;
                if (unit * static_cast<uint64_t>(layout.block_height) > kMaxBlockBytes ||
                    (jxl && static_cast<uint64_t>(layout.width) * static_cast<uint64_t>(layout.height) * pixel > kMaxJxlBytes))
                    return Status::unsupported;
                layout.offsets.reserve(offsets->size());
                layout.counts.reserve(offsets->size());
                for (size_t i = 0; i < offsets->size(); i++)
                {
                    const double offset = (*offsets)[i], count = (*counts)[i];
                    if (!whole(offset, 8, 4294967295.0) || !whole(count, 1, 4294967295.0))
                        return Status::corrupt;
                    const uint64_t o = static_cast<uint64_t>(offset), n = static_cast<uint64_t>(count);
                    if (n > t.size || o > t.size - n)
                        return Status::corrupt;
                    // Expected bytes in this block. The last strip may be shorter.
                    uint64_t rows = static_cast<uint64_t>(layout.block_height);
                    if (!layout.tiled)
                        rows = std::min(rows, static_cast<uint64_t>(layout.height) - i * rows);
                    const uint64_t plain = unit * rows;
                    if (!jxl && (layout.compression == kCompressionNone ? n < plain : plain / kMaxDeflateRatio > n))
                        return Status::corrupt;
                    layout.offsets.push_back(o);
                    layout.counts.push_back(n);
                }
                for (double v : image.table)
                {
                    if (!whole(v, 0, 65535))
                        return Status::corrupt;
                    layout.table.push_back(static_cast<uint16_t>(v));
                }
                // Black and white level: a single number is used for all three channels.
                if (!layout.floating)
                    std::fill(layout.white, layout.white + 3, static_cast<float>((1 << layout.bits) - 1));
                if (!image.black.empty())
                    for (size_t c = 0; c < 3; c++)
                        layout.black[c] = static_cast<float>(image.black[image.black.size() >= 3 ? c : 0]);
                if (!image.white.empty())
                    for (size_t c = 0; c < 3; c++)
                        layout.white[c] = static_cast<float>(image.white[image.white.size() >= 3 ? c : 0]);
                for (size_t c = 0; c < 3; c++)
                    if (!std::isfinite(layout.black[c]) || !std::isfinite(layout.white[c]) || !(layout.white[c] > layout.black[c]))
                        return Status::corrupt;
                return read_curves(t, image, layout.curves);
            }

            // Applies the polynomials for channel c to a linear value. Negative values and NaN
            // become 0, infinity the largest finite number.
            float shaped(const Layout &layout, int c, float linear)
            {
                constexpr float kMost = std::numeric_limits<float>::max();
                linear = !(linear > 0) ? 0.0f : std::min(linear, kMost);
                for (const Curve &curve : layout.curves)
                    if (c >= curve.first && c < curve.end)
                    {
                        double y = 0;
                        for (int k = curve.degree; k >= 0; k--)
                            y = y * static_cast<double>(linear) + curve.coefficient[k];
                        linear = !(y > 0) ? 0.0f : static_cast<float>(std::min(y, static_cast<double>(kMost)));
                    }
                return linear;
            }

            // Position of block index in the image.
            bool place(const Layout &layout, size_t index, int &x, int &y, int &w, int &h)
            {
                const size_t across = layout.tiled ? (static_cast<size_t>(layout.width) + static_cast<size_t>(layout.block_width) - 1) /
                                                         static_cast<size_t>(layout.block_width)
                                                   : 1;
                const uint64_t left = static_cast<uint64_t>(index % across) * static_cast<uint64_t>(layout.block_width);
                const uint64_t top = static_cast<uint64_t>(index / across) * static_cast<uint64_t>(layout.block_height);
                if (left >= static_cast<uint64_t>(layout.width) || top >= static_cast<uint64_t>(layout.height))
                    return false;
                x = static_cast<int>(left);
                y = static_cast<int>(top);
                w = std::min(layout.block_width, layout.width - x);
                h = std::min(layout.block_height, layout.height - y);
                return true;
            }

            // Blocks compressed with JPEG XL.
            struct JxlBlocks
            {
                const Layout &layout;
                float scale[3];
                // Integer data: linear value for each of the 2^bits numbers of the three channels.
                std::vector<float> levels;

                explicit JxlBlocks(const Layout &l) : layout(l)
                {
                    for (int c = 0; c < 3; c++)
                        scale[c] = 1 / (l.white[c] - l.black[c]);
                    if (l.floating)
                        return;
                    const size_t count = size_t(1) << l.bits;
                    levels.resize(3 * count);
                    for (size_t v = 0; v < count; v++)
                        for (int c = 0; c < 3; c++)
                            levels[v * 3 + static_cast<size_t>(c)] =
                                linear(c, static_cast<float>(l.table.empty() ? v : l.table[std::min(v, l.table.size() - 1)]));
                }

                float linear(int c, float stored) const { return shaped(layout, c, (stored - layout.black[c]) * scale[c]); }

                Status read(const Bytes &file, size_t index, int threads, const std::function<bool()> &cancelled,
                            const std::function<void(int x, int y, int n, const float *rgb)> &on_row) const
                {
                    int x, y, w, h;
                    if (!place(layout, index, x, y, w, h))
                        return Status::bad_argument;
                    const uint64_t offset = layout.offsets[index], count = layout.counts[index], size = file.size();
                    if (count > size || offset > size - count)
                        return Status::corrupt;
                    std::vector<uint8_t> packed(static_cast<size_t>(count));
                    if (!file.read(offset, packed.data(), packed.size()))
                        return Status::io_failed;
                    JxlImage image;
                    image.width = layout.block_width;
                    image.height = layout.tiled ? layout.block_height : h;
                    image.floating = layout.floating;
                    image.bits = layout.bits;
                    const auto row = [&](size_t bx, size_t by, size_t n, const void *rgb) {
                        if (by >= static_cast<size_t>(h))
                            return;
                        constexpr size_t kChunk = 256;
                        float out[kChunk * 3];
                        const size_t end = std::min(bx + n, static_cast<size_t>(w));
                        for (size_t from = bx; from < end; from += kChunk)
                        {
                            const size_t samples = std::min(kChunk, end - from) * 3, skip = (from - bx) * 3;
                            if (layout.floating)
                                for (size_t s = 0; s < samples; s++)
                                    out[s] = linear(static_cast<int>(s % 3), static_cast<const float *>(rgb)[skip + s]);
                            else
                                for (size_t s = 0; s < samples; s++)
                                    out[s] = levels[static_cast<const uint16_t *>(rgb)[skip + s] * size_t(3) + s % 3];
                            on_row(x + static_cast<int>(from), y + static_cast<int>(by), static_cast<int>(samples / 3), out);
                        }
                    };
                    return decode_jxl(packed.data(), packed.size(), image, threads, cancelled, row);
                }
            };
        } // namespace

        Status probe(const Bytes &file, Layout &layout)
        {
            layout = Layout();
            try
            {
                Tiff t{file, file.size()};
                uint8_t head[8];
                if (!t.get(0, head, 8))
                    return t.io_failed ? Status::io_failed : Status::not_wide;
                if ((head[0] != 'I' && head[0] != 'M') || head[1] != head[0])
                    return Status::not_wide;
                t.big = head[0] == 'M';
                if (t.u16(head + 2) != 42)
                    return Status::not_wide;
                // Visit every directory: the next in the chain and the subdirectories of each. One
                // seen before means a loop.
                std::vector<uint32_t> todo(1, t.u32(head + 4)), seen;
                Image best;
                bool found = false;
                while (!todo.empty())
                {
                    const uint32_t at = todo.back();
                    todo.pop_back();
                    if (at == 0)
                        continue;
                    if (std::find(seen.begin(), seen.end(), at) != seen.end() || seen.size() >= kMaxIfds)
                        return Status::corrupt;
                    seen.push_back(at);
                    Image image;
                    uint32_t next = 0;
                    if (!read_ifd(t, at, image, next))
                        return t.io_failed ? Status::io_failed : Status::corrupt;
                    todo.push_back(next);
                    for (double child : image.children)
                    {
                        if (!whole(child, 0, 4294967295.0))
                            return Status::corrupt;
                        todo.push_back(static_cast<uint32_t>(child));
                    }
                    if (image.is_main() && (!found || image.width * image.height > best.width * best.height))
                    {
                        best = std::move(image);
                        found = true;
                    }
                }
                if (!found)
                    return Status::not_wide;
                const Status status = to_layout(t, best, layout);
                if (status != Status::ok)
                {
                    // Not readable: keep the compression, so that the caller can explain it, and
                    // clear the rest.
                    const int compression = layout.compression;
                    layout = Layout();
                    layout.compression = compression;
                }
                return status;
            }
            catch (const std::bad_alloc &)
            {
                layout = Layout();
                return Status::out_of_memory;
            }
        }

        Reader::Reader() = default;

        Reader::~Reader()
        {
            if (inflater_)
                libdeflate_free_decompressor(static_cast<libdeflate_decompressor *>(inflater_));
        }

        Status Reader::block(const Bytes &file, const Layout &layout, size_t index, int &x, int &y, int &w, int &h,
                             const float *&rgb)
        {
            rgb = nullptr;
            const int bytes_per = layout.bits / 8;
            const bool known = (layout.bits == 16 || layout.bits == 24 || layout.bits == 32) &&
                               (layout.compression == kCompressionNone || layout.compression == kCompressionDeflate) &&
                               (layout.predictor == kPredictorNone || layout.predictor == kPredictorFloat ||
                                layout.predictor == kPredictorFloatX2 || layout.predictor == kPredictorFloatX4);
            if (!known || index >= layout.offsets.size() || layout.counts.size() != layout.offsets.size() || layout.width < 1 ||
                layout.height < 1 || layout.block_width < 1 || layout.block_height < 1)
                return Status::bad_argument;
            if (!place(layout, index, x, y, w, h))
                return Status::bad_argument;
            const size_t samples = static_cast<size_t>(layout.block_width) * 3;
            const size_t row_bytes = samples * static_cast<size_t>(bytes_per);
            const size_t stored_rows = static_cast<size_t>(layout.tiled ? layout.block_height : h);
            const uint64_t plain = static_cast<uint64_t>(row_bytes) * stored_rows;
            const uint64_t offset = layout.offsets[index], count = layout.counts[index], size = file.size();
            if (plain > kMaxBlockBytes || count > kMaxBlockBytes || count > size || offset > size - count)
                return Status::corrupt;
            try
            {
                bytes_.resize(static_cast<size_t>(plain));
                if (layout.compression == kCompressionNone)
                {
                    if (count < plain)
                        return Status::corrupt;
                    if (!file.read(offset, bytes_.data(), bytes_.size()))
                        return Status::io_failed;
                }
                else
                {
                    if (plain / kMaxDeflateRatio > count)
                        return Status::corrupt;
                    packed_.resize(static_cast<size_t>(count));
                    if (!file.read(offset, packed_.data(), packed_.size()))
                        return Status::io_failed;
                    if (!inflater_)
                        inflater_ = libdeflate_alloc_decompressor();
                    if (!inflater_)
                        return Status::out_of_memory;
                    size_t got = 0;
                    const libdeflate_result result =
                        libdeflate_zlib_decompress(static_cast<libdeflate_decompressor *>(inflater_), packed_.data(), packed_.size(),
                                                   bytes_.data(), bytes_.size(), &got);
                    if (result != LIBDEFLATE_SUCCESS || got != bytes_.size())
                        return Status::corrupt;
                }
                rgb_.resize(static_cast<size_t>(w) * static_cast<size_t>(h) * 3);
            }
            catch (const std::bad_alloc &)
            {
                return Status::out_of_memory;
            }

            const float *halves = half_table();
            const bool planes = layout.predictor != kPredictorNone;
            const size_t stride = 3 * static_cast<size_t>(layout.predictor == kPredictorFloatX2 ? 2 : layout.predictor == kPredictorFloatX4 ? 4 : 1);
            const size_t used = static_cast<size_t>(w) * 3;
            float scale[3], black[3];
            for (size_t c = 0; c < 3; c++)
            {
                black[c] = layout.black[c];
                scale[c] = 1 / (layout.white[c] - layout.black[c]);
            }
            for (int r = 0; r < h; r++)
            {
                uint8_t *p = bytes_.data() + static_cast<size_t>(r) * row_bytes;
                float *out = rgb_.data() + static_cast<size_t>(r) * used;
                if (planes)
                    // Floating-point predictor: first add the byte stride before. A row then has
                    // the highest bytes of all samples, then the second highest, and so on.
                    for (size_t i = stride; i < row_bytes; i++)
                        p[i] = static_cast<uint8_t>(p[i] + p[i - stride]);
                for (size_t s = 0; s < used; s++)
                {
                    // From high to low bytes.
                    uint32_t v = 0;
                    for (int b = 0; b < bytes_per; b++)
                    {
                        const size_t at = planes ? static_cast<size_t>(b) * samples + s
                                                 : s * static_cast<size_t>(bytes_per) +
                                                       static_cast<size_t>(layout.big_endian ? b : bytes_per - 1 - b);
                        v = (v << 8) | p[at];
                    }
                    const float f = bytes_per == 2 ? halves[v] : bytes_per == 3 ? float24(v) : float_of(v);
                    const float linear = (f - black[s % 3]) * scale[s % 3];
                    // Negative values and NaN become 0, infinity the largest finite number.
                    out[s] = !(linear > 0) ? 0.0f : std::min(linear, std::numeric_limits<float>::max());
                }
            }
            rgb = rgb_.data();
            return Status::ok;
        }

        Status read(const Bytes &file, const Layout &layout,
                    const std::function<bool(int x, int y, int w, int h, const float *rgb)> &on_block)
        {
            Reader reader;
            for (size_t i = 0; i < layout.blocks(); i++)
            {
                int x, y, w, h;
                const float *rgb;
                const Status status = reader.block(file, layout, i, x, y, w, h, rgb);
                if (status != Status::ok)
                    return status;
                if (!on_block(x, y, w, h, rgb))
                    return Status::cancelled;
            }
            return Status::ok;
        }

        Status scan(const Bytes &file, const Layout &layout, int threads, const std::function<bool()> &cancelled,
                    const std::function<void(int x, int y, int n, const float *rgb)> &on_row)
        {
            if (layout.blocks() == 0)
                return Status::bad_argument;
            const bool jxl = layout.compression == kCompressionJxl;
            // One thread per block. With fewer blocks than threads, the others work inside the
            // blocks (JPEG XL only).
            const size_t all = static_cast<size_t>(std::min(std::max(threads, 1), 64));
            const size_t outer = std::min(all, layout.blocks()), inner = all / outer;
            std::atomic<size_t> next{0};
            std::atomic<int> status{static_cast<int>(Status::ok)};
            const auto fail = [&status](Status s) {
                int ok = static_cast<int>(Status::ok);
                status.compare_exchange_strong(ok, static_cast<int>(s));
            };
            try
            {
                const std::unique_ptr<JxlBlocks> blocks(jxl ? new JxlBlocks(layout) : nullptr);
                run_threads(outer, [&](size_t) {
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
                            const Status s = blocks ? blocks->read(file, index, static_cast<int>(inner), cancelled, on_row)
                                                    : reader.block(file, layout, index, x, y, w, h, rgb);
                            if (s != Status::ok)
                                return fail(s);
                            for (int row = 0; rgb && row < h; row++)
                                on_row(x, y + row, w, rgb + static_cast<size_t>(row) * static_cast<size_t>(w) * 3);
                        }
                    }
                    catch (const std::bad_alloc &)
                    {
                        fail(Status::out_of_memory);
                    }
                });
            }
            catch (const std::bad_alloc &)
            {
                return Status::out_of_memory;
            }
            return static_cast<Status>(status.load());
        }
    } // namespace wide
} // namespace lightkiln
