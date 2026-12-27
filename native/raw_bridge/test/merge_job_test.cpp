// Complete run from RAW files to a wide-range DNG. The input is written here, so the true values
// are known: integer DNGs with a mosaic (2 × 2, 6 × 6), one channel, or three linear channels. They
// go through LibRaw, the merge and the writer. The file is then read back and compared with the
// true values and with a normal decode of the reference.
//
//   merge_job_test             run all checks
//   merge_job_test time <width> <height> <frames> [threads]
//                              make a large set and time every step
//   merge_job_test write <folder>
//                              write three frames shifted by a few pixels, for the end-to-end
//                              test in Dart
//   merge_job_test verify <merged file>
//                              compare the merge of those three with the true values
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#endif
#include "check.h"
#include "lightkiln_raw.h"
#include "file_io.h"
#include "raw_internal.h"
#include "wide_dng.h"

#include <libraw/libraw.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <pthread.h>
#endif

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <functional>
#include <memory>
#include <random>
#include <string>
#include <system_error>
#include <thread>
#include <utility>
#include <vector>

namespace
{
    namespace wide = lightkiln::wide;

    constexpr double kPi = 3.14159265358979323846;
    constexpr int kBlack = 512, kWhite = 16383;
    // Ratio of the three channels when the camera sees neutral gray.
    const double kNeutral[3] = {0.48, 1.0, 0.66};
    // XYZ → camera.
    const double kCamera[9] = {0.6347, -0.0479, -0.0972, -0.8297, 1.5954, 0.2480, -0.1968, 0.2131, 0.7649};
    const int kSixBySix[6][6] = {{1, 2, 1, 1, 0, 1}, {0, 1, 0, 2, 1, 2}, {1, 2, 1, 1, 0, 1},
                                 {1, 0, 1, 1, 2, 1}, {2, 1, 2, 0, 1, 0}, {1, 0, 1, 1, 2, 1}};

    enum class Kind
    {
        bayer,
        six,
        mono,
        linear,
        // The following kinds must be refused.
        four,
        tall,
        scanner
    };

    std::string temp_path(const std::string &name)
    {
        const char *dir = std::getenv("TMPDIR");
#ifdef _WIN32
        if (!dir)
            dir = std::getenv("TEMP");
#endif
        return std::string(dir ? dir : "/tmp") + "/lightkiln-merge-" + name;
    }

    // Checks without opening the file: on Windows nobody else can open the temporary file of a
    // decoded frame or a result being written.
    bool exists(const std::string &path)
    {
        std::error_code ignored;
        return std::filesystem::exists(std::filesystem::u8path(path), ignored);
    }

    // ---- Writing TIFF ----
    struct Entry
    {
        uint16_t tag, type;
        uint32_t count;
        std::vector<uint8_t> data;
    };

    class Ifd
    {
      public:
        void bytes(uint16_t tag, uint16_t type, uint32_t count, const std::vector<uint8_t> &data)
        {
            entries_.push_back({tag, type, count, data});
        }
        void u8(uint16_t tag, std::initializer_list<int> v)
        {
            std::vector<uint8_t> d;
            for (int x : v)
                d.push_back(static_cast<uint8_t>(x));
            bytes(tag, 1, static_cast<uint32_t>(d.size()), d);
        }
        void u16(uint16_t tag, std::initializer_list<int> v)
        {
            std::vector<uint8_t> d;
            for (int x : v)
            {
                d.push_back(static_cast<uint8_t>(x & 255));
                d.push_back(static_cast<uint8_t>(x >> 8));
            }
            bytes(tag, 3, static_cast<uint32_t>(v.size()), d);
        }
        void u32(uint16_t tag, uint32_t v)
        {
            std::vector<uint8_t> d;
            put32(d, v);
            bytes(tag, 4, 1, d);
        }
        void text(uint16_t tag, const std::string &s)
        {
            std::vector<uint8_t> d(s.begin(), s.end());
            d.push_back(0);
            bytes(tag, 2, static_cast<uint32_t>(d.size()), d);
        }
        // Fractions with a denominator of 1 million.
        void real(uint16_t tag, const double *v, int n, bool is_signed)
        {
            std::vector<uint8_t> d;
            for (int i = 0; i < n; i++)
            {
                put32(d, static_cast<uint32_t>(static_cast<int32_t>(std::lround(v[i] * 1000000))));
                put32(d, 1000000);
            }
            bytes(tag, is_signed ? 10 : 5, static_cast<uint32_t>(n), d);
        }
        void set32(uint16_t tag, uint32_t v)
        {
            for (Entry &e : entries_)
                if (e.tag == tag)
                {
                    e.data.clear();
                    put32(e.data, v);
                }
        }
        size_t size() const
        {
            size_t n = 2 + entries_.size() * 12 + 4;
            for (const Entry &e : entries_)
                if (e.data.size() > 4)
                    n += (e.data.size() + 1) & ~static_cast<size_t>(1);
            return n;
        }
        void write(std::vector<uint8_t> &out, size_t at)
        {
            std::sort(entries_.begin(), entries_.end(), [](const Entry &a, const Entry &b) { return a.tag < b.tag; });
            size_t extra = at + 2 + entries_.size() * 12 + 4;
            out.resize(at + size(), 0);
            size_t p = at;
            out[p++] = static_cast<uint8_t>(entries_.size() & 255);
            out[p++] = static_cast<uint8_t>(entries_.size() >> 8);
            for (const Entry &e : entries_)
            {
                std::vector<uint8_t> head;
                head.push_back(static_cast<uint8_t>(e.tag & 255));
                head.push_back(static_cast<uint8_t>(e.tag >> 8));
                head.push_back(static_cast<uint8_t>(e.type));
                head.push_back(0);
                put32(head, e.count);
                if (e.data.size() > 4)
                {
                    put32(head, static_cast<uint32_t>(extra));
                    std::copy(e.data.begin(), e.data.end(), out.begin() + static_cast<std::ptrdiff_t>(extra));
                    extra += (e.data.size() + 1) & ~static_cast<size_t>(1);
                }
                else
                {
                    std::vector<uint8_t> v = e.data;
                    v.resize(4, 0);
                    head.insert(head.end(), v.begin(), v.end());
                }
                std::copy(head.begin(), head.end(), out.begin() + static_cast<std::ptrdiff_t>(p));
                p += 12;
            }
        }

      private:
        static void put32(std::vector<uint8_t> &d, uint32_t v)
        {
            for (int i = 0; i < 4; i++)
                d.push_back(static_cast<uint8_t>(v >> (8 * i)));
        }
        std::vector<Entry> entries_;
    };

    // ---- Scene ----
    struct Scene
    {
        int width = 0, height = 0;
        // Peak of the sun as a multiple of the full scale of the reference (0 = no sun).
        double sun = 0;
        // Brightest normal area after white balance, as a share of the full scale.
        double level = 0.5;
        bool gray = false;
        // Use a texture that does not repeat.
        bool spots = false;
        // Shift of the whole picture.
        double dx = 0, dy = 0;
        // A vertical band with a background this many times the full scale, and dark vertical lines
        // on it (8 of every 16 pixels), like branches in front of a bright sky. 0 = none. The edges
        // of the lines fall into the middle of a cell of the reduction.
        double fence = 0;
        // A round lamp this many times the full scale, which gets dark within a few pixels at its
        // edge. 0 = none.
        double lamp = 0;

        // Linear value after white balance, where the full scale of the reference is 1.
        double balanced(int c, double px, double py) const
        {
            const double x = px + dx, y = py + dy;
            const double u = x / width, v = y / height;
            double s = 0.02 + level * (0.15 + 0.85 * u) * (0.55 + 0.45 * v);
            const double tint = gray ? 1.0 : 1.0 + 0.25 * std::sin(2 * kPi * (1.3 * u + 0.7 * v + c / 3.0));
            s *= tint *
                 (spots ? spotted(x, y) : 1.0 + 0.04 * std::sin(2 * kPi * x / 23.0) * std::sin(2 * kPi * y / 31.0));
            if (sun > 0)
            {
                const double a = (x - 0.7 * width) / (0.11 * width), b = (y - 0.35 * height) / (0.11 * width);
                s += sun * std::exp(-0.5 * (a * a + b * b));
            }
            if (lamp > 0)
                s += lamp / (1 + std::exp((std::hypot(x - 0.6 * width, y - 0.5 * height) - 0.3 * height) / 0.7));
            if (in_fence(x))
                s = (static_cast<int>(std::floor(x)) + 14) % 16 < 8 ? 0.03 : fence;
            return s;
        }
        bool in_fence(double x) const { return fence > 0 && x > 0.15 * width && x < 0.45 * width; }
        // Texture that does not repeat: a round spot per cell with varying position, size and
        // brightness. The alignment needs it, since a periodic texture would match one period away.
        static double spotted(double x, double y)
        {
            constexpr double kGrid = 48;
            const auto hash = [](int i, int j, int k) {
                uint32_t h = static_cast<uint32_t>(i) * 374761393u + static_cast<uint32_t>(j) * 668265263u +
                             static_cast<uint32_t>(k) * 2246822519u;
                h = (h ^ (h >> 13)) * 1274126177u;
                return static_cast<double>((h ^ (h >> 16)) & 0xffff) / 65535.0;
            };
            const int gx = static_cast<int>(std::floor(x / kGrid)), gy = static_cast<int>(std::floor(y / kGrid));
            double s = 1;
            for (int j = gy - 1; j <= gy + 1; j++)
                for (int i = gx - 1; i <= gx + 1; i++)
                {
                    const double cx = (i + 0.2 + 0.6 * hash(i, j, 0)) * kGrid,
                                 cy = (j + 0.2 + 0.6 * hash(i, j, 1)) * kGrid;
                    const double radius = 5 + 5 * hash(i, j, 2), depth = 0.5 * hash(i, j, 3) - 0.25;
                    const double d = ((x - cx) * (x - cx) + (y - cy) * (y - cy)) / (radius * radius);
                    s += depth * std::exp(-0.5 * d);
                }
            return s;
        }

        // Linear value in the camera.
        double camera(int c, double x, double y) const
        {
            return balanced(gray ? 0 : c, x, y) * (gray ? 1.0 : kNeutral[c]);
        }
    };

    struct Shot
    {
        Kind kind = Kind::bayer;
        // Real exposure (reference = 1), and the shutter speed written to the capture data.
        double exposure = 1, shutter = 0.01;
        int orientation = 1;
        // Share of the full scale where the sensor clips.
        double clip = 1;
        // White level written to the file.
        int white = kWhite;
        // Width and height written to the file (0 = same as the data).
        int claimed = 0;
        // Compresses the data as lossless JPEG, for a single channel only.
        bool packed = false;
        double iso = 200;
        // Electrons at the full scale, for shot noise (0 = no noise).
        double electrons = 0;
        // Lamp of the scene that only this shot shows.
        double lamp = 0;
        std::string model = "Synthetic";
    };

