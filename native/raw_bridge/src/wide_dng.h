// Wide-range linear DNG: floating point, 3 channels, LinearRaw.
//
// Writer: half floats in 256 × 256 tiles, deflate with the floating-point predictor. IFD0 is an
// uncompressed 8-bit preview, the main image is in a SubIFD.
//
// Reader (probe, scan): knows only the layout of the pixels (blocks, compression, predictor, bits,
// black and white level). LibRaw reads color matrix, white balance and capture data from the same
// file. With JPEG XL, integer LinearRaw is supported too.
#ifndef LIGHTKILN_WIDE_DNG_H
#define LIGHTKILN_WIDE_DNG_H

#include "file_io.h"

#include <cstddef>
#include <cstdint>
#include <functional>
#include <string>
#include <vector>

namespace lightkiln
{
    namespace wide
    {
        // Side of a tile.
        constexpr int kTile = 256;

        enum class Status : int32_t
        {
            ok = 0,
            cancelled = 1,
            bad_argument = 2,
            out_of_memory = 3,
            io_failed = 4,
            // The file is corrupt.
            corrupt = 5,
            // Not a floating-point linear DNG.
            not_wide = 6,
            // It is one, but has something unsupported (compression, channels, bits).
            unsupported = 7
        };

        // Data written to the file, all from the reference.
        struct Meta
        {
            int width = 0, height = 0;
            // Every value is multiplied by it before storing. A power of 2.
            float scale = 1;
            double baseline_exposure = 0;
            // TIFF orientation, 1–8. Preview and main image are both not rotated.
            int orientation = 1;
            // ColorMatrix1: XYZ (D65) → camera, row-major.
            double color_matrix[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1};
            // AsShotNeutral
            double neutral[3] = {1, 1, 1};
            // Empty strings and 0 are not written. date_time is "YYYY:MM:DD HH:MM:SS".
            std::string make, model, lens, software, date_time;
            double exposure_time = 0, f_number = 0, focal_length = 0;
            uint32_t iso = 0;
            // Preview: 8-bit RGB, row-major. Not used after open.
            const uint8_t *preview = nullptr;
            int preview_width = 0, preview_height = 0;
        };

        class Writer
        {
          public:
            Writer();
            // Deletes the incomplete file when destroyed without finish.
            ~Writer();
            Writer(const Writer &) = delete;
            Writer &operator=(const Writer &) = delete;

            // Creates the file and writes header and preview.
            Status open(const char *utf8_path, const Meta &meta);
            // Compresses rows [y0, y1) (width × 3 floats per row) into tiles. y0 is a multiple of
            // kTile, y1 = min(y0 + kTile, height). On any thread and in any order. Returns nullptr
            // on failure.
            void *encode(int y0, int y1, const float *rgb) const;
            // Writes to the file, in the order of the rows and one at a time. Takes ownership of
            // encoded.
            bool commit(int y0, int y1, void *encoded);
            // Drops what encode returned but will not be written.
            void discard(void *encoded) const;
            // Fills in the positions of the tiles, flushes to disk and closes. After a failure the
            // file is already deleted.
            Status finish();
            // Closes and deletes the file.
            void abandon();

          private:
            struct Impl;
            Impl *impl_;
        };

        // Source of bytes.
        class Bytes
        {
          public:
            virtual ~Bytes() = default;
            virtual uint64_t size() const = 0;
            // An incomplete read counts as a failure. Called by several threads at once.
            virtual bool read(uint64_t offset, void *dst, size_t count) const = 0;
        };

        // File on disk.
        class FileBytes : public Bytes
        {
          public:
            bool open(const char *utf8_path);
            uint64_t size() const override { return size_; }
            bool read(uint64_t offset, void *dst, size_t count) const override { return file_.read_at(offset, dst, count); }

          private:
            File file_;
            uint64_t size_ = 0;
        };

        // Polynomial y = Σ coefficient[k] · x^k with linear x and y. Negative values count as 0.
        struct Curve
        {
            // Applies to channels [first, end).
            int first = 0, end = 3;
            int degree = 1;
            double coefficient[9] = {0, 1};
        };

        // Layout of the main image.
        struct Layout
        {
            int width = 0, height = 0;
            // Floating point with 16, 24 or 32 bits per sample. Otherwise integers with 8–16 bits
            // (JPEG XL only).
            bool floating = true;
            int bits = 16;
            // 1 none, 8 deflate, 52546 JPEG XL. Others are not readable: when probe returns
            // unsupported, this is the number in the file.
            int compression = 1;
            // 1, 3, 34894 or 34895.
            int predictor = 1;
            bool big_endian = false;
            // Size of a block. For strips block_width = width. At the right and bottom, tiles are
            // stored complete, while the last strip has only the remaining rows.
            bool tiled = false;
            int block_width = 0, block_height = 0;
            std::vector<uint64_t> offsets, counts;
            // Integers go through this table first (beyond its end the last entry counts). Empty
            // when there is none.
            std::vector<uint16_t> table;
            // Value = (stored − black) ÷ (white − black), then through these polynomials in order.
            float black[3] = {0, 0, 0};
            float white[3] = {1, 1, 1};
            std::vector<Curve> curves;

            size_t blocks() const { return offsets.size(); }
        };

        // Reads the header and finds the main image. Checks every number, so that a bad file cannot
        // cause large allocations later.
        Status probe(const Bytes &file, Layout &layout);

        class Reader
        {
          public:
            Reader();
            ~Reader();
            Reader(const Reader &) = delete;
            Reader &operator=(const Reader &) = delete;

            // Decodes block index (not for JPEG XL, which needs scan). Its part inside the image is
            // [x, x + w) × [y, y + h). rgb points to w × h × 3 floats (row-major, finite, not below
            // 0) and stays valid until the next call.
            Status block(const Bytes &file, const Layout &layout, size_t index, int &x, int &y, int &w, int &h,
                         const float *&rgb);

          private:
            std::vector<uint8_t> packed_, bytes_;
            std::vector<float> rgb_;
            void *inflater_ = nullptr;
        };

        // Reads the whole image block by block. Stops when on_block returns false, and then returns
        // cancelled.
        Status read(const Bytes &file, const Layout &layout,
                    const std::function<bool(int x, int y, int w, int h, const float *rgb)> &on_block);

        // Reads the whole image with several threads. on_row gets n pixels of row y starting at x
        // (finite, not below 0), on several threads at once and in any order. Every pixel comes
        // once, and its value does not depend on threads. Stops when cancelled returns true.
        Status scan(const Bytes &file, const Layout &layout, int threads, const std::function<bool()> &cancelled,
                    const std::function<void(int x, int y, int n, const float *rgb)> &on_row);

        // float → half (nearest, ties to even; negative values and NaN become 0, values too large
        // the largest finite number) and back.
        uint16_t to_half(float value);
        float from_half(uint16_t half);
    } // namespace wide
} // namespace lightkiln

#endif // LIGHTKILN_WIDE_DNG_H
