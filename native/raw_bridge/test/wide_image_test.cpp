// Tests of the wide image: encoding, orientation, cropping, color, and independence from the number
// of threads.
#include "check.h"
#include "wide_image.h"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdlib>
#include <string>
#include <vector>

using namespace e4pix::wide;

namespace
{
    std::string temp_path(const char *name)
    {
        const char *dir = std::getenv("TMPDIR");
#ifdef _WIN32
        if (!dir)
            dir = std::getenv("TEMP");
#endif
        return std::string(dir ? dir : "/tmp") + "/" + name;
    }

    double perceptual(double x) { return x <= 0.0031308 ? 12.92 * x : 1.055 * std::pow(x, 1 / 2.4) - 0.055; }

    double exact(double linear) { return std::min(65535.0, std::max(0.0, perceptual(linear) / perceptual(16) * 65535)); }

    int at(const std::vector<uint8_t> &image, int width, int x, int y, int c)
    {
        const size_t i = (static_cast<size_t>(y) * static_cast<size_t>(width) + static_cast<size_t>(x)) * 8;
        return image[i + static_cast<size_t>(c)] * 256 + image[i + 4 + static_cast<size_t>(c)];
    }

    void test_encode()
    {
        SECTION("encode");
        CHECK(encode(-1) == 0);
        CHECK(encode(0) == 0);
        CHECK(encode(NAN) == 0);
        CHECK(encode(16) == 65535);
        CHECK(encode(1e30f) == 65535);
        CHECK(encode(INFINITY) == 65535);
        CHECK_OP(encode(1), ==, 19893);
        double worst = 0;
        int last = 0;
        bool rising = true;
        for (int i = 0; i <= 400000; i++)
        {
            const float x = static_cast<float>(std::pow(2.0, -24 + 28.0 * i / 400000));
            const int v = encode(x);
            worst = std::max(worst, std::fabs(v - exact(x)));
            rising = rising && v >= last;
            last = v;
        }
        CHECK(rising);
        CHECK_OP(worst, <, 0.6);
    }

    constexpr int kWidth = 600, kHeight = 300;

    // Numbers that a half float stores exactly.
    float value(int x, int y, int c) { return static_cast<float>((7 * x + 13 * y + 101 * c) % 1024) / 128; }

    bool write(const std::string &path)
    {
        Writer writer;
        Meta meta;
        meta.width = kWidth;
        meta.height = kHeight;
        meta.scale = 0.125f;
        const std::vector<uint8_t> preview(4 * 3, 128);
        meta.preview = preview.data();
        meta.preview_width = meta.preview_height = 2;
        if (writer.open(path.c_str(), meta) != Status::ok)
            return false;
        for (int y0 = 0; y0 < kHeight; y0 += kTile)
        {
            const int y1 = std::min(y0 + kTile, kHeight);
            std::vector<float> rgb;
            for (int y = y0; y < y1; y++)
                for (int x = 0; x < kWidth; x++)
                    for (int c = 0; c < 3; c++)
                        rgb.push_back(value(x, y, c));
            void *strip = writer.encode(y0, y1, rgb.data());
            if (!strip || !writer.commit(y0, y1, strip))
                return false;
        }
        return writer.finish() == Status::ok;
    }

    void test_develop(const std::string &path)
    {
        FileBytes file;
        Layout layout;
        CHECK(file.open(path.c_str()));
        CHECK(probe(file, layout) == Status::ok);
        CHECK_OP(layout.blocks(), ==, 6);
        for (int flip : {0, 3, 5, 6})
        {
            SECTION(("flip " + std::to_string(flip)).c_str());
            Look look;
            look.left = 20;
            look.top = 10;
            look.width = 550;
            look.height = 270;
            look.flip = flip;
            const float gain[3] = {8, 12, 16};
            const float matrix[9] = {1.5f, -0.4f, -0.1f, -0.2f, 1.3f, -0.1f, 0, -0.5f, 1.5f};
            std::copy(gain, gain + 3, look.gain);
            std::copy(matrix, matrix + 9, look.matrix);
            const int width = flip & 4 ? look.height : look.width, height = flip & 4 ? look.width : look.height;
            std::vector<uint8_t> image(static_cast<size_t>(width) * static_cast<size_t>(height) * 8, 7);
            CHECK(develop(file, layout, look, 3, nullptr, image.data()) == Status::ok);
            double worst = 0;
            bool alpha = true;
            for (int y = 0; y < height; y++)
                for (int x = 0; x < width; x++)
                {
                    int row = y, col = x;
                    if (flip & 4)
                        std::swap(row, col);
                    if (flip & 2)
                        row = look.height - 1 - row;
                    if (flip & 1)
                        col = look.width - 1 - col;
                    double cam[3];
                    for (int c = 0; c < 3; c++)
                        cam[c] = static_cast<double>(value(col + look.left, row + look.top, c)) / 8 * gain[c];
                    for (int c = 0; c < 3; c++)
                    {
                        const double v = static_cast<double>(matrix[c * 3]) * cam[0] +
                                         static_cast<double>(matrix[c * 3 + 1]) * cam[1] +
                                         static_cast<double>(matrix[c * 3 + 2]) * cam[2];
                        worst = std::max(worst, std::fabs(at(image, width, x, y, c) - exact(v)));
                    }
                    alpha = alpha && at(image, width, x, y, 3) == 65535;
                }
            CHECK_OP(worst, <, 0.7);
            CHECK(alpha);
            std::vector<uint8_t> single(image.size());
            CHECK(develop(file, layout, look, 1, nullptr, single.data()) == Status::ok);
            CHECK(single == image);
        }

        SECTION("stops");
        Look all;
        all.width = kWidth;
        all.height = kHeight;
        std::vector<uint8_t> image(static_cast<size_t>(kWidth * kHeight * 8));
        std::atomic<int> asked{0};
        CHECK(develop(file, layout, all, 1, [&asked] { return ++asked == 3; }, image.data()) == Status::cancelled);
        CHECK_OP(asked.load(), ==, 3);
        all.left = 1;
        CHECK(develop(file, layout, all, 1, nullptr, image.data()) == Status::bad_argument);
        all.left = 0;
        layout.offsets.back() = file.size();
        CHECK(develop(file, layout, all, 2, nullptr, image.data()) != Status::ok);
    }
} // namespace

int main()
{
    test_encode();
    const std::string path = temp_path("e4pix_wide_image_test.dng");
    e4pix::File::remove(path.c_str());
    CHECK(write(path));
    test_develop(path);
    e4pix::File::remove(path.c_str());
    return check_summary();
}