    int filter_at(Kind kind, int x, int y)
    {
        if (kind == Kind::six)
            return kSixBySix[y % 6][x % 6];
        if (kind == Kind::four)
            return (y & 1) * 2 + (x & 1);
        return (y & 1) ? ((x & 1) ? 2 : 1) : ((x & 1) ? 1 : 0);
    }

    // Encodes a lossless JPEG with one component. The predictor is the sample to the left, for the
    // first of a row the one above, and for the very first 32768. All difference lengths use 5-bit
    // codes.
    std::vector<uint8_t> lossless_jpeg(const std::vector<uint8_t> &pixels, int w, int h)
    {
        std::vector<uint8_t> out = {0xff, 0xd8, 0xff, 0xc3, 0, 11, 16};
        for (int v : {h >> 8, h & 255, w >> 8, w & 255, 1, 1, 0x11, 0, 0xff, 0xc4, 0, 36, 0})
            out.push_back(static_cast<uint8_t>(v));
        for (int length = 1; length <= 16; length++)
            out.push_back(length == 5 ? 17 : 0);
        for (int bits = 0; bits <= 16; bits++)
            out.push_back(static_cast<uint8_t>(bits));
        for (int v : {0xff, 0xda, 0, 8, 1, 1, 0, 1, 0, 0})
            out.push_back(static_cast<uint8_t>(v));
        uint32_t hold = 0;
        int held = 0;
        const auto put = [&](int value, int bits) {
            hold = hold << bits | (static_cast<uint32_t>(value) & ((1u << bits) - 1));
            for (held += bits; held >= 8; held -= 8)
            {
                out.push_back(static_cast<uint8_t>(hold >> (held - 8)));
                if (out.back() == 0xff)
                    out.push_back(0);
            }
        };
        const auto at = [&](int x, int y) {
            const size_t i = (static_cast<size_t>(y) * static_cast<size_t>(w) + static_cast<size_t>(x)) * 2;
            return pixels[i] | pixels[i + 1] << 8;
        };
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++)
            {
                const int diff = at(x, y) - (x ? at(x - 1, y) : y ? at(0, y - 1) : 32768);
                int bits = 0;
                while (std::abs(diff) >> bits)
                    bits++;
                put(bits, 5);
                put(diff < 0 ? diff - 1 : diff, bits);
            }
        put(0x7f, 7);
        out.push_back(0xff);
        out.push_back(0xd9);
        return out;
    }

    bool write_shot(const std::string &path, Scene scene, const Shot &shot)
    {
        const int w = scene.width, h = scene.height;
        scene.lamp += shot.lamp;
        const bool plain = shot.kind == Kind::mono || shot.kind == Kind::linear || shot.kind == Kind::scanner;
        const int samples = shot.kind == Kind::linear || shot.kind == Kind::scanner ? 3 : 1;
        const int range = kWhite - kBlack;
        const int top = kBlack + static_cast<int>(std::lround(shot.clip * range));
        std::vector<uint8_t> pixels(static_cast<size_t>(w) * static_cast<size_t>(h) * static_cast<size_t>(samples) * 2);
        std::mt19937 random(static_cast<unsigned>(std::lround(shot.exposure * 1000)));
        std::normal_distribution<double> normal;
        size_t at = 0;
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++)
                for (int s = 0; s < samples; s++)
                {
                    const int c = samples == 3 ? s : shot.kind == Kind::mono ? 0 : filter_at(shot.kind, x, y) % 3;
                    double v = scene.camera(c, x, y) * shot.exposure * range;
                    if (shot.electrons > 0)
                        v += std::sqrt(v * range / shot.electrons) * normal(random);
                    const int dn = std::min(top, std::max(0, kBlack + static_cast<int>(std::lround(std::min(v, 1e6)))));
                    pixels[at++] = static_cast<uint8_t>(dn & 255);
                    pixels[at++] = static_cast<uint8_t>(dn >> 8);
                }

        if (shot.packed)
            pixels = lossless_jpeg(pixels, w, h);

        Ifd main, exif;
        main.u32(0x00fe, 0);
        main.u32(0x0100, static_cast<uint32_t>(shot.claimed ? shot.claimed : w));
        main.u32(0x0101, static_cast<uint32_t>(shot.claimed ? shot.claimed : h));
        if (samples == 3)
            main.u16(0x0102, {16, 16, 16});
        else
            main.u16(0x0102, {16});
        main.u16(0x0103, {shot.packed ? 7 : 1});
        main.u16(0x0106, {shot.kind == Kind::scanner ? 2 : plain ? 34892 : 32803});
        // LibRaw reports "three channels, no mosaic, not a DNG" only for TIFF files of film
        // scanners, which it recognizes by these two names.
        main.text(0x010f, shot.kind == Kind::scanner ? "Nikon" : "Lightkiln");
        main.text(0x0110, shot.model);
        main.u32(0x0111, 0);
        main.u16(0x0112, {shot.orientation});
        main.u16(0x0115, {samples});
        main.u32(0x0116, static_cast<uint32_t>(h));
        main.u32(0x0117, static_cast<uint32_t>(pixels.size()));
        main.u16(0x011c, {1});
        main.text(0x0131, shot.kind == Kind::scanner ? "Nikon Scan 4" : "merge_job_test");
        main.text(0x0132, "2026:03:04 05:06:07");
        main.u32(0x8769, 0);
        if (shot.kind != Kind::scanner)
        {
            main.u8(0xc612, {1, 4, 0, 0});
            main.u8(0xc613, {1, 1, 0, 0});
            main.text(0xc614, "Lightkiln " + shot.model);
            if (samples == 3)
            {
                main.u16(0xc61a, {kBlack, kBlack, kBlack});
                main.u16(0xc61d, {shot.white, shot.white, shot.white});
            }
            else
            {
                main.u16(0xc61a, {kBlack});
                main.u16(0xc61d, {shot.white});
            }
            if (shot.kind == Kind::tall)
            {
                const double scale[2] = {1, 2};
                main.real(0xc61e, scale, 2, false);
            }
            if (shot.kind != Kind::mono)
            {
                main.real(0xc621, kCamera, 9, true);
                main.real(0xc628, kNeutral, 3, false);
                main.u16(0xc65a, {21});
            }
        }
        if (shot.kind == Kind::six)
        {
            main.u16(0x828d, {6, 6});
            std::vector<uint8_t> pattern;
            for (int i = 0; i < 36; i++)
                pattern.push_back(static_cast<uint8_t>(kSixBySix[i / 6][i % 6]));
            main.bytes(0x828e, 1, 36, pattern);
        }
        else if (!plain)
        {
            main.u16(0x828d, {2, 2});
            if (shot.kind == Kind::four)
            {
                main.u8(0x828e, {0, 1, 2, 3});
                main.u8(0xc616, {0, 1, 2, 3});
            }
            else
            {
                main.u8(0x828e, {0, 1, 1, 2});
                main.u8(0xc616, {0, 1, 2});
            }
            main.u16(0xc617, {1});
        }
        const double time[1] = {shot.shutter}, stop[1] = {5.6}, focal[1] = {35};
        exif.real(0x829a, time, 1, false);
        exif.real(0x829d, stop, 1, false);
        exif.u16(0x8827, {static_cast<int>(shot.iso)});
        exif.text(0x9003, "2026:03:04 05:06:07");
        exif.real(0x920a, focal, 1, false);

        const size_t exif_at = 8 + main.size(), pixels_at = exif_at + exif.size();
        main.set32(0x8769, static_cast<uint32_t>(exif_at));
        main.set32(0x0111, static_cast<uint32_t>(pixels_at));
        std::vector<uint8_t> out = {'I', 'I', 42, 0, 8, 0, 0, 0};
        main.write(out, 8);
        exif.write(out, exif_at);
        out.insert(out.end(), pixels.begin(), pixels.end());
        lightkiln::File f;
        return f.open(path.c_str(), lightkiln::File::Mode::create) && f.write_at(0, out.data(), out.size());
    }

    // ---- Read back ----
    struct Wide
    {
        int width = 0, height = 0;
        std::vector<float> rgb;
        float at(int c, int x, int y) const
        {
            return rgb[(static_cast<size_t>(y) * static_cast<size_t>(width) + static_cast<size_t>(x)) * 3 +
                       static_cast<size_t>(c)];
        }
    };

    bool read_wide(const std::string &path, Wide &out)
    {
        wide::FileBytes bytes;
        wide::Layout layout;
        if (!bytes.open(path.c_str()) || wide::probe(bytes, layout) != wide::Status::ok)
            return false;
        out.width = layout.width;
        out.height = layout.height;
        out.rgb.assign(static_cast<size_t>(layout.width) * static_cast<size_t>(layout.height) * 3, 0);
        return wide::read(bytes, layout, [&](int x, int y, int w, int h, const float *rgb) {
                   for (int r = 0; r < h; r++)
                       std::copy(rgb + static_cast<size_t>(r) * static_cast<size_t>(w) * 3,
                                 rgb + static_cast<size_t>(r + 1) * static_cast<size_t>(w) * 3,
                                 out.rgb.begin() + static_cast<std::ptrdiff_t>(
                                                       (static_cast<size_t>(y + r) * static_cast<size_t>(out.width) +
                                                        static_cast<size_t>(x)) *
                                                       3));
                   return true;
               }) == wide::Status::ok;
    }

    // Color and capture data that LibRaw reads from the header.
    struct Tags
    {
        bool ok = false;
        float rgb_cam[9] = {};
        float wb[3] = {};
        int flip = 0;
        float baseline = 0;
        float shutter = 0, aperture = 0, iso = 0, focal = 0;
        long long timestamp = 0;
        std::string make, model;
    };

    Tags read_tags(const std::string &path)
    {
        Tags t;
        // LibRaw is large, so keep it off the stack: a decode in the library already has one there.
        const std::unique_ptr<LibRaw> holder(new LibRaw);
        LibRaw &raw = *holder;
        if (raw.open_file(path.c_str()) != LIBRAW_SUCCESS)
            return t;
        const auto &d = raw.imgdata;
        float most = 0;
        for (int c = 0; c < 3; c++)
            most = std::max(most, d.color.cam_mul[c]);
        for (int c = 0; c < 3; c++)
        {
            t.wb[c] = most > 0 ? d.color.cam_mul[c] / most : 1;
            for (int k = 0; k < 3; k++)
                t.rgb_cam[c * 3 + k] = d.color.rgb_cam[c][k];
        }
        t.flip = d.sizes.flip;
        t.baseline = d.color.dng_levels.baseline_exposure;
        t.shutter = d.other.shutter;
        t.aperture = d.other.aperture;
        t.iso = d.other.iso_speed;
        t.focal = d.other.focal_len;
        t.timestamp = static_cast<long long>(d.other.timestamp);
        t.make = d.idata.make;
        t.model = d.idata.model;
        t.ok = true;
        return t;
    }

    const uint8_t *lut()
    {
        static std::vector<uint8_t> table;
        if (table.empty())
        {
            table.resize(65536);
            for (int i = 0; i < 65536; i++)
            {
                const double v = i / 65535.0;
                const double e = v <= 0.0031308 ? 12.92 * v : 1.055 * std::pow(v, 1 / 2.4) - 0.055;
                table[static_cast<size_t>(i)] = static_cast<uint8_t>(std::lround(255 * e));
            }
        }
        return table.data();
    }

    // Wide-range file → 8 bits by the usual algorithm: × 2^BaselineExposure, white balance
    // (smallest multiplier = 1), clip to full scale, camera → sRGB, table. Without rotation.
    std::vector<uint8_t> first_look(const Wide &image, const Tags &tags)
    {
        std::vector<uint8_t> out(image.rgb.size());
        const float gain = std::pow(2.0f, tags.baseline);
        const float least = std::min(tags.wb[0], std::min(tags.wb[1], tags.wb[2]));
        const size_t n = image.rgb.size() / 3;
        for (size_t i = 0; i < n; i++)
        {
            float v[3];
            for (size_t c = 0; c < 3; c++)
                v[c] = std::floor(std::min(65535.0f, image.rgb[i * 3 + c] * gain * tags.wb[c] / least * 65535.0f));
            for (size_t c = 0; c < 3; c++)
            {
                const float s =
                    tags.rgb_cam[c * 3] * v[0] + tags.rgb_cam[c * 3 + 1] * v[1] + tags.rgb_cam[c * 3 + 2] * v[2];
                out[i * 3 + c] = lut()[static_cast<size_t>(std::min(65535, std::max(0, static_cast<int>(s))))];
            }
        }
        return out;
    }

    // Pixel of the unrotated image for (row, col) of the rotated one.
    void unrotate(int flip, int w, int h, int row, int col, int &x, int &y)
    {
        if (flip & 4)
            std::swap(row, col);
        if (flip & 2)
            row = h - 1 - row;
        if (flip & 1)
            col = w - 1 - col;
        x = col;
        y = row;
    }

    // ---- Process a set of photos ----
    struct Group
    {
        std::vector<std::string> inputs, temps;
        std::vector<LightkilnMergeFrame *> frames;
        std::vector<LightkilnMergeInfo> infos;
        std::string output;
        LightkilnMergePlan plan;
        LightkilnMergeResult result;
        int halvings = 0;

        ~Group() { clear(); }
        void clear()
        {
            for (LightkilnMergeFrame *f : frames)
                lightkiln_merge_frame_free(f);
            frames.clear();
            for (const std::string &p : inputs)
                lightkiln::File::remove(p.c_str());
            inputs.clear();
            if (!output.empty())
                lightkiln::File::remove(output.c_str());
        }
    };

    // Writes the files and decodes them. Returns how many were decoded.
    int prepare(Group &g, const std::string &name, const Scene &scene, const std::vector<Shot> &shots)
    {
        g.output = temp_path(name + "-out.dng");
        for (size_t i = 0; i < shots.size(); i++)
        {
            const std::string path = temp_path(name + "-" + std::to_string(i) + ".dng");
            const std::string temp = temp_path(name + "-" + std::to_string(i) + ".tmp");
            CHECK(write_shot(path, scene, shots[i]));
            g.inputs.push_back(path);
            g.temps.push_back(temp);
            LightkilnMergeInfo info;
            LightkilnMergeProgress progress = {0, 0, 0, 0};
            LightkilnMergeFrame *frame = lightkiln_merge_decode(path.c_str(), temp.c_str(), nullptr, &progress, &info);
            g.infos.push_back(info);
            if (!frame)
            {
                std::fprintf(stderr, "     decode %s: %d %s\n", path.c_str(), info.error_code, info.error_message);
                CHECK(!exists(temp));
                continue;
            }
            CHECK(progress.stage == LIGHTKILN_MERGE_STAGE_STORE);
            CHECK(progress.done == scene.height);
            CHECK(exists(temp));
            g.frames.push_back(frame);
        }
        return static_cast<int>(g.frames.size());
    }

    int32_t merge(Group &g, int deghost, int threads, const double *matrices = nullptr)
    {
        LightkilnMergeProgress progress = {0, 0, 0, 0};
        const int32_t code = lightkiln_merge_run(g.frames.data(), static_cast<int32_t>(g.frames.size()), matrices, deghost,
                                             threads, g.output.c_str(), nullptr, &progress, &g.result);
        if (code == 0)
        {
            CHECK(progress.stage == LIGHTKILN_MERGE_STAGE_FINISH);
            double least = 1;
            for (size_t i = 0; i < g.frames.size(); i++)
                least = std::min(least, g.result.exposure[i]);
            g.halvings = std::max(0, static_cast<int>(std::ceil(std::log2(1 / least) - 1e-9)));
        }
        else
            std::fprintf(stderr, "     merge: %d %s\n", code, g.result.error_message);
        return code;
    }

    struct Error
    {
        double worst = 0, mean = 0;
        size_t count = 0;
    };

    // Relative error of the values read back (multiplied by 2ⁿ again) against the true ones.
    // Ignores pixels within margin of the edge. full: full scale used by LibRaw ÷ full scale used
    // to make the data.
    Error against_truth(const Wide &image, const Scene &scene, int halvings, int margin, double full = 1)
    {
        Error e;
        const double gain = std::ldexp(1.0, halvings) * full;
        for (int y = margin; y < image.height - margin; y++)
            for (int x = margin; x < image.width - margin; x++)
                for (int c = 0; c < 3; c++)
                {
                    const double truth = scene.camera(c, x, y);
                    const double diff = std::fabs(image.at(c, x, y) * gain - truth) / (truth + 1e-3);
                    e.worst = std::max(e.worst, diff);
                    e.mean += diff;
                    e.count++;
                }
        e.mean /= static_cast<double>(std::max<size_t>(1, e.count));
        return e;
    }

    // Compares the first view of the merged file with the usual 8-bit decode of the reference. Only
    // where the reference is not clipped (at least 12 pixels away from clipping).
    Error against_reference(const Group &g, const Scene &scene, const Shot &reference, const Wide &image,
                            const Tags &tags)
    {
        Error e;
        const int w = image.width, h = image.height;
        const std::vector<uint8_t> ours = first_look(image, tags);
        LightkilnDecodeResult *decoded =
            lightkiln_decode_rgba8(g.inputs[static_cast<size_t>(g.result.reference)].c_str(), 1, lut(), nullptr);
        CHECK(decoded && decoded->error_code == 0);
        if (!decoded || decoded->error_code != 0)
            return e;
        const int flip = decoded->orientation;
        CHECK(decoded->width == ((flip & 4) ? h : w));
        CHECK(decoded->height == ((flip & 4) ? w : h));
        // Clipped cells.
        const int cw = (w + 15) / 16, ch = (h + 15) / 16;
        std::vector<uint8_t> clipped(static_cast<size_t>(cw) * static_cast<size_t>(ch), 0);
        const double least = *std::min_element(kNeutral, kNeutral + 3);
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++)
                for (int c = 0; c < 3; c++)
                {
                    const double v = scene.camera(c, x, y) * reference.exposure;
                    const double balanced = scene.gray ? v : v / kNeutral[c] * least;
                    if (v > 0.9 * reference.clip || balanced > 0.9)
                        clipped[static_cast<size_t>(y / 16) * static_cast<size_t>(cw) + static_cast<size_t>(x / 16)] =
                            1;
                }
        for (int row = 0; row < decoded->height; row++)
            for (int col = 0; col < decoded->width; col++)
            {
                int x, y;
                unrotate(flip, w, h, row, col, x, y);
                bool near_clip = false;
                for (int dy = -1; dy <= 1; dy++)
                    for (int dx = -1; dx <= 1; dx++)
                    {
                        const int cx = x / 16 + dx, cy = y / 16 + dy;
                        if (cx >= 0 && cy >= 0 && cx < cw && cy < ch)
                            near_clip =
                                near_clip ||
                                clipped[static_cast<size_t>(cy) * static_cast<size_t>(cw) + static_cast<size_t>(cx)];
                    }
                if (near_clip)
                    continue;
                const uint8_t *a =
                    decoded->pixels +
                    (static_cast<size_t>(row) * static_cast<size_t>(decoded->width) + static_cast<size_t>(col)) * 4;
                const uint8_t *b =
                    ours.data() + (static_cast<size_t>(y) * static_cast<size_t>(w) + static_cast<size_t>(x)) * 3;
                for (int c = 0; c < 3; c++)
                {
                    const double diff = std::abs(static_cast<int>(a[c]) - static_cast<int>(b[c]));
                    e.worst = std::max(e.worst, diff);
                    e.mean += diff;
                    e.count++;
                }
            }
        e.mean /= static_cast<double>(std::max<size_t>(1, e.count));
        lightkiln_free_result(decoded);
        return e;
    }

    std::vector<Shot> bracket(Kind kind, std::initializer_list<double> exposures, int orientation = 1)
    {
        std::vector<Shot> shots;
        for (double t : exposures)
        {
            Shot s;
            s.kind = kind;
            s.exposure = t;
            s.shutter = 0.01 * t;
            s.orientation = orientation;
            shots.push_back(s);
        }
        return shots;
    }

    const char *name_of(Kind kind)
    {
        switch (kind)
        {
        case Kind::bayer:
            return "2x2";
        case Kind::six:
            return "6x6";
        case Kind::mono:
            return "mono";
        case Kind::linear:
            return "linear";
        default:
            return "other";
        }
    }

    // Compares the preview in the merged file with the usual decode of the reference, reduced to
    // the same size by area averaging in linear light. count = 0 when the size is not tw × th. tint
    // and lines: largest distance from gray in levels, and number of pixels, in the band with dark
    // lines.
    Error preview_against_usual(const Group &g, const Scene &scene, int tw, int th, double *tint = nullptr,
                                size_t *lines = nullptr)
    {
        Error e;
        const std::unique_ptr<LibRaw> holder(new LibRaw);
        LibRaw &raw = *holder;
        CHECK(raw.open_file(g.output.c_str()) == LIBRAW_SUCCESS);
        CHECK(raw.unpack_thumb() == LIBRAW_SUCCESS);
        const auto &thumb = raw.imgdata.thumbnail;
        CHECK(thumb.tformat == LIBRAW_THUMBNAIL_BITMAP);
        CHECK(thumb.twidth == tw && thumb.theight == th);
        CHECK(thumb.tcolors == 3 && thumb.tlength == static_cast<unsigned>(tw) * static_cast<unsigned>(th) * 3u);
        if (thumb.tformat != LIBRAW_THUMBNAIL_BITMAP || thumb.twidth != tw || thumb.theight != th)
            return e;
        LightkilnDecodeResult *decoded =
            lightkiln_decode_rgba8(g.inputs[static_cast<size_t>(g.result.reference)].c_str(), 1, lut(), nullptr);
        CHECK(decoded && decoded->error_code == 0);
        if (!decoded || decoded->error_code != 0)
            return e;
        std::vector<double> to_linear(256);
        for (int i = 0; i < 256; i++)
        {
            const double v = i / 255.0;
            to_linear[static_cast<size_t>(i)] = v <= 0.04045 ? v / 12.92 : std::pow((v + 0.055) / 1.055, 2.4);
        }
        const size_t sw = static_cast<size_t>(scene.width);
        const double sx = static_cast<double>(scene.width) / tw, sy = static_cast<double>(scene.height) / th;
        for (int y = 1; y < th - 1; y++)
            for (int x = 1; x < tw - 1; x++)
            {
                const double left = x * sx, right = (x + 1) * sx, top = y * sy, bottom = (y + 1) * sy;
                double sum[3] = {0, 0, 0}, area = 0;
                for (int fy = static_cast<int>(top); fy < bottom; fy++)
                    for (int fx = static_cast<int>(left); fx < right; fx++)
                    {
                        const double a = (std::min<double>(fx + 1, right) - std::max<double>(fx, left)) *
                                         (std::min<double>(fy + 1, bottom) - std::max<double>(fy, top));
                        const uint8_t *p =
                            decoded->pixels + (static_cast<size_t>(fy) * sw + static_cast<size_t>(fx)) * 4;
                        for (size_t c = 0; c < 3; c++)
                            sum[c] += a * to_linear[p[c]];
                        area += a;
                    }
                const uint8_t *ours =
                    reinterpret_cast<const uint8_t *>(thumb.thumb) +
                    (static_cast<size_t>(y) * static_cast<size_t>(tw) + static_cast<size_t>(x)) * 3;
                for (size_t c = 0; c < 3; c++)
                {
                    const double v = sum[c] / area;
                    const double diff =
                        std::fabs(255 * (v <= 0.0031308 ? 12.92 * v : 1.055 * std::pow(v, 1 / 2.4) - 0.055) - ours[c]);
                    e.worst = std::max(e.worst, diff);
                    e.mean += diff;
                    e.count++;
                }
                if (tint && lines && scene.in_fence(left - 1) && scene.in_fence(right + 1))
                {
                    *tint = std::max(*tint, std::fabs(static_cast<double>(ours[0]) - ours[1]));
                    *tint = std::max(*tint, std::fabs(static_cast<double>(ours[2]) - ours[1]));
                    (*lines)++;
                }
            }
        e.mean /= static_cast<double>(std::max<size_t>(1, e.count));
        lightkiln_free_result(decoded);
        return e;
    }

    // The wide image for rendering equals the values in the file after the same computation,
    // upright.
    void check_wide_image(const Group &g, const Wide &image, const Tags &tags)
    {
        const auto free_result = [](LightkilnDecodeResult *r) { lightkiln_free_result(r); };
        using Result = std::unique_ptr<LightkilnDecodeResult, decltype(free_result)>;
        const Result meta(lightkiln_read_metadata(g.output.c_str()), free_result);
        const Result source(lightkiln_read_metadata(g.inputs[0].c_str()), free_result);
        CHECK(meta && meta->wide == 1);
        CHECK(source && source->wide == 0);
        const Result r(lightkiln_decode_rgba8(g.output.c_str(), 0, lut(), nullptr), free_result);
        CHECK(r && r->error_code == 0);
        if (!meta || !r || r->error_code != 0)
            return;
        const int width = tags.flip & 4 ? image.height : image.width, height = tags.flip & 4 ? image.width : image.height;
        CHECK(r->width == width && r->height == height);
        CHECK(r->s0_width == width && r->s0_height == height);
        CHECK(meta->s0_width == width && meta->s0_height == height);
        CHECK(r->wide == 1 && r->channels == 8 && r->bits_per_channel == 8);
        CHECK(std::string(r->camera_model) == tags.model);
        CHECK(std::string(r->description).find(", floating point") != std::string::npos);
        const double gain = std::pow(2.0, tags.baseline);
        const float least = std::min(tags.wb[0], std::min(tags.wb[1], tags.wb[2]));
        const auto perceptual = [](double v) {
            return v <= 0.0031308 ? 12.92 * v : 1.055 * std::pow(v, 1 / 2.4) - 0.055;
        };
        double worst = 0, most = 0;
        for (int y = 0; y < height; y++)
            for (int x = 0; x < width; x++)
            {
                int fx = 0, fy = 0;
                unrotate(tags.flip, image.width, image.height, y, x, fx, fy);
                const float *in =
                    &image.rgb[(static_cast<size_t>(fy) * static_cast<size_t>(image.width) + static_cast<size_t>(fx)) * 3];
                const uint8_t *out = r->pixels + (static_cast<size_t>(y) * static_cast<size_t>(width) + static_cast<size_t>(x)) * 8;
                for (int c = 0; c < 3; c++)
                {
                    double v = 0;
                    for (int k = 0; k < 3; k++)
                        v += tags.rgb_cam[c * 3 + k] * gain * tags.wb[k] / least * in[k];
                    const double expected =
                        std::min(1.0, std::max(0.0, perceptual(v) / perceptual(16))) * 65535;
                    most = std::max(most, expected);
                    worst = std::max(worst, std::fabs(expected - (out[c] * 256 + out[4 + c])));
                }
            }
        std::printf("   wide image: worst %.2f of 65535, brightest %.0f\n", worst, most);
        CHECK_OP(worst, <, 1);
        CHECK_OP(most, >, 20000);
        LightkilnCancel *token = lightkiln_cancel_new();
        lightkiln_cancel_request(token);
        const Result stopped(lightkiln_decode_rgba8(g.output.c_str(), 0, lut(), token), free_result);
        CHECK(stopped && stopped->error_code == LIGHTKILN_ERR_CANCELLED && !stopped->pixels);
        lightkiln_cancel_free(token);
        CHECK(lightkiln::File::remove(g.output.c_str()));
        const Result gone(lightkiln_decode_rgba8(g.output.c_str(), 0, lut(), nullptr), free_result);
        CHECK(gone && gone->error_code != 0 && !gone->pixels);
    }

    // ---- Checks ----
    void test_layout()
    {
        SECTION("struct sizes");
        CHECK(lightkiln_merge_sizeof(0) == static_cast<int32_t>(sizeof(LightkilnMergeInfo)));
        CHECK(lightkiln_merge_sizeof(1) == static_cast<int32_t>(sizeof(LightkilnMergeProgress)));
        CHECK(lightkiln_merge_sizeof(2) == static_cast<int32_t>(sizeof(LightkilnMergePlan)));
        CHECK(lightkiln_merge_sizeof(3) == static_cast<int32_t>(sizeof(LightkilnMergeResult)));
        CHECK(lightkiln_merge_sizeof(4) == 0);
        CHECK_OP(lightkiln_free_space(temp_path("").substr(0, temp_path("").rfind('/')).c_str()), >, 0);
        CHECK(lightkiln_free_space(temp_path("no-such-folder/deeper").c_str()) == -1);
        CHECK(lightkiln_free_space(nullptr) == -1);
        CHECK(sizeof(LightkilnMergeInfo) == 560);
        CHECK(sizeof(LightkilnMergeProgress) == 16);
        CHECK(sizeof(LightkilnMergePlan) == 376);
        CHECK(sizeof(LightkilnMergeResult) == 1944);
    }

    // Four kinds of input: camera values match the true ones, exposure ratios are exact, the first
    // view and the colors read back equal those of the reference, and the preview is the reduced
    // reference.
    void test_kinds()
    {
        for (Kind kind : {Kind::bayer, Kind::six, Kind::mono, Kind::linear})
        {
            SECTION((std::string("from RAW: ") + name_of(kind)).c_str());
            Scene scene;
            scene.width = 770;
            scene.height = 558;
            scene.sun = 3.0;
            scene.gray = kind == Kind::mono;
            // The shutter speed in the capture data is wrong by 6% on purpose: exposure ratios must
            // come from the pixels.
            std::vector<Shot> shots = bracket(kind, {4.13, 1.0, 0.2437});
            shots[0].shutter = 0.04;
            shots[2].shutter = 0.0025;
            Group g;
            CHECK(prepare(g, name_of(kind), scene, shots) == 3);
            if (g.frames.size() != 3)
                continue;
            const LightkilnMergeInfo &info = g.infos[1];
            CHECK(info.kind == (kind == Kind::mono     ? LIGHTKILN_MERGE_KIND_MONO
                                : kind == Kind::linear ? LIGHTKILN_MERGE_KIND_LINEAR
                                                       : LIGHTKILN_MERGE_KIND_MOSAIC));
            CHECK(info.width == scene.width && info.height == scene.height);
            CHECK(info.flip == 0);
            CHECK_OP(std::fabs(info.shutter - 0.01), <, 1e-6);
            CHECK_OP(std::fabs(info.aperture - 5.6), <, 1e-4);
            CHECK(info.iso == 200);
            CHECK(std::string(info.make) == "Lightkiln" && std::string(info.model) == "Synthetic");
            CHECK((info.pattern != 0) == (kind == Kind::bayer || kind == Kind::six));

            CHECK(lightkiln_merge_plan(g.frames.data(), 3, &g.plan) == 0);
            CHECK(g.plan.reference == 1);
            CHECK_OP(std::fabs(g.plan.exposure[0] / 4.13 - 1), <, 0.003);
            CHECK_OP(std::fabs(g.plan.exposure[2] / 0.2437 - 1), <, 0.003);
            CHECK(g.plan.exposure[1] == 1);
            CHECK(g.plan.measured[0] == 1 && g.plan.measured[1] == 1 && g.plan.measured[2] == 1);

            // DNGs with three channels have a black level per channel, which LibRaw does not
            // subtract from the full scale, also in a normal decode. The full scale is kWhite while
            // the data ends at kWhite − kBlack, and a normal decode tightens it to the data.
            const double full = kind == Kind::linear ? static_cast<double>(kWhite) / (kWhite - kBlack) : 1.0;
            const double baseline = 3 + std::log2(full);
            CHECK(merge(g, 2, 3) == 0);
            CHECK(g.result.reference == 1);
            CHECK_OP(std::fabs(g.result.exposure[0] / 4.13 - 1), <, 0.003);
            CHECK_OP(std::fabs(g.result.exposure[2] / 0.2437 - 1), <, 0.003);
            CHECK(g.halvings == 3);
            CHECK_OP(std::fabs(g.result.baseline_exposure - baseline), <, 1e-9);
            CHECK_OP(g.result.moved_share, <, 0.001);
            CHECK(g.result.deghost_dropped == 0);
            uint64_t counted = 0;
            for (uint64_t n : g.result.histogram)
                counted += n;
            CHECK(counted > 0);
            for (const std::string &temp : g.temps)
                CHECK(exists(temp));

            Wide image;
            CHECK(read_wide(g.output, image));
            if (image.rgb.empty())
                continue;
            CHECK(image.width == scene.width && image.height == scene.height);
            const Error truth = against_truth(image, scene, g.halvings, 16, full);
            std::printf("   truth: worst %.3f %%, mean %.4f %%\n", 100 * truth.worst, 100 * truth.mean);
            CHECK_OP(truth.worst, <, kind == Kind::bayer || kind == Kind::six ? 0.015 : 0.005);
            CHECK_OP(truth.mean, <, 0.001);

            const Tags source = read_tags(g.inputs[1]), tags = read_tags(g.output);
            CHECK(source.ok && tags.ok);
            double matrix = 0, balance = 0;
            for (int i = 0; i < 9; i++)
                matrix = std::max(matrix, static_cast<double>(std::fabs(tags.rgb_cam[i] - source.rgb_cam[i])));
            for (int c = 0; c < 3; c++)
                balance = std::max(
                    balance, static_cast<double>(std::fabs(tags.wb[c] - (kind == Kind::mono ? 1.0f : source.wb[c]))));
            std::printf("   read back: rgb_cam off by %.2e, white balance off by %.2e\n", matrix, balance);
            CHECK_OP(matrix, <, 1e-4);
            CHECK_OP(balance, <, 1e-4);
            if (kind == Kind::mono)
            {
                bool same = true;
                for (size_t i = 0; i < image.rgb.size(); i += 3)
                    same = same && image.rgb[i] == image.rgb[i + 1] && image.rgb[i] == image.rgb[i + 2];
                CHECK(same);
                for (int i = 0; i < 9; i++)
                    CHECK_OP(std::fabs(tags.rgb_cam[i] - (i % 4 == 0 ? 1.0f : 0.0f)), <, 1e-6);
            }
            CHECK(tags.flip == 0);
            CHECK_OP(std::fabs(tags.baseline - baseline), <, 1e-6);
            CHECK_OP(std::fabs(tags.shutter - 0.01), <, 1e-6);
            CHECK_OP(std::fabs(tags.aperture - 5.6), <, 1e-4);
            CHECK(tags.iso == 200 && tags.focal == 35);
            CHECK(tags.timestamp == source.timestamp);
            CHECK(tags.make == "Lightkiln" && tags.model == "Synthetic");

            const Error look = against_reference(g, scene, shots[1], image, tags);
            std::printf("   first look: worst %.0f levels, mean %.4f levels over %zu samples\n", look.worst, look.mean,
                        look.count);
            CHECK(look.count > 100000);
            CHECK_OP(look.worst, <=, 2);
            CHECK_OP(look.mean, <, 0.2);

            const Error small = preview_against_usual(g, scene, (scene.width + 3) / 4, (scene.height + 3) / 4);
            std::printf("   preview: worst %.1f levels, mean %.2f levels over %zu samples\n", small.worst, small.mean,
                        small.count);
            CHECK(small.count > 50000);
            CHECK_OP(small.worst, <, 9);
            CHECK_OP(small.mean, <, 1);

            for (LightkilnMergeFrame *f : g.frames)
                lightkiln_merge_frame_free(f);
            g.frames.clear();
            for (const std::string &temp : g.temps)
                CHECK(!exists(temp));
            check_wide_image(g, image, tags);
        }
    }

    // The extracted preview is upright, while the one stored in the file is not rotated.
    void check_upright_thumb(const Group &g, int flip)
    {
        const std::unique_ptr<LibRaw> raw(new LibRaw);
        CHECK(raw->open_file(g.output.c_str()) == LIBRAW_SUCCESS);
        CHECK(raw->unpack_thumb() == LIBRAW_SUCCESS);
        const auto &stored = raw->imgdata.thumbnail;
        const int w = stored.twidth, h = stored.theight;
        CHECK(w > h);
        LightkilnDecodeResult *thumb = lightkiln_extract_thumb(g.output.c_str());
        CHECK(thumb && thumb->error_code == 0 && thumb->thumb_format == 0);
        CHECK(thumb->width == (flip & 4 ? h : w));
        CHECK(thumb->height == (flip & 4 ? w : h));
        CHECK(thumb->pixels_size == static_cast<size_t>(w) * static_cast<size_t>(h) * 3 && stored.tlength == thumb->pixels_size);
        size_t wrong = 0;
        for (int row = 0; row < thumb->height; row++)
            for (int col = 0; col < thumb->width; col++)
            {
                int x, y;
                unrotate(flip, w, h, row, col, x, y);
                const size_t from = static_cast<size_t>(y * w + x) * 3, to = static_cast<size_t>(row * thumb->width + col) * 3;
                wrong += std::memcmp(thumb->pixels + to, stored.thumb + from, 3) != 0;
            }
        CHECK(wrong == 0);
        lightkiln_free_result(thumb);
    }

    // Orientation flags 0, 3, 5 and 6. When the data of the reference does not reach full scale, a
    // normal decode brightens it, and BaselineExposure must follow.
    void test_orientation()
    {
        const int orientations[4] = {1, 3, 8, 6}, flips[4] = {0, 3, 5, 6};
        for (int i = 0; i < 4; i++)
        {
            SECTION(("orientation: flip " + std::to_string(flips[i])).c_str());
            Scene scene;
            scene.width = 706;
            scene.height = 538;
            scene.level = 0.62;
            Group g;
            const std::vector<Shot> shots = bracket(i % 2 ? Kind::six : Kind::bayer, {1.0, 0.27, 3.7}, orientations[i]);
            CHECK(prepare(g, "turn" + std::to_string(i), scene, shots) == 3);
            if (g.frames.size() != 3)
                continue;
            CHECK(g.infos[0].flip == flips[i]);
            CHECK(g.infos[0].width == scene.width && g.infos[0].height == scene.height);
            CHECK(merge(g, 0, 2) == 0);
            CHECK(g.result.reference == 0);
            CHECK(g.halvings == 2);
            // The brightest part of the reference is at 0.75–1 of the full scale.
            CHECK_OP(g.result.baseline_exposure, >, 2.01);
            CHECK_OP(g.result.baseline_exposure, <, 2.4);
            Wide image;
            CHECK(read_wide(g.output, image));
            if (image.rgb.empty())
                continue;
            const Tags tags = read_tags(g.output);
            CHECK(tags.flip == flips[i]);
            const Error truth = against_truth(image, scene, g.halvings, 16);
            CHECK_OP(truth.worst, <, 0.015);
            const Error look = against_reference(g, scene, shots[0], image, tags);
            std::printf("   baseline %.4f; first look: worst %.0f levels, mean %.4f levels\n",
                        g.result.baseline_exposure, look.worst, look.mean);
            CHECK(look.count > 100000);
            CHECK_OP(look.worst, <=, 2);
            CHECK_OP(look.mean, <, 0.2);
            check_upright_thumb(g, flips[i]);
            check_wide_image(g, image, tags);
        }
    }

    // The sensor clips below the nominal full scale: this must be measured on the longest frame, or
    // highlights are wrong.
    void test_saturation()
    {
        SECTION("saturation line below the nominal white");
        Scene scene;
        scene.width = 770;
        scene.height = 558;
        scene.sun = 3.0;
        std::vector<Shot> shots = bracket(Kind::bayer, {0.25, 1.0, 4.0});
        for (Shot &s : shots)
            s.clip = 0.9;
        Group g;
        CHECK(prepare(g, "clip", scene, shots) == 3);
        if (g.frames.size() != 3)
            return;
        CHECK(merge(g, 0, 2) == 0);
        CHECK(g.result.reference == 1);
        CHECK_OP(std::fabs(g.result.exposure[0] / 0.25 - 1), <, 0.003);
        CHECK_OP(std::fabs(g.result.exposure[2] / 4.0 - 1), <, 0.003);
        Wide image;
        CHECK(read_wide(g.output, image));
        if (image.rgb.empty())
            return;
        const Error truth = against_truth(image, scene, g.halvings, 16);
        std::printf("   truth: worst %.3f %%, mean %.4f %%\n", 100 * truth.worst, 100 * truth.mean);
        CHECK_OP(truth.worst, <, 0.015);
        CHECK_OP(truth.mean, <, 0.001);
    }

    // Too far apart, without pixels usable in both: this pair uses the capture data.
    void test_far_apart()
    {
        SECTION("exposures too far apart to measure");
        Scene scene;
        scene.width = 610;
        scene.height = 422;
        scene.level = 0.03;
        Group g;
        std::vector<Shot> shots = bracket(Kind::bayer, {1.0, 30.0});
        CHECK(prepare(g, "far", scene, shots) == 2);
        if (g.frames.size() != 2)
            return;
        CHECK(lightkiln_merge_plan(g.frames.data(), 2, &g.plan) == 0);
        CHECK(g.plan.reference == 0);
        CHECK(g.plan.measured[0] == 1 && g.plan.measured[1] == 0);
        CHECK_OP(std::fabs(g.plan.exposure[1] / 30.0 - 1), <, 1e-5);
    }

    // Long narrow image: preview and alignment images must both be reduced, and LibRaw finds the
    // preview in IFD0.
    void test_small_images()
    {
        SECTION("preview and alignment images");
        Scene scene;
        scene.width = 4212;
        scene.height = 330;
        scene.sun = 3.0;
        const std::vector<Shot> shots = bracket(Kind::bayer, {4.0, 1.0, 0.25});
        Group g;
        CHECK(prepare(g, "strip", scene, shots) == 3);
        if (g.frames.size() != 3)
            return;
        CHECK(merge(g, 2, 4) == 0);

        // Gray images: equal in all three frames after dividing by the exposure (where not
        // clipped), and at the true positions.
        for (int level = 0; level < 2; level++)
        {
            int32_t gw = 0, gh = 0;
            CHECK(lightkiln_merge_gray_size(g.frames[0], level, &gw, &gh) == 0);
            CHECK(gw == (level == 0 ? 2400 : 600));
            CHECK(gh == (level == 0 ? 188 : 47));
            std::vector<uint8_t> gray[3];
            for (size_t i = 0; i < 3; i++)
            {
                gray[i].assign(static_cast<size_t>(gw) * static_cast<size_t>(gh), 0);
                CHECK(lightkiln_merge_gray(g.frames[i], level, static_cast<float>(1 / g.result.exposure[i]),
                                       gray[i].data()) == 0);
            }
            const double ratio_x = static_cast<double>(scene.width) / gw,
                         ratio_y = static_cast<double>(scene.height) / gh;
            double between = 0, truth = 0;
            size_t n = 0;
            for (int y = 2; y < gh - 2; y++)
                for (int x = 2; x < gw - 2; x++)
                {
                    const double fx = x * ratio_x + (ratio_x - 1) / 2, fy = y * ratio_y + (ratio_y - 1) / 2;
                    double lum = 0;
                    for (int c = 0; c < 3; c++)
                        lum += (c == 1 ? 0.5 : 0.25) * scene.balanced(c, fx, fy);
                    // Skip areas clipped in the longest frame.
                    if (lum * 4.0 > 0.6)
                        continue;
                    const size_t at = static_cast<size_t>(y) * static_cast<size_t>(gw) + static_cast<size_t>(x);
                    const double e = lum <= 0.0031308 ? 12.92 * lum : 1.055 * std::pow(lum, 1 / 2.4) - 0.055;
                    truth = std::max(truth, std::fabs(gray[1][at] - 255 * e));
                    between = std::max(between, std::fabs(static_cast<double>(gray[0][at]) - gray[1][at]));
                    between = std::max(between, std::fabs(static_cast<double>(gray[2][at]) - gray[1][at]));
                    n++;
                }
            std::printf("   gray level %d: %d x %d, off the truth by %.2f levels, between frames %.0f levels\n", level,
                        gw, gh, truth, between);
            CHECK(n > 1000);
            CHECK_OP(truth, <, 2.5);
            CHECK_OP(between, <=, 2);
        }
        CHECK(lightkiln_merge_gray_size(g.frames[0], 2, nullptr, nullptr) != 0);

        // LibRaw finds the preview in IFD0. It has the right size and shows the reduced first view
        // of the reference.
        const Error e = preview_against_usual(g, scene, 1024, 81);
        std::printf("   preview against the usual decode: worst %.1f levels, mean %.2f levels\n", e.worst, e.mean);
        CHECK(e.count > 200000);
        CHECK_OP(e.mean, <, 0.5);
        CHECK_OP(e.worst, <, 9);
    }

    // Thin dark lines in front of clipped highlights: no color shift in the preview, which matches
    // the reduced normal decode.
    void test_preview_fine_detail()
    {
        SECTION("preview: dark lines against a blown sky");
        Scene scene;
        scene.width = 1640;
        scene.height = 328;
        scene.fence = 3.0;
        const std::vector<Shot> shots = bracket(Kind::bayer, {4.0, 1.0, 0.25});
        Group g;
        CHECK(prepare(g, "fence", scene, shots) == 3);
        if (g.frames.size() != 3)
            return;
        CHECK(merge(g, 2, 4) == 0);
        double tint = 0;
        size_t lines = 0;
        const Error e = preview_against_usual(g, scene, 410, 82, &tint, &lines);
        std::printf("   worst %.1f levels, mean %.2f levels; among the lines: %zu pixels, farthest from gray %.0f levels\n",
                    e.worst, e.mean, lines, tint);
        CHECK(e.count > 90000);
        CHECK_OP(e.mean, <, 1.0);
        // At the edges of the lines, the interpolation of a normal decode mixes bright and dark a
        // little.
        CHECK_OP(e.worst, <, 40);
        CHECK(lines > 5000);
        CHECK_OP(tint, <=, 2);
    }

    // Thin dark lines in front of highlights that are clipped even in the shortest frame, in some
    // channels or in all: no color shift anywhere in the merge.
    void test_blown_fine_detail()
    {
        for (const double fence : {3.0, 10.0})
        {
            SECTION(("dark lines against a sky blown in every shot: " + std::to_string(static_cast<int>(fence))).c_str());
            Scene scene;
            scene.width = 1640;
            scene.height = 328;
            scene.fence = fence;
            Group g;
            CHECK(prepare(g, "blown", scene, bracket(Kind::bayer, {1.0, 0.5})) == 2);
            if (g.frames.size() != 2)
                return;
            CHECK(merge(g, 0, 4) == 0);
            Wide image;
            CHECK(read_wide(g.output, image));
            const Tags tags = read_tags(g.output);
            double tint = 0, sky = 0;
            for (int y = 24; y < image.height - 24; y++)
                for (int x = 0; x < image.width; x++)
                {
                    if (!scene.in_fence(x - 16) || !scene.in_fence(x + 16))
                        continue;
                    const double green = image.at(1, x, y) * tags.wb[1];
                    sky = std::max(sky, green);
                    for (int c = 0; c < 3; c += 2)
                        tint = std::max(tint, std::fabs(image.at(c, x, y) * tags.wb[c] - green));
                }
            std::printf("   farthest from gray %.4f of the sky\n", tint / sky);
            CHECK_OP(tint / sky, <, 0.005);
        }
    }

    // A lamp clipped even in the shortest frame: no ring of colored dots at its edge.
    void test_blown_lamp()
    {
        SECTION("the rim of a lamp blown in every shot");
        Scene scene;
        scene.width = 1640;
        scene.height = 820;
        scene.lamp = 4.0;
        Group g;
        CHECK(prepare(g, "lamp", scene, bracket(Kind::bayer, {1.0, 0.5})) == 2);
        if (g.frames.size() != 2)
            return;
        CHECK(merge(g, 0, 4) == 0);
        Wide image;
        CHECK(read_wide(g.output, image));
        const Tags tags = read_tags(g.output);
        double worst = 1;
        for (int y = 24; y < image.height - 24; y++)
            for (int x = image.width * 2 / 5; x < image.width * 4 / 5; x++)
            {
                const double r = image.at(0, x, y) * tags.wb[0], n = image.at(1, x, y) * tags.wb[1],
                             b = image.at(2, x, y) * tags.wb[2];
                worst = std::min(worst, std::min({r, n, b}) / std::max({r, n, b}));
            }
        std::printf("   weakest channel %.2f of the strongest\n", worst);
        CHECK_OP(worst, >, 0.5);
    }

    // Channels that clip one after the other, even in the shortest frame, leave no step in a smooth
    // surface.
    void test_blown_surface()
    {
        for (const Kind kind : {Kind::bayer, Kind::six})
        {
            SECTION((std::string("a smooth surface blown in every shot: ") + name_of(kind)).c_str());
            Scene scene;
            scene.width = 1200;
            scene.height = 800;
            scene.level = 4.0;
            Group g;
            CHECK(prepare(g, "surface", scene, bracket(kind, {1.0, 0.5})) == 2);
            if (g.frames.size() != 2)
                return;
            CHECK(merge(g, 0, 4) == 0);
            Wide image;
            CHECK(read_wide(g.output, image));
            const Tags tags = read_tags(g.output);
            const auto brightest = [&](int x, int y) {
                return std::max({image.at(0, x, y) * tags.wb[0], image.at(1, x, y) * tags.wb[1], image.at(2, x, y) * tags.wb[2]});
            };
            double step = 0;
            for (int y = 24; y < image.height - 24; y++)
                for (int x = 24; x < image.width - 24; x++)
                {
                    const double here = brightest(x, y);
                    step = std::max({step, std::fabs(brightest(x + 1, y) / here - 1), std::fabs(brightest(x, y + 1) / here - 1)});
                }
            std::printf("   largest step between neighbors %.1f %%\n", 100 * step);
            CHECK_OP(step, <, 0.06);
        }
    }

    // The noise of a high ISO does not count as movement, a lamp that only one shot shows does.
    void test_high_iso()
    {
        SECTION("ghost removal at a high ISO");
        Scene scene;
        scene.width = 1200;
        scene.height = 800;
        std::vector<Shot> shots = bracket(Kind::bayer, {1.0, 0.25, 4.0});
        for (Shot &s : shots)
        {
            s.iso = 3200;
            s.electrons = 1500;
        }
        double share[2] = {1, 0};
        for (int i = 0; i < 2; i++)
        {
            shots[1].lamp = 0.2 * i;
            Group g;
            CHECK(prepare(g, "iso", scene, shots) == 3);
            if (g.frames.size() != 3)
                return;
            CHECK(merge(g, 2, 4) == 0);
            CHECK(g.result.deghost_dropped == 0);
            share[i] = g.result.moved_share;
        }
        std::printf("   moved: %.2f %%, with the lamp %.2f %%\n", 100 * share[0], 100 * share[1]);
        CHECK_OP(share[0], <, 0.001);
        // The lamp covers 19% of the picture.
        CHECK_OP(share[1], >, 0.17);
        CHECK_OP(share[1], <, 0.3);
    }

    constexpr size_t kSmallStack = 512 * 1024;

