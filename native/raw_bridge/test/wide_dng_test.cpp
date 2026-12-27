// Tests of wide-range DNGs. With arguments it is a tool, to compare with other programs and to test
// damaged versions of real files:
//
//   wide_dng_test write <path> [width height]
//                                 write a file with fixed content:
//                                 value = ((7x + 13y + 101c) mod 4096) / 512, stored × 1/4
//   wide_dng_test dump <path> <output>
//                                 write the main image as float32 (little-endian, row-major, RGB)
//   wide_dng_test fuzz <path> <runs> [seed]
//                                 damage or truncate the file at random and read it
#include "check.h"
#include "libdeflate.h"
#include "wide_dng.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <limits>
#include <new>
#include <string>
#include <system_error>
#include <thread>
#include <vector>

using namespace lightkiln::wide;

// Counts the memory allocated by this program: every block has its size stored in front.
namespace
{
    std::atomic<size_t> g_live{0}, g_peak{0};
    constexpr size_t kHeader = 16;

    void *counted_new(size_t size)
    {
        void *raw = std::malloc(size + kHeader);
        if (!raw)
            throw std::bad_alloc();
        std::memcpy(raw, &size, sizeof size);
        const size_t now = g_live.fetch_add(size) + size;
        size_t peak = g_peak.load();
        while (now > peak && !g_peak.compare_exchange_weak(peak, now))
        {
        }
        return static_cast<char *>(raw) + kHeader;
    }
    void counted_delete(void *p) noexcept
    {
        if (!p)
            return;
        void *raw = static_cast<char *>(p) - kHeader;
        size_t size;
        std::memcpy(&size, raw, sizeof size);
        g_live.fetch_sub(size);
        std::free(raw);
    }
} // namespace

void *operator new(size_t size) { return counted_new(size); }
void *operator new[](size_t size) { return counted_new(size); }
void operator delete(void *p) noexcept { counted_delete(p); }
void operator delete[](void *p) noexcept { counted_delete(p); }
void operator delete(void *p, size_t) noexcept { counted_delete(p); }
void operator delete[](void *p, size_t) noexcept { counted_delete(p); }

namespace
{
    struct Rng
    {
        uint64_t s;
        explicit Rng(uint64_t seed) : s(seed * 2685821657736338717ULL + 1442695040888963407ULL) {}
        uint64_t next()
        {
            s ^= s >> 12;
            s ^= s << 25;
            s ^= s >> 27;
            return s * 2685821657736338717ULL;
        }
        uint32_t below(uint32_t n) { return static_cast<uint32_t>((next() >> 32) % n); }
        double uniform() { return static_cast<double>(next() >> 11) * (1.0 / 9007199254740992.0); }
    };