#ifdef _WIN32
    DWORD WINAPI small_stack_entry(LPVOID body)
    {
        (*static_cast<const std::function<void()> *>(body))();
        return 0;
    }
#else
    void *small_stack_entry(void *body)
    {
        (*static_cast<const std::function<void()> *>(body))();
        return nullptr;
    }
#endif

    // Runs body on a thread with a stack of only kSmallStack. Returns whether the thread could be
    // started.
    bool on_small_stack(const std::function<void()> &body)
    {
        void *arg = const_cast<void *>(static_cast<const void *>(&body));
#ifdef _WIN32
        const HANDLE thread =
            CreateThread(nullptr, kSmallStack, small_stack_entry, arg, STACK_SIZE_PARAM_IS_A_RESERVATION, nullptr);
        if (!thread)
            return false;
        WaitForSingleObject(thread, INFINITE);
        CloseHandle(thread);
        return true;
#else
        pthread_attr_t attr;
        if (pthread_attr_init(&attr) != 0)
            return false;
        pthread_t thread;
        const bool started = pthread_attr_setstacksize(&attr, kSmallStack) == 0 &&
                             pthread_create(&thread, &attr, small_stack_entry, arg) == 0;
        pthread_attr_destroy(&attr);
        if (!started)
            return false;
        pthread_join(thread, nullptr);
        return true;
#endif
    }

    // Every function of the library must run on a very small stack: on 32-bit Android the calling
    // threads have no more. A stack overflow would crash the whole process.
    void test_small_stack()
    {
        for (Kind kind : {Kind::bayer, Kind::six})
        {
            SECTION((std::string("on a small stack: ") + name_of(kind)).c_str());
            Scene scene;
            scene.width = 706;
            scene.height = 538;
            const std::vector<Shot> shots = bracket(kind, {1.0, 0.25});
            Group g;
            int decoded = 0, opened = 0;
            int32_t merged = -1;
            const bool ran = on_small_stack([&] {
                decoded = prepare(g, "stack", scene, shots);
                if (decoded != 2)
                    return;
                merged = merge(g, 2, 2);
                const char *path = g.inputs[0].c_str();
                LightkilnMergeInfo info;
                opened += lightkiln_merge_probe(path, &info) == 0 ? 1 : 0;
                // The test files have no thumbnail: extracting one only has to return.
                lightkiln_free_result(lightkiln_extract_thumb(path));
                for (LightkilnDecodeResult *r :
                     {lightkiln_read_metadata(path), lightkiln_read_lens_metadata(path), lightkiln_decode_preview_fast(path),
                      lightkiln_decode_preview(path), lightkiln_decode_full(path), lightkiln_decode_rgba8(path, 1, lut(), nullptr)})
                {
                    opened += r && r->error_code == 0 ? 1 : 0;
                    lightkiln_free_result(r);
                }
            });
            CHECK(ran);
            CHECK(decoded == 2);
            CHECK(merged == 0);
            CHECK_OP(opened, ==, 7);
        }
    }

    // Alignment matrices take effect: with one frame shifted by a few pixels and its matrix given,
    // the result still matches the true values.
    void test_matrices()
    {
        SECTION("alignment matrices");
        Scene scene;
        scene.width = 610;
        scene.height = 422;
        scene.sun = 3.0;
        const std::vector<Shot> shots = bracket(Kind::bayer, {1.0, 0.25, 4.0});
        const double shift[3][2] = {{0, 0}, {6.5, -3.25}, {-4.75, 5.5}};
        Group g;
        g.output = temp_path("shift-out.dng");
        for (size_t i = 0; i < 3; i++)
        {
            const std::string path = temp_path("shift-" + std::to_string(i) + ".dng");
            // Pixel (x, y) of this frame shows (x + dx, y + dy) of the scene.
            Scene moved = scene;
            moved.dx = shift[i][0];
            moved.dy = shift[i][1];
            CHECK(write_shot(path, moved, shots[i]));
            g.inputs.push_back(path);
            LightkilnMergeInfo info;
            LightkilnMergeFrame *frame = lightkiln_merge_decode(
                path.c_str(), temp_path("shift-" + std::to_string(i) + ".tmp").c_str(), nullptr, nullptr, &info);
            CHECK(frame != nullptr);
            if (frame)
                g.frames.push_back(frame);
        }
        if (g.frames.size() != 3)
            return;
        double matrices[27];
        for (int i = 0; i < 3; i++)
        {
            const double m[9] = {1, 0, shift[i][0], 0, 1, shift[i][1], 0, 0, 1};
            std::copy(m, m + 9, matrices + i * 9);
        }
        CHECK(merge(g, 2, 2, matrices) == 0);
        CHECK(g.result.reference == 0);
        CHECK_OP(std::fabs(g.result.exposure[1] / 0.25 - 1), <, 0.003);
        CHECK_OP(std::fabs(g.result.exposure[2] / 4.0 - 1), <, 0.003);
        CHECK_OP(g.result.moved_share, <, 0.01);
        Wide image;
        CHECK(read_wide(g.output, image));
        if (image.rgb.empty())
            return;
        const Error truth = against_truth(image, scene, g.halvings, 24);
        std::printf("   truth: worst %.3f %%, mean %.4f %%\n", 100 * truth.worst, 100 * truth.mean);
        CHECK_OP(truth.worst, <, 0.015);
        CHECK_OP(truth.mean, <, 0.001);
    }

    // Kinds that are refused, and files that cannot be merged together.
    void test_refusals()
    {
        SECTION("refused kinds");
        Scene scene;
        scene.width = 610;
        scene.height = 422;
        const struct
        {
            Kind kind;
            int expected;
        } cases[3] = {{Kind::four, LIGHTKILN_MERGE_KIND_FOUR_COLOR},
                      {Kind::tall, LIGHTKILN_MERGE_KIND_NON_SQUARE},
                      {Kind::scanner, LIGHTKILN_MERGE_KIND_DOWNSIZED}};
        for (const auto &c : cases)
        {
            Shot shot;
            shot.kind = c.kind;
            const std::string path = temp_path("refuse.dng"), temp = temp_path("refuse.tmp");
            CHECK(write_shot(path, scene, shot));
            LightkilnMergeInfo info;
            CHECK(lightkiln_merge_probe(path.c_str(), &info) == LIGHTKILN_ERR_MERGE_KIND);
            CHECK_OP(info.kind, ==, c.expected);
            CHECK(info.error_message[0] != 0);
            CHECK(lightkiln_merge_decode(path.c_str(), temp.c_str(), nullptr, nullptr, &info) == nullptr);
            CHECK(info.error_code == LIGHTKILN_ERR_MERGE_KIND);
            CHECK(!exists(temp));
            lightkiln::File::remove(path.c_str());
        }

        SECTION("refused: white level not above the black level");
        for (const int white : {kBlack, kBlack - 1, 1})
        {
            Shot shot;
            shot.white = white;
            const std::string path = temp_path("levels.dng"), temp = temp_path("levels.tmp");
            CHECK(write_shot(path, scene, shot));
            LightkilnMergeInfo info;
            LightkilnMergeFrame *frame = lightkiln_merge_decode(path.c_str(), temp.c_str(), nullptr, nullptr, &info);
            CHECK(frame == nullptr);
            CHECK(info.error_code != 0 && info.error_message[0] != 0);
            lightkiln_merge_frame_free(frame);
            CHECK(!exists(temp));
            lightkiln::File::remove(path.c_str());
        }

        SECTION("refused: sizes no photo can have, or not one with so few bytes");
        for (const auto &claim : {std::make_pair(30000, LIBRAW_TOO_BIG), std::make_pair(20000, LIBRAW_DATA_ERROR)})
        {
            Scene little;
            little.width = 130;
            little.height = 98;
            Shot shot;
            shot.claimed = claim.first;
            const std::string path = temp_path("claim.dng");
            CHECK(write_shot(path, little, shot));
            for (LightkilnDecodeResult *r :
                 {lightkiln_read_metadata(path.c_str()), lightkiln_extract_thumb(path.c_str()),
                  lightkiln_decode_preview_fast(path.c_str()), lightkiln_decode_rgba8(path.c_str(), 1, lut(), nullptr)})
            {
                CHECK(r && r->error_code == claim.second);
                lightkiln_free_result(r);
            }
            LightkilnMergeInfo info;
            CHECK(lightkiln_merge_probe(path.c_str(), &info) == claim.second);
            lightkiln::File::remove(path.c_str());
        }

        SECTION("refused: our own output, missing file, mixed groups");
        {
            Group g;
            CHECK(prepare(g, "own", scene, bracket(Kind::bayer, {1.0, 4.0})) == 2);
            if (g.frames.size() == 2)
            {
                CHECK(merge(g, 0, 1) == 0);
                LightkilnMergeInfo info;
                CHECK(lightkiln_merge_probe(g.output.c_str(), &info) == LIGHTKILN_ERR_MERGE_KIND);
                CHECK(info.kind == LIGHTKILN_MERGE_KIND_FLOAT);
                CHECK(info.width == scene.width && info.height == scene.height);
            }
        }
        {
            LightkilnMergeInfo info;
            CHECK(lightkiln_merge_probe(temp_path("no-such-file.dng").c_str(), &info) != 0);
            CHECK(info.error_code != 0 && info.error_code != LIGHTKILN_ERR_MERGE_KIND);
            CHECK(lightkiln_merge_probe(nullptr, &info) == LIGHTKILN_ERR_MERGE_ARGUMENT);
            CHECK(lightkiln_merge_probe(nullptr, nullptr) == LIGHTKILN_ERR_MERGE_ARGUMENT);
        }
        {
            // Another kind, another size, another camera.
            Scene other = scene;
            other.width = 606;
            Shot bayer, six, renamed;
            six.kind = Kind::mono;
            renamed.model = "Another";
            const std::string paths[4] = {temp_path("mix-a.dng"), temp_path("mix-b.dng"), temp_path("mix-c.dng"),
                                          temp_path("mix-d.dng")};
            CHECK(write_shot(paths[0], scene, bayer));
            CHECK(write_shot(paths[1], scene, six));
            CHECK(write_shot(paths[2], other, bayer));
            CHECK(write_shot(paths[3], scene, renamed));
            LightkilnMergeFrame *frames[4];
            LightkilnMergeInfo info;
            for (int i = 0; i < 4; i++)
            {
                frames[i] = lightkiln_merge_decode(paths[i].c_str(), temp_path("mix-" + std::to_string(i) + ".tmp").c_str(),
                                               nullptr, nullptr, &info);
                CHECK(frames[i] != nullptr);
            }
            for (int i = 1; i < 4; i++)
            {
                const LightkilnMergeFrame *pair[2] = {frames[0], frames[i]};
                LightkilnMergePlan plan;
                CHECK(lightkiln_merge_plan(pair, 2, &plan) == LIGHTKILN_ERR_MERGE_MISMATCH);
                LightkilnMergeResult result;
                const std::string out = temp_path("mix-out.dng");
                CHECK(lightkiln_merge_run(pair, 2, nullptr, 0, 1, out.c_str(), nullptr, nullptr, &result) ==
                      LIGHTKILN_ERR_MERGE_MISMATCH);
                CHECK(!exists(out));
            }
            LightkilnMergePlan plan;
            CHECK(lightkiln_merge_plan(nullptr, 2, &plan) == LIGHTKILN_ERR_MERGE_ARGUMENT);
            CHECK(lightkiln_merge_plan(frames, 0, &plan) == LIGHTKILN_ERR_MERGE_ARGUMENT);
            CHECK(lightkiln_merge_plan(frames, 10, &plan) == LIGHTKILN_ERR_MERGE_ARGUMENT);
            for (int i = 0; i < 4; i++)
            {
                lightkiln_merge_frame_free(frames[i]);
                lightkiln::File::remove(paths[i].c_str());
            }
            lightkiln_merge_frame_free(nullptr);
        }
    }

    // Cancelled or not writable: no file is left.
    void test_cancel()
    {
        SECTION("cancel and failures");
        Scene scene;
        scene.width = 610;
        scene.height = 422;
        Group g;
        CHECK(prepare(g, "stop", scene, bracket(Kind::bayer, {1.0, 4.0})) == 2);
        if (g.frames.size() != 2)
            return;
        LightkilnCancel *cancel = lightkiln_cancel_new();
        lightkiln_cancel_request(cancel);
        LightkilnMergeInfo info;
        const std::string temp = temp_path("stop-x.tmp");
        CHECK(lightkiln_merge_decode(g.inputs[0].c_str(), temp.c_str(), cancel, nullptr, &info) == nullptr);
        CHECK_OP(info.error_code, ==, LIGHTKILN_ERR_CANCELLED);
        CHECK(!exists(temp));
        LightkilnMergeResult result;
        CHECK(lightkiln_merge_run(g.frames.data(), 2, nullptr, 2, 2, g.output.c_str(), cancel, nullptr, &result) ==
              LIGHTKILN_ERR_CANCELLED);
        CHECK(result.error_code == LIGHTKILN_ERR_CANCELLED);
        CHECK(!exists(g.output));
        lightkiln_cancel_free(cancel);

        const std::string nowhere = temp_path("no-such-folder/out.dng");
        CHECK(lightkiln_merge_run(g.frames.data(), 2, nullptr, 2, 2, nowhere.c_str(), nullptr, nullptr, &result) ==
              LIGHTKILN_ERR_MERGE_IO);
        CHECK(lightkiln_merge_decode(g.inputs[0].c_str(), nowhere.c_str(), nullptr, nullptr, &info) == nullptr);
        CHECK(info.error_code == LIGHTKILN_ERR_MERGE_IO);
        CHECK(lightkiln_merge_run(g.frames.data(), 2, nullptr, 7, 2, g.output.c_str(), nullptr, nullptr, &result) ==
              LIGHTKILN_ERR_MERGE_ARGUMENT);
        CHECK(lightkiln_merge_run(g.frames.data(), 2, nullptr, 2, 2, nullptr, nullptr, nullptr, &result) ==
              LIGHTKILN_ERR_MERGE_ARGUMENT);
        CHECK(!exists(g.output));
        // A single frame works too.
        CHECK(lightkiln_merge_run(g.frames.data(), 1, nullptr, 2, 2, g.output.c_str(), nullptr, nullptr, &result) == 0);
        CHECK(result.reference == 0 && result.baseline_exposure >= 0);
        CHECK(exists(g.output));
    }

    // ---- Write a set of samples and check their merge ----
    Scene sample_scene()
    {
        Scene scene;
        scene.width = 1210;
        scene.height = 806;
        scene.sun = 3.0;
        scene.spots = true;
        return scene;
    }

    // Two photos decoded at the same time each match a separate decode. Uses a compression that is
    // read bit by bit, because the state of the bit reader must belong to each decoder.
    void test_two_at_once()
    {
        SECTION("two photos decoded at once");
        Scene scene;
        scene.width = 2400;
        scene.height = 1600;
        scene.spots = true;
        Shot shot;
        const std::string plain = temp_path("plain.dng"), packed = temp_path("packed.dng");
        CHECK(write_shot(plain, scene, shot));
        shot.packed = true;
        CHECK(write_shot(packed, scene, shot));
        using Result = std::shared_ptr<LightkilnDecodeResult>;
        const auto decode = [&](const std::string &path) {
            return Result(lightkiln_decode_rgba8(path.c_str(), 0, lut(), nullptr), lightkiln_free_result);
        };
        const auto same = [](const Result &a, const Result &b) {
            return a && b && a->error_code == 0 && b->error_code == 0 && a->pixels_size == b->pixels_size &&
                   std::memcmp(a->pixels, b->pixels, a->pixels_size) == 0;
        };
        const Result alone = decode(packed);
        CHECK(same(alone, decode(plain)));
        for (int round = 0; round < 3; round++)
        {
            Result other;
            std::thread thread([&] { other = decode(packed); });
            const Result mine = decode(packed);
            thread.join();
            CHECK(same(mine, alone));
            CHECK(same(other, alone));
        }
        lightkiln::File::remove(plain.c_str());
        lightkiln::File::remove(packed.c_str());
    }

    // The description of a file goes to the log.
    void test_description()
    {
        SECTION("description of a file");
        Scene scene;
        scene.width = 706;
        scene.height = 538;
        const std::string path = temp_path("description.dng");
        for (const auto &[kind, expected] : {
                 std::make_pair(Kind::bayer, "Bayer, 706x538, software merge_job_test"),
                 std::make_pair(Kind::six, "X-Trans, 706x538, software merge_job_test"),
                 std::make_pair(Kind::linear, "no mosaic, 706x538, software merge_job_test"),
                 std::make_pair(Kind::mono, "no mosaic, 706x538, software merge_job_test, no white balance, no color matrix"),
             })
        {
            Shot shot;
            shot.kind = kind;
            CHECK(write_shot(path, scene, shot));
            LightkilnDecodeResult *r = lightkiln_decode_rgba8(path.c_str(), 1, lut(), nullptr);
            const std::string text = r ? r->description : "";
            const size_t end = text.find(", brightest ");
            CHECK(end != std::string::npos);
            if (text.substr(0, end) != "Lightkiln Synthetic, DNG 1.4, packed_dng_load_raw(), 16 bit, " + std::string(expected) +
                                           ", black 512, white 16383")
                lightkiln_test::fail(__FILE__, __LINE__, text.c_str());
            lightkiln_free_result(r);
        }
        lightkiln::File::remove(path.c_str());
    }

    // Entries after the filled part of the curve get its last value. A completely filled curve and
    // a missing one stay unchanged.
    void test_curve()
    {
        SECTION("curve table");
        const auto make = [](int written) {
            std::vector<unsigned short> curve(65536);
            for (int i = 0; i < 65536; i++)
                curve[static_cast<size_t>(i)] = static_cast<unsigned short>(i < written ? std::min(i * 4, 4095) : i);
            return curve;
        };
        std::vector<unsigned short> curve = make(1025);
        lightkiln::internal::extend_curve(curve.data());
        CHECK_OP(curve[1000], ==, 4000);
        CHECK_OP(curve[1024], ==, 4095);
        CHECK_OP(curve[1025], ==, 4095);
        CHECK_OP(curve[65535], ==, 4095);
        for (const int written : {0, 65536})
        {
            const std::vector<unsigned short> before = curve = make(written);
            lightkiln::internal::extend_curve(curve.data());
            CHECK(curve == before);
        }
    }

    // Three frames: the first (middle exposure) is the reference, and the other two are shifted by
    // a few pixels, as if hand-held.
    int write_samples(const std::string &dir)
    {
        const std::vector<Shot> shots = bracket(Kind::bayer, {4.0, 1.0, 0.25});
        const double shift[3][2] = {{6.5, -3.25}, {0, 0}, {-4.75, 5.5}};
        for (size_t i = 0; i < shots.size(); i++)
        {
            Scene scene = sample_scene();
            scene.dx = shift[i][0];
            scene.dy = shift[i][1];
            if (!write_shot(dir + "/bracket-" + std::to_string(i) + ".dng", scene, shots[i]))
                return 2;
        }
        return 0;
    }

    int verify_samples(const std::string &path)
    {
        Wide image;
        const Tags tags = read_tags(path);
        if (!tags.ok || !read_wide(path, image))
        {
            std::printf("cannot read %s\n", path.c_str());
            return 2;
        }
        const Scene scene = sample_scene();
        const Error truth = against_truth(image, scene, static_cast<int>(std::lround(tags.baseline)), 24);
        std::printf("%d x %d, baseline %.3f; truth: worst %.3f %%, mean %.4f %%\n", image.width, image.height,
                    static_cast<double>(tags.baseline), 100 * truth.worst, 100 * truth.mean);
        return image.width == scene.width && image.height == scene.height && truth.worst < 0.03 && truth.mean < 0.002
                   ? 0
                   : 1;
    }

    // ---- Timing ----
    double seconds()
    {
        using clock = std::chrono::steady_clock;
        static const clock::time_point start = clock::now();
        return std::chrono::duration<double>(clock::now() - start).count();
    }

    // Peak memory of this process in MB since the last call. Only available on Linux, 0 elsewhere.
    double peak_mb()
    {
        double mb = 0;
#ifdef __linux__
        if (std::FILE *f = std::fopen("/proc/self/status", "r"))
        {
            char line[256];
            long kb = 0;
            while (std::fgets(line, sizeof(line), f))
                if (std::sscanf(line, "VmHWM: %ld", &kb) == 1)
                    mb = static_cast<double>(kb) / 1024;
            std::fclose(f);
        }
        if (std::FILE *f = std::fopen("/proc/self/clear_refs", "w"))
        {
            std::fputs("5", f);
            std::fclose(f);
        }
#endif
        return mb;
    }

    int time_run(int width, int height, int count, int threads)
    {
        Scene scene;
        scene.width = width;
        scene.height = height;
        scene.sun = 3.0;
        std::vector<Shot> shots;
        for (int i = 0; i < count; i++)
        {
            Shot s;
            s.exposure = std::pow(4.0, i - (count - 1) / 2);
            s.shutter = 0.01 * s.exposure;
            shots.push_back(s);
        }
        Group g;
        g.output = temp_path("time-out.dng");
        double t = seconds();
        for (int i = 0; i < count; i++)
        {
            g.inputs.push_back(temp_path("time-" + std::to_string(i) + ".dng"));
            if (!write_shot(g.inputs.back(), scene, shots[static_cast<size_t>(i)]))
                return 2;
        }
        std::printf("inputs written: %.1f s\n", seconds() - t);
        peak_mb();
        for (int i = 0; i < count; i++)
        {
            t = seconds();
            LightkilnMergeInfo info;
            LightkilnMergeFrame *frame =
                lightkiln_merge_decode(g.inputs[static_cast<size_t>(i)].c_str(),
                                   temp_path("time-" + std::to_string(i) + ".tmp").c_str(), nullptr, nullptr, &info);
            if (!frame)
            {
                std::printf("decode failed: %d %s\n", info.error_code, info.error_message);
                return 2;
            }
            g.frames.push_back(frame);
            std::printf("decode %d: %.2f s, peak %.0f MB\n", i, seconds() - t, peak_mb());
        }
        t = seconds();
        if (lightkiln_merge_plan(g.frames.data(), count, &g.plan) != 0)
            return 2;
        std::printf("plan: %.2f s (reference %d), peak %.0f MB\n", seconds() - t, g.plan.reference, peak_mb());
        t = seconds();
        std::vector<uint8_t> gray(2400 * 2400);
        for (int i = 0; i < count; i++)
            for (int level = 0; level < 2; level++)
                lightkiln_merge_gray(g.frames[static_cast<size_t>(i)], level, static_cast<float>(1 / g.plan.exposure[i]),
                                 gray.data());
        std::printf("gray images: %.2f s\n", seconds() - t);
        t = seconds();
        const int32_t code =
            lightkiln_merge_run(g.frames.data(), count, nullptr, 2, threads, g.output.c_str(), nullptr, nullptr, &g.result);
        std::printf("merge and write (%d threads): %.2f s, code %d, peak %.0f MB\n", threads, seconds() - t, code,
                    peak_mb());
        lightkiln::File out;
        if (out.open(g.output.c_str(), lightkiln::File::Mode::read))
            std::printf("output: %.1f MB, %.2f bytes per pixel\n", static_cast<double>(out.size()) / 1e6,
                        static_cast<double>(out.size()) / (static_cast<double>(width) * height));
        return code == 0 ? 0 : 2;
    }
} // namespace

int main(int argc, char **argv)
{
    if (argc >= 3 && std::strcmp(argv[1], "write") == 0)
        return write_samples(argv[2]);
    if (argc >= 3 && std::strcmp(argv[1], "verify") == 0)
        return verify_samples(argv[2]);
    if (argc >= 5 && std::strcmp(argv[1], "time") == 0)
        return time_run(std::atoi(argv[2]), std::atoi(argv[3]), std::atoi(argv[4]), argc >= 6 ? std::atoi(argv[5]) : 4);
    test_layout();
    test_two_at_once();
    test_description();
    test_curve();
    test_kinds();
    test_orientation();
    test_saturation();
    test_far_apart();
    test_small_images();
    test_preview_fine_detail();
    test_blown_fine_detail();
    test_blown_lamp();
    test_blown_surface();
    test_high_iso();
    test_small_stack();
    test_matrices();
    test_refusals();
    test_cancel();
    return check_summary();
}