    struct Memory : Bytes
    {
        std::vector<uint8_t> data;
        uint64_t size() const override { return data.size(); }
        bool read(uint64_t offset, void *dst, size_t count) const override
        {
            if (count > data.size() || offset > data.size() - count)
                return false;
            std::memcpy(dst, data.data() + offset, count);
            return true;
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

    bool load(const std::string &path, std::vector<uint8_t> &out)
    {
        FileBytes file;
        if (!file.open(path.c_str()))
            return false;
        out.resize(static_cast<size_t>(file.size()));
        return out.empty() || file.read(0, out.data(), out.size());
    }

    uint32_t bits_of(float f)
    {
        uint32_t x;
        std::memcpy(&x, &f, sizeof x);
        return x;
    }

    // Reads the whole image.
    Status read_all(const Bytes &file, Layout &layout, std::vector<float> &rgb)
    {
        const Status probed = probe(file, layout);
        if (probed != Status::ok)
            return probed;
        rgb.assign(static_cast<size_t>(layout.width) * static_cast<size_t>(layout.height) * 3, -1.0f);
        return read(file, layout, [&](int x, int y, int w, int h, const float *block) {
            for (int r = 0; r < h; r++)
                std::memcpy(rgb.data() + (static_cast<size_t>(y + r) * static_cast<size_t>(layout.width) + static_cast<size_t>(x)) * 3,
                            block + static_cast<size_t>(r) * static_cast<size_t>(w) * 3, static_cast<size_t>(w) * 3 * sizeof(float));
            return true;
        });
    }

    Meta meta_for(int width, int height, const std::vector<uint8_t> &preview, int preview_width, int preview_height)
    {
        Meta meta;
        meta.width = width;
        meta.height = height;
        meta.scale = 0.25f;
        meta.baseline_exposure = 2.25;
        meta.orientation = 6;
        const double matrix[9] = {0.7034, -0.0804, -0.1014, -0.442, 1.2564, 0.2058, -0.0851, 0.1994, 0.5758};
        std::copy(matrix, matrix + 9, meta.color_matrix);
        meta.neutral[0] = 0.4567;
        meta.neutral[1] = 1;
        meta.neutral[2] = 0.6543;
        meta.make = "Testmake";
        meta.model = "Model 1";
        meta.lens = "50mm F1.8";
        meta.software = "Lightkiln";
        meta.date_time = "2026:12:25 10:11:12";
        meta.exposure_time = 0.004f;
        meta.f_number = 5.6f;
        meta.focal_length = 50;
        meta.iso = 200;
        meta.preview = preview.data();
        meta.preview_width = preview_width;
        meta.preview_height = preview_height;
        return meta;
    }

    // Writes a file: several threads compress, and the tiles are committed in order.
    Status write_file(const std::string &path, const Meta &meta, const std::vector<float> &rgb, int threads = 3)
    {
        Writer writer;
        Status status = writer.open(path.c_str(), meta);
        if (status != Status::ok)
            return status;
        const int rows = (meta.height + kTile - 1) / kTile;
        std::vector<void *> encoded(static_cast<size_t>(rows), nullptr);
        std::atomic<int> next{rows - 1};
        std::vector<std::thread> pool;
        auto work = [&] {
            for (int i = next.fetch_sub(1); i >= 0; i = next.fetch_sub(1))
            {
                const int y0 = i * kTile, y1 = std::min(meta.height, y0 + kTile);
                encoded[static_cast<size_t>(i)] =
                    writer.encode(y0, y1, rgb.data() + static_cast<size_t>(y0) * static_cast<size_t>(meta.width) * 3);
            }
        };
        for (int i = 1; i < threads; i++)
            pool.emplace_back(work);
        work();
        for (std::thread &t : pool)
            t.join();
        bool ok = true;
        for (int i = 0; i < rows; i++)
        {
            void *e = encoded[static_cast<size_t>(i)];
            if (!e)
                ok = false;
            else if (!ok)
                writer.discard(e);
            else
                ok = writer.commit(i * kTile, std::min(meta.height, (i + 1) * kTile), e);
        }
        if (!ok)
        {
            writer.abandon();
            return Status::io_failed;
        }
        return writer.finish();
    }

    // ---- Half floats ----
    void test_half()
    {
        SECTION("half floats");
        // Every finite half float ≥ 0 survives a round trip through float, and they are in
        // ascending order.
        size_t wrong = 0, unordered = 0;
        for (uint32_t h = 0; h < 0x7C00; h++)
        {
            const float f = from_half(static_cast<uint16_t>(h));
            wrong += to_half(f) != h;
            unordered += h > 0 && !(f > from_half(static_cast<uint16_t>(h - 1)));
        }
        CHECK_OP(wrong, ==, 0);
        CHECK_OP(unordered, ==, 0);
        CHECK(from_half(0x3C00) == 1.0f && from_half(0x0001) == std::ldexp(1.0f, -24) && from_half(0x7BFF) == 65504.0f);
        // Between two neighbors: ties to even, otherwise to the nearer one.
        size_t ties = 0, nearest = 0;
        for (uint32_t h = 0; h + 1 < 0x7C00; h++)
        {
            const double a = from_half(static_cast<uint16_t>(h)), b = from_half(static_cast<uint16_t>(h + 1));
            const float middle = static_cast<float>((a + b) / 2);
            ties += to_half(middle) != ((h & 1) ? h + 1 : h);
            nearest += to_half(std::nextafter(middle, 0.0f)) != h;
            nearest += to_half(std::nextafter(middle, 1e9f)) != h + 1;
        }
        CHECK_OP(ties, ==, 0);
        CHECK_OP(nearest, ==, 0);
        // Out of range.
        CHECK_OP(to_half(-1.0f), ==, 0);
        CHECK_OP(to_half(-0.0f), ==, 0);
        CHECK_OP(to_half(std::numeric_limits<float>::quiet_NaN()), ==, 0);
        CHECK_OP(to_half(std::numeric_limits<float>::infinity()), ==, 0x7BFF);
        CHECK_OP(to_half(1e10f), ==, 0x7BFF);
        CHECK_OP(to_half(65519.9f), ==, 0x7BFF);
        CHECK_OP(to_half(std::ldexp(1.0f, -25)), ==, 0);
        CHECK_OP(to_half(std::nextafter(std::ldexp(1.0f, -25), 1.0f)), ==, 1);
        CHECK_OP(to_half(std::numeric_limits<float>::denorm_min()), ==, 0);
    }

    // ---- Write and read back ----
    std::vector<float> random_image(int width, int height, Rng &rng)
    {
        std::vector<float> rgb(static_cast<size_t>(width) * static_cast<size_t>(height) * 3);
        for (size_t i = 0; i < rgb.size(); i++)
        {
            // Mostly smooth, mixed with numbers of all sizes and a few that should not occur.
            const uint32_t kind = rng.below(100);
            const double smooth = 0.5 + 0.4 * std::sin(static_cast<double>(i) / 97.0);
            if (kind < 70)
                rgb[i] = static_cast<float>(smooth);
            else if (kind < 96)
                rgb[i] = static_cast<float>(std::exp2(40 * rng.uniform() - 28));
            else if (kind == 96)
                rgb[i] = 0;
            else if (kind == 97)
                rgb[i] = -1;
            else if (kind == 98)
                rgb[i] = std::numeric_limits<float>::quiet_NaN();
            else
                rgb[i] = 1e30f;
        }
        return rgb;
    }

    void test_round_trip()
    {
        SECTION("write, then read back");
        const int sizes[][2] = {{1, 1}, {255, 257}, {256, 256}, {700, 513}, {1030, 300}};
        Rng rng(1);
        for (const int *size : sizes)
        {
            const int width = size[0], height = size[1];
            const std::vector<float> rgb = random_image(width, height, rng);
            const std::vector<uint8_t> preview(static_cast<size_t>(48) * 32 * 3, 128);
            const Meta meta = meta_for(width, height, preview, 48, 32);
            // A path with non-ASCII characters.
            const std::string path = temp_path("lightkiln-宽-test.dng");
            CHECK(write_file(path, meta, rgb) == Status::ok);
            // Close the reader before deleting: Windows cannot delete an open file.
            {
                FileBytes file;
                CHECK(file.open(path.c_str()));
                Layout layout;
                std::vector<float> back;
                CHECK(read_all(file, layout, back) == Status::ok);
                CHECK(layout.width == width && layout.height == height && layout.bits == 16 && layout.compression == 8 &&
                      layout.predictor == 3 && layout.tiled && layout.block_width == kTile && layout.block_height == kTile &&
                      !layout.big_endian);
                CHECK_OP(layout.blocks(), ==, static_cast<size_t>((width + kTile - 1) / kTile) * static_cast<size_t>((height + kTile - 1) / kTile));
                size_t differ = 0;
                for (size_t i = 0; i < rgb.size(); i++)
                    differ += bits_of(back[i]) != bits_of(from_half(to_half(rgb[i] * meta.scale)));
                CHECK_OP(back.size(), ==, rgb.size());
                CHECK_OP(differ, ==, 0);
                std::printf("   %d x %d: %llu bytes, %.2f bytes per pixel\n", width, height, static_cast<unsigned long long>(file.size()),
                            static_cast<double>(file.size()) / (static_cast<double>(width) * height));
            }
            CHECK(lightkiln::File::remove(path.c_str()));
        }
    }

    // Checks without opening the file: on Windows nobody else can open a file that is being
    // written.
    bool exists(const std::string &path)
    {
        std::error_code ignored;
        return std::filesystem::exists(std::filesystem::u8path(path), ignored);
    }

    void test_writer_refusals()
    {
        SECTION("writer: wrong calls, unfinished files");
        const int width = 300, height = 600;
        Rng rng(2);
        const std::vector<float> rgb = random_image(width, height, rng);
        const std::vector<uint8_t> preview(static_cast<size_t>(16) * 16 * 3, 7);
        const Meta meta = meta_for(width, height, preview, 16, 16);
        const std::string path = temp_path("lightkiln-wide-refuse.dng");
        {
            // Destroyed before it is complete: no file is left.
            Writer writer;
            CHECK(writer.open(path.c_str(), meta) == Status::ok);
            CHECK(exists(path));
            void *first = writer.encode(0, kTile, rgb.data());
            CHECK(first != nullptr);
            CHECK(writer.commit(0, kTile, first));
        }
        CHECK(!exists(path));
        {
            Writer writer;
            CHECK(writer.open(path.c_str(), meta) == Status::ok);
            // Rows that do not start at a tile or lie outside the image.
            CHECK(writer.encode(1, kTile, rgb.data()) == nullptr);
            CHECK(writer.encode(0, 100, rgb.data()) == nullptr);
            CHECK(writer.encode(768, 1024, rgb.data()) == nullptr);
            CHECK(writer.encode(0, kTile, nullptr) == nullptr);
            // Wrong order.
            void *second = writer.encode(kTile, 2 * kTile, rgb.data());
            CHECK(second != nullptr);
            CHECK(!writer.commit(kTile, 2 * kTile, second));
            CHECK(writer.finish() == Status::io_failed);
        }
        CHECK(!exists(path));
        {
            // A row of tiles is missing.
            Writer writer;
            CHECK(writer.open(path.c_str(), meta) == Status::ok);
            void *first = writer.encode(0, kTile, rgb.data());
            CHECK(writer.commit(0, kTile, first));
            CHECK(writer.finish() == Status::io_failed);
        }
        CHECK(!exists(path));
        {
            Writer writer;
            Meta bad = meta;
            bad.width = 0;
            CHECK(writer.open(path.c_str(), bad) == Status::bad_argument);
            bad = meta;
            bad.preview = nullptr;
            CHECK(writer.open(path.c_str(), bad) == Status::bad_argument);
            bad = meta;
            bad.scale = 0;
            CHECK(writer.open(path.c_str(), bad) == Status::bad_argument);
            bad = meta;
            bad.orientation = 9;
            CHECK(writer.open(path.c_str(), bad) == Status::bad_argument);
            CHECK(writer.open(temp_path("no-such-folder/x.dng").c_str(), meta) == Status::io_failed);
            CHECK(writer.finish() == Status::bad_argument);
        }
        CHECK(!exists(path));
    }

    // ---- Other layouts: the test writes a minimal TIFF itself ----
    struct Variant
    {
        int width = 0, height = 0;
        int bits = 16, compression = 1, predictor = 1;
        bool tiled = false, big = false;
        // Size of a block (only the height for strips).
        int block_width = 0, block_height = 0;
        bool levels = false;
        // Deliberate errors.
        int photometric = 34892, format = 3, subfile = 0, samples = 3;
        bool loop = false;
        uint32_t magic = 42;
    };

    struct Out
    {
        std::vector<uint8_t> b;
        bool big = false;
        void u8(uint32_t v) { b.push_back(static_cast<uint8_t>(v)); }
        void u16(uint32_t v)
        {
            if (big)
            {
                u8(v >> 8);
                u8(v & 0xFF);
            }
            else
            {
                u8(v & 0xFF);
                u8(v >> 8);
            }
        }
        void u32(uint32_t v)
        {
            if (big)
            {
                u16(v >> 16);
                u16(v & 0xFFFF);
            }
            else
            {
                u16(v & 0xFFFF);
                u16(v >> 16);
            }
        }
        void set32(size_t at, uint32_t v)
        {
            Out tmp;
            tmp.big = big;
            tmp.u32(v);
            std::copy(tmp.b.begin(), tmp.b.end(), b.begin() + static_cast<std::ptrdiff_t>(at));
        }
    };

    // A sample: the stored bits and the value they should give, without the code under test.
    struct Sample
    {
        uint32_t bits;
        float value;
    };
    Sample random_sample(int bits, Rng &rng)
    {
        Sample s;
        if (bits == 16)
        {
            const uint32_t e = rng.below(31), m = rng.below(1024);
            s.bits = (e << 10) | m;
            s.value = e == 0 ? std::ldexp(static_cast<float>(m), -24) : std::ldexp(1 + static_cast<float>(m) / 1024, static_cast<int>(e) - 15);
        }
        else if (bits == 24)
        {
            const uint32_t e = rng.below(127), m = rng.below(65536);
            s.bits = (e << 16) | m;
            s.value = static_cast<float>(e == 0 ? std::ldexp(static_cast<double>(m), -78)
                                                : std::ldexp(1 + static_cast<double>(m) / 65536, static_cast<int>(e) - 63));
        }
        else
        {
            s.value = static_cast<float>(std::exp2(60 * rng.uniform() - 40));
            s.bits = bits_of(s.value);
        }
        return s;
    }

    // Makes a file. expected gets the values that reading it should give.
    std::vector<uint8_t> make_tiff(const Variant &v, Rng &rng, std::vector<float> &expected)
    {
        const int bytes_per = v.bits / 8;
        const int block_width = v.tiled ? v.block_width : v.width;
        const int across = v.tiled ? (v.width + block_width - 1) / block_width : 1;
        const int down = (v.height + v.block_height - 1) / v.block_height;
        const size_t blocks = static_cast<size_t>(across) * static_cast<size_t>(down);
        const float black[3] = {0.125f, 0.25f, 0.0625f}, white = 4;
        expected.assign(static_cast<size_t>(v.width) * static_cast<size_t>(v.height) * 3, 0.0f);

        // Bytes of every block.
        std::vector<std::vector<uint8_t>> data(blocks);
        libdeflate_compressor *compressor = libdeflate_alloc_compressor(6);
        for (size_t i = 0; i < blocks; i++)
        {
            const int x0 = static_cast<int>(i % static_cast<size_t>(across)) * block_width;
            const int y0 = static_cast<int>(i / static_cast<size_t>(across)) * v.block_height;
            const int rows = v.tiled ? v.block_height : std::min(v.block_height, v.height - y0);
            const size_t samples = static_cast<size_t>(block_width) * 3, row_bytes = samples * static_cast<size_t>(bytes_per);
            std::vector<uint8_t> plain(row_bytes * static_cast<size_t>(rows));
            for (int r = 0; r < rows; r++)
            {
                uint8_t *row = plain.data() + static_cast<size_t>(r) * row_bytes;
                for (size_t s = 0; s < samples; s++)
                {
                    const Sample sample = random_sample(v.bits, rng);
                    const int x = x0 + static_cast<int>(s / 3), y = y0 + r;
                    if (x < v.width && y < v.height)
                    {
                        float value = sample.value;
                        if (v.levels)
                            value = std::max(0.0f, (value - black[s % 3]) * (1 / (white - black[s % 3])));
                        expected[(static_cast<size_t>(y) * static_cast<size_t>(v.width) + static_cast<size_t>(x)) * 3 + s % 3] = value;
                    }
                    for (int b = 0; b < bytes_per; b++)
                    {
                        // b = 0 is the highest byte.
                        const uint8_t byte = static_cast<uint8_t>(sample.bits >> (8 * (bytes_per - 1 - b)));
                        if (v.predictor != 1)
                            row[static_cast<size_t>(b) * samples + s] = byte;
                        else
                            row[s * static_cast<size_t>(bytes_per) + static_cast<size_t>(v.big ? b : bytes_per - 1 - b)] = byte;
                    }
                }
                if (v.predictor != 1)
                {
                    const size_t stride = 3 * static_cast<size_t>(v.predictor == 34894 ? 2 : v.predictor == 34895 ? 4 : 1);
                    for (size_t k = row_bytes - 1; k >= stride; k--)
                        row[k] = static_cast<uint8_t>(row[k] - row[k - stride]);
                }
            }
            if (v.compression == 1)
                data[i] = plain;
            else
            {
                data[i].resize(libdeflate_zlib_compress_bound(compressor, plain.size()));
                data[i].resize(libdeflate_zlib_compress(compressor, plain.data(), plain.size(), data[i].data(), data[i].size()));
            }
        }
        libdeflate_free_compressor(compressor);

        // Directory with entries sorted by tag.
        struct Tag
        {
            uint32_t tag, type, count;
            std::vector<uint32_t> values;
        };
        std::vector<Tag> tags;
        const uint32_t bits = static_cast<uint32_t>(v.bits), format = static_cast<uint32_t>(v.format);
        tags.push_back({254, 4, 1, {static_cast<uint32_t>(v.subfile)}});
        tags.push_back({256, 4, 1, {static_cast<uint32_t>(v.width)}});
        tags.push_back({257, 3, 1, {static_cast<uint32_t>(v.height)}});
        tags.push_back({258, 3, 3, {bits, bits, bits}});
        tags.push_back({259, 3, 1, {static_cast<uint32_t>(v.compression)}});
        tags.push_back({262, 3, 1, {static_cast<uint32_t>(v.photometric)}});
        if (!v.tiled)
            tags.push_back({273, 4, static_cast<uint32_t>(blocks), std::vector<uint32_t>(blocks, 0)});
        tags.push_back({277, 3, 1, {static_cast<uint32_t>(v.samples)}});
        if (!v.tiled)
        {
            tags.push_back({278, 3, 1, {static_cast<uint32_t>(v.block_height)}});
            tags.push_back({279, 4, static_cast<uint32_t>(blocks), std::vector<uint32_t>(blocks, 0)});
        }
        tags.push_back({284, 3, 1, {1}});
        tags.push_back({317, 3, 1, {static_cast<uint32_t>(v.predictor)}});
        if (v.tiled)
        {
            tags.push_back({322, 3, 1, {static_cast<uint32_t>(v.block_width)}});
            tags.push_back({323, 4, 1, {static_cast<uint32_t>(v.block_height)}});
            tags.push_back({324, 4, static_cast<uint32_t>(blocks), std::vector<uint32_t>(blocks, 0)});
            tags.push_back({325, 4, static_cast<uint32_t>(blocks), std::vector<uint32_t>(blocks, 0)});
        }
        tags.push_back({339, 3, 3, {format, format, format}});
        if (v.levels)
        {
            // Fractions: 1/8, 1/4, 1/16 and 4/1.
            tags.push_back({50714, 5, 3, {1, 8, 1, 4, 1, 16}});
            tags.push_back({50717, 4, 1, {static_cast<uint32_t>(white)}});
        }
        auto unit = [](uint32_t type) { return type == 3 ? size_t(2) : type == 4 ? size_t(4) : size_t(8); };
        auto inline_value = [&](const Tag &t) { return unit(t.type) * t.count <= 4; };
        const size_t ifd_at = 8, ifd_size = 2 + 12 * tags.size() + 4;
        size_t extra = ifd_at + ifd_size;
        std::vector<size_t> where(tags.size(), 0);
        for (size_t k = 0; k < tags.size(); k++)
            if (!inline_value(tags[k]))
            {
                where[k] = extra;
                extra += unit(tags[k].type) * tags[k].count;
                extra += extra & 1;
            }
        // The blocks follow.
        std::vector<uint32_t> offsets(blocks), counts(blocks);
        for (size_t i = 0; i < blocks; i++)
        {
            offsets[i] = static_cast<uint32_t>(extra);
            counts[i] = static_cast<uint32_t>(data[i].size());
            extra += data[i].size() + (data[i].size() & 1);
        }
        for (Tag &t : tags)
        {
            if (t.tag == 273 || t.tag == 324)
                t.values = offsets;
            if (t.tag == 279 || t.tag == 325)
                t.values = counts;
        }
        Out out;
        out.big = v.big;
        out.u8(v.big ? 'M' : 'I');
        out.u8(v.big ? 'M' : 'I');
        out.u16(v.magic);
        out.u32(static_cast<uint32_t>(ifd_at));
        out.u16(static_cast<uint32_t>(tags.size()));
        auto put_values = [&](const Tag &t) {
            for (uint32_t value : t.values)
            {
                if (t.type == 3)
                    out.u16(value);
                else
                    out.u32(value);
            }
        };
        for (size_t k = 0; k < tags.size(); k++)
        {
            const Tag &t = tags[k];
            out.u16(t.tag);
            out.u16(t.type);
            out.u32(t.count);
            if (inline_value(t))
            {
                const size_t before = out.b.size();
                put_values(t);
                while (out.b.size() < before + 4)
                    out.u8(0);
            }
            else
                out.u32(static_cast<uint32_t>(where[k]));
        }
        out.u32(v.loop ? static_cast<uint32_t>(ifd_at) : 0);
        for (size_t k = 0; k < tags.size(); k++)
            if (!inline_value(tags[k]))
            {
                put_values(tags[k]);
                if (out.b.size() & 1)
                    out.u8(0);
            }
        for (size_t i = 0; i < blocks; i++)
        {
            out.b.insert(out.b.end(), data[i].begin(), data[i].end());
            if (out.b.size() & 1)
                out.u8(0);
        }
        return out.b;
    }

    void test_variants()
    {
        SECTION("other layouts: strips and tiles, 16 / 24 / 32 bits, predictors, byte orders");
        Rng rng(3);
        int count = 0;
        for (int bits : {16, 24, 32})
            for (int compression : {1, 8})
                for (int predictor : {1, 3, 34894, 34895})
                    for (int shape = 0; shape < 4; shape++)
                    {
                        Variant v;
                        v.width = 37 + static_cast<int>(rng.below(60));
                        v.height = 23 + static_cast<int>(rng.below(60));
                        v.bits = bits;
                        v.compression = compression;
                        v.predictor = predictor;
                        v.tiled = shape >= 2;
                        v.big = shape % 2 == 1;
                        v.block_width = 16 << rng.below(3);
                        v.block_height = v.tiled ? 16 << rng.below(3) : 1 + static_cast<int>(rng.below(40));
                        v.levels = rng.below(3) == 0;
                        Memory file;
                        std::vector<float> expected, got;
                        file.data = make_tiff(v, rng, expected);
                        Layout layout;
                        const Status status = read_all(file, layout, got);
                        CHECK(status == Status::ok);
                        if (status != Status::ok)
                            continue;
                        CHECK(layout.bits == bits && layout.compression == compression && layout.predictor == predictor &&
                              layout.tiled == v.tiled && layout.big_endian == v.big);
                        size_t differ = 0;
                        for (size_t i = 0; i < expected.size(); i++)
                            differ += bits_of(got[i]) != bits_of(expected[i]);
                        CHECK_OP(differ, ==, 0);
                        count++;
                    }
        std::printf("   %d layouts read back bit for bit\n", count);
    }

    void test_refusals()
    {
        SECTION("files that are not ours, and broken ones");
        Rng rng(4);
        std::vector<float> expected, got;
        Layout layout;
        Variant base;
        base.width = 70;
        base.height = 50;
        base.tiled = true;
        base.block_width = base.block_height = 32;
        base.compression = 8;
        base.predictor = 3;
        Memory file;

        // Not a floating-point linear DNG.
        Variant v = base;
        v.photometric = 2;
        file.data = make_tiff(v, rng, expected);
        CHECK(probe(file, layout) == Status::not_wide);
        v = base;
        v.format = 1;
        file.data = make_tiff(v, rng, expected);
        CHECK(probe(file, layout) == Status::not_wide);
        v = base;
        v.subfile = 1;
        file.data = make_tiff(v, rng, expected);
        CHECK(probe(file, layout) == Status::not_wide);
        v = base;
        v.magic = 43;
        file.data = make_tiff(v, rng, expected);
        CHECK(probe(file, layout) == Status::not_wide);
        file.data.assign(4, 0);
        CHECK(probe(file, layout) == Status::not_wide);
        file.data.clear();
        CHECK(probe(file, layout) == Status::not_wide);
        file.data.assign(1000, 'x');
        CHECK(probe(file, layout) == Status::not_wide);

        // A wide-range DNG that cannot be read: another compression (which is reported), or not
        // three channels.
        v = base;
        v.compression = 1;
        file.data = make_tiff(v, rng, expected);
        {
            // Change the compression to the number of lossy JPEG.
            Memory changed = file;
            bool done = false;
            for (size_t at = 10; at + 12 <= changed.data.size() && !done; at += 12)
                if (changed.data[at] == (259 & 0xFF) && changed.data[at + 1] == (259 >> 8))
                {
                    changed.data[at + 8] = 34892 & 0xFF;
                    changed.data[at + 9] = 34892 >> 8;
                    done = true;
                }
            CHECK(done);
            CHECK(probe(changed, layout) == Status::unsupported);
            CHECK_OP(layout.compression, ==, 34892);
            CHECK_OP(layout.blocks(), ==, 0);
        }
        v = base;
        v.samples = 1;
        file.data = make_tiff(v, rng, expected);
        CHECK(probe(file, layout) == Status::unsupported);

        // Corrupt: the directory points back to itself.
        v = base;
        v.loop = true;
        file.data = make_tiff(v, rng, expected);
        CHECK(probe(file, layout) == Status::corrupt);
        // Truncated: a block extends beyond the file.
        file.data = make_tiff(base, rng, expected);
        const std::vector<uint8_t> good = file.data;
        file.data.resize(good.size() - 40);
        CHECK(probe(file, layout) == Status::corrupt);
        file.data.resize(60);
        CHECK(probe(file, layout) == Status::corrupt);
        // Damaged compressed data shows only when that block is decoded.
        file.data = good;
        CHECK(probe(file, layout) == Status::ok);
        for (size_t i = 0; i < 16; i++)
            file.data[static_cast<size_t>(layout.offsets[1]) + 4 + i] ^= 0x5A;
        CHECK(read_all(file, layout, got) == Status::corrupt);
        // on_block asks to stop.
        file.data = good;
        CHECK(probe(file, layout) == Status::ok);
        int seen = 0;
        CHECK(read(file, layout, [&](int, int, int, int, const float *) { return ++seen < 2; }) == Status::cancelled);
        CHECK_OP(seen, ==, 2);
        // A wrong Layout from the caller.
        Reader reader;
        int x, y, w, h;
        const float *rgb;
        CHECK(reader.block(file, layout, layout.blocks(), x, y, w, h, rgb) == Status::bad_argument);
        Layout wrong = layout;
        wrong.offsets[0] = good.size();
        CHECK(reader.block(file, wrong, 0, x, y, w, h, rgb) == Status::corrupt);
        // A block declared longer than the limit in a file that is really that large: must not
        // allocate as much.
        struct Huge : Bytes
        {
            uint64_t size() const override { return uint64_t(3) << 30; }
            bool read(uint64_t, void *, size_t) const override { return false; }
        };
        wrong = layout;
        wrong.counts[0] = (uint64_t(1) << 30) + 1;
        CHECK(reader.block(Huge(), wrong, 0, x, y, w, h, rgb) == Status::corrupt);
        wrong = layout;
        wrong.bits = 12;
        CHECK(reader.block(file, wrong, 0, x, y, w, h, rgb) == Status::bad_argument);

        // Values that should not occur: negative ones and NaN are read as 0, infinity as the
        // largest finite number.
        v = base;
        v.bits = 32;
        v.compression = 1;
        v.predictor = 1;
        v.tiled = false;
        v.block_height = v.height;
        file.data = make_tiff(v, rng, expected);
        CHECK(probe(file, layout) == Status::ok);
        const float specials[4] = {-2.5f, std::numeric_limits<float>::quiet_NaN(), std::numeric_limits<float>::infinity(),
                                   -std::numeric_limits<float>::infinity()};
        std::memcpy(file.data.data() + layout.offsets[0], specials, sizeof specials);
        CHECK(read_all(file, layout, got) == Status::ok);
        CHECK(got[0] == 0 && got[1] == 0 && got[2] == std::numeric_limits<float>::max() && got[3] == 0);
    }

    // ---- Damaged files: random bytes and truncation ----
    struct FuzzTotals
    {
        size_t runs = 0, ok = 0, peak = 0;
        double slowest = 0;
    };

    void fuzz(const std::vector<uint8_t> &good, size_t iterations, uint64_t seed, FuzzTotals &totals)
    {
        Rng rng(seed);
        Memory file;
        const uint32_t size = static_cast<uint32_t>(good.size());
        // The header is mostly at the start, so half of the changes go there.
        const uint32_t front = std::min<uint32_t>(size, 2048);
        for (size_t i = 0; i < iterations; i++)
        {
            file.data = good;
            const uint32_t kind = rng.below(10);
            if (kind == 0)
                file.data.resize(rng.below(size));
            else if (kind == 1)
                file.data.resize(rng.below(front));
            else
            {
                const uint32_t changes = 1 + rng.below(kind < 6 ? 2 : 12);
                for (uint32_t k = 0; k < changes; k++)
                {
                    const uint32_t at = rng.below(2) ? rng.below(front) : rng.below(size);
                    const uint32_t how = rng.below(4);
                    if (how == 0)
                        file.data[at] = static_cast<uint8_t>(rng.below(256));
                    else if (how == 1)
                        file.data[at] ^= static_cast<uint8_t>(1u << rng.below(8));
                    else if (how == 2)
                        file.data[at] = rng.below(2) ? 0xFF : 0x00;
                    else
                        // Replace a whole 32-bit number.
                        for (uint32_t b = 0; b < 4 && at + b < size; b++)
                            file.data[at + b] = static_cast<uint8_t>(rng.below(4) == 0 ? rng.below(256) : (rng.below(2) ? 0xFF : 0));
                }
            }
            const size_t before = g_live.load();
            g_peak.store(before);
            const auto start = std::chrono::steady_clock::now();
            Layout layout;
            Status status = probe(file, layout);
            if (status == Status::ok)
                status = read(file, layout, [](int, int, int, int, const float *) { return true; });
            const double seconds = std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count();
            totals.runs++;
            totals.ok += status == Status::ok;
            totals.peak = std::max(totals.peak, g_peak.load() - before);
            totals.slowest = std::max(totals.slowest, seconds);
        }
    }

    void test_fuzz()
    {
        SECTION("broken files");
        Rng rng(5);
        std::vector<std::vector<uint8_t>> files;
        std::vector<float> expected;
        // Files made by the writer.
        {
            const int width = 300, height = 280;
            const std::vector<float> rgb = random_image(width, height, rng);
            const std::vector<uint8_t> preview(static_cast<size_t>(32) * 24 * 3, 90);
            const std::string path = temp_path("lightkiln-wide-fuzz.dng");
            CHECK(write_file(path, meta_for(width, height, preview, 32, 24), rgb) == Status::ok);
            files.emplace_back();
            CHECK(load(path, files.back()));
            lightkiln::File::remove(path.c_str());
        }
        // Other layouts.
        for (int k = 0; k < 6; k++)
        {
            Variant v;
            v.width = 90;
            v.height = 70;
            v.bits = k % 3 == 0 ? 16 : k % 3 == 1 ? 24 : 32;
            v.compression = k < 3 ? 8 : 1;
            v.predictor = k % 2 ? 3 : (k == 4 ? 34894 : 1);
            v.tiled = k % 2 == 0;
            v.big = k == 5;
            v.block_width = 32;
            v.block_height = v.tiled ? 32 : 9;
            v.levels = k == 2;
            files.push_back(make_tiff(v, rng, expected));
        }
        FuzzTotals totals;
        size_t largest = 0;
        for (size_t k = 0; k < files.size(); k++)
        {
            largest = std::max(largest, files[k].size());
            fuzz(files[k], 6000, 100 + k, totals);
        }
        std::printf("   %zu broken files (%zu still readable), most memory for one %.1f MB, slowest %.1f ms\n", totals.runs, totals.ok,
                    static_cast<double>(totals.peak) / 1048576, 1000 * totals.slowest);
        CHECK_OP(totals.runs, >=, 40000);
        // No file needs more memory than its size can decode to, and none is slow.
        CHECK_OP(totals.peak, <, std::max<size_t>(size_t(64) << 20, largest * 1100));
        CHECK_OP(totals.slowest, <, 2.0);
    }

    // ---- Tools ----
    int tool_write(const char *path, int width, int height)
    {
        std::vector<float> rgb(static_cast<size_t>(width) * static_cast<size_t>(height) * 3);
        for (int y = 0; y < height; y++)
            for (int x = 0; x < width; x++)
                for (int c = 0; c < 3; c++)
                    rgb[(static_cast<size_t>(y) * static_cast<size_t>(width) + static_cast<size_t>(x)) * 3 + static_cast<size_t>(c)] =
                        static_cast<float>((7 * x + 13 * y + 101 * c) % 4096) / 512;
        const int preview_width = 96, preview_height = std::max(1, 96 * height / width);
        std::vector<uint8_t> preview(static_cast<size_t>(preview_width) * static_cast<size_t>(preview_height) * 3);
        for (size_t i = 0; i < preview.size(); i++)
            preview[i] = static_cast<uint8_t>((i / 3) % 256);
        const Status status = write_file(path, meta_for(width, height, preview, preview_width, preview_height), rgb);
        std::printf("write: status %d\n", static_cast<int>(status));
        return status == Status::ok ? 0 : 1;
    }

    int tool_dump(const char *path, const char *out_path)
    {
        FileBytes file;
        if (!file.open(path))
        {
            std::printf("cannot open %s\n", path);
            return 1;
        }
        Layout layout;
        std::vector<float> rgb;
        const Status status = read_all(file, layout, rgb);
        std::printf("status %d width %d height %d bits %d compression %d predictor %d tiled %d block %dx%d big_endian %d blocks %zu\n",
                    static_cast<int>(status), layout.width, layout.height, layout.bits, layout.compression, layout.predictor,
                    layout.tiled ? 1 : 0, layout.block_width, layout.block_height, layout.big_endian ? 1 : 0, layout.blocks());
        if (status != Status::ok)
            return 1;
        lightkiln::File out;
        if (!out.open(out_path, lightkiln::File::Mode::create) || !out.write_at(0, rgb.data(), rgb.size() * sizeof(float)))
            return 1;
        return 0;
    }

    int tool_fuzz(const char *path, size_t iterations, uint64_t seed)
    {
        std::vector<uint8_t> good;
        if (!load(path, good) || good.empty())
        {
            std::printf("cannot read %s\n", path);
            return 1;
        }
        FuzzTotals totals;
        fuzz(good, iterations, seed, totals);
        std::printf("%zu broken files (%zu still readable), most memory for one %.1f MB, slowest %.1f ms\n", totals.runs, totals.ok,
                    static_cast<double>(totals.peak) / 1048576, 1000 * totals.slowest);
        return 0;
    }
} // namespace

int main(int argc, char **argv)
{
    if (argc >= 3 && std::strcmp(argv[1], "write") == 0)
        return tool_write(argv[2], argc >= 5 ? std::atoi(argv[3]) : 1000, argc >= 5 ? std::atoi(argv[4]) : 700);
    if (argc >= 4 && std::strcmp(argv[1], "dump") == 0)
        return tool_dump(argv[2], argv[3]);
    if (argc >= 4 && std::strcmp(argv[1], "fuzz") == 0)
        return tool_fuzz(argv[2], static_cast<size_t>(std::atoll(argv[3])), argc >= 5 ? static_cast<uint64_t>(std::atoll(argv[4])) : 1);
    test_half();
    test_round_trip();
    test_writer_refusals();
    test_variants();
    test_refusals();
    test_fuzz();
    return check_summary();
}
