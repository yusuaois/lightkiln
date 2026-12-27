// Core of the merge: several linear RGB images in camera color with different exposures → one
// floating-point linear RGB image. Works on buffers and parameters only, without files or the
// decoder library.
//
// Units: linear value = pixel × Frame::scale, where the full scale of the reference is 1, without
// white balance. The result has the same unit.
//
// Coordinates: integer indices are pixel centers. A cell of the small image covers kCell × kCell
// full-size pixels, and the center of cell (i, j) is at (kCell · i + (kCell − 1) / 2, kCell · j +
// (kCell − 1) / 2).
#ifndef LIGHTKILN_HDR_MERGE_H
#define LIGHTKILN_HDR_MERGE_H

#include <atomic>
#include <cstddef>
#include <cstdint>

namespace lightkiln
{
    namespace merge
    {
        constexpr int kCell = 4;
        constexpr int kMaxFrames = 9;

        // Histogram of the resulting luminance: bin 0 has values with log2 below kHistMinLog2 (and
        // 0), then kHistPerStop bins per stop, and the last bin has everything from kHistMinLog2 +
        // kHistStops.
        constexpr int kHistMinLog2 = -16;
        constexpr int kHistStops = 24;
        constexpr int kHistPerStop = 8;
        constexpr int kHistBins = kHistStops * kHistPerStop + 2;

        // Number of cells for n full-size pixels.
        inline int cells(int n) { return (n + kCell - 1) / kCell; }

        // Full-size pixels of a frame.
        class PixelSource
        {
          public:
            virtual ~PixelSource() = default;
            // Reads [x, x + w) × [y, y + h) into dst (row-major, 3 uint16 per pixel: R, G, B).
            // Called by several threads at once. Returns false on failure.
            virtual bool read(int x, int y, int w, int h, uint16_t *dst) = 0;
        };

        struct Frame
        {
            PixelSource *pixels = nullptr;
            // Pixel × scale[c] = linear value.
            float scale[3] = {1, 1, 1};
            // Saturation level per channel (linear value).
            float sat[3] = {1, 1, 1};
            // Exposure relative to the reference, which is 1.
            double exposure = 1;
            // Electrons at the full scale of the pixels, for the noise estimate.
            double full_well = 50000;
            // From this frame to the reference (3×3, row-major). When identity is true, matrix is
            // ignored and nothing is resampled.
            bool identity = true;
            double matrix[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1};
            // Small images without alignment, each with cells(width) × cells(height) × 3 uint16.
            // thumb has the average of the cell (× scale = linear value), cell_max the largest raw
            // value per channel in the cell (× cell_scale = linear value).
            const uint16_t *thumb = nullptr;
            const uint16_t *cell_max = nullptr;
            float cell_scale[3] = {1, 1, 1};
        };

        enum class Deghost : int32_t
        {
            off = 0,
            low = 1,
            medium = 2,
            high = 3
        };

        struct Options
        {
            int width = 0;
            int height = 0;
            // Index of the reference. It is not resampled: exposure = 1, identity = true.
            int reference = 0;
            Deghost deghost = Deghost::medium;
            // Margin in cells added around clipped cells: ⌈r / kCell⌉ + 1 for a demosaic radius of
            // r pixels.
            int clip_grow_cells = 2;
            // White balance of the reference, which makes areas clipped in every frame white.
            float wb[3] = {1, 1, 1};
            // Result → luminance, for the histogram.
            float luma[3] = {0.25f, 0.5f, 0.25f};
            // Read noise in electrons, for the noise estimate.
            double read_noise = 3;
            // Rows per strip. The result is bit-identical for any value of it and of threads.
            int strip_rows = 256;
            int threads = 1;
        };

        // Receives the result.
        class StripSink
        {
          public:
            virtual ~StripSink() = default;
            // Takes the result of rows [y0, y1), width × 3 floats per row, on any thread and in any
            // order. The returned pointer is passed on to commit. Returns nullptr on failure.
            virtual void *encode(int y0, int y1, const float *rgb) = 0;
            // Called in the order of the rows, one at a time. Takes ownership of encoded. Returns
            // false on failure.
            virtual bool commit(int y0, int y1, void *encoded) = 0;
            // Drops what encode returned but commit will not get (cancelled or failed).
            virtual void discard(void *encoded) = 0;
        };

        struct Result
        {
            // Share of blocks detected as moved, 0 without ghost removal.
            double moved_share = 0;
            // Most blocks were detected as moved, usually because of a failed alignment: the
            // detection was ignored.
            bool deghost_dropped = false;
            uint64_t histogram[kHistBins] = {};
        };

        enum class Status : int32_t
        {
            ok = 0,
            cancelled = 1,
            bad_argument = 2,
            out_of_memory = 3,
            read_failed = 4,
            write_failed = 5
        };

        // Merges the frames. Stops before the next strip when cancel is not 0. rows_done counts
        // finished rows for other threads.
        Status merge(const Frame *frames, int count, const Options &options, StripSink &sink,
                     const std::atomic<int> *cancel, std::atomic<int> *rows_done, Result *result);

        struct Ratio
        {
            // Exposure of b ÷ exposure of a, 0 when no pixels can be compared.
            double ratio = 0;
            // Share of the samples used.
            double share = 0;
        };

        // Measures the exposure ratio from the small images of two frames. Their matrices refer to
        // the same reference (both identity without alignment).
        Ratio exposure_ratio(const Frame &a, const Frame &b, int width, int height);

        // Finds the saturation pile-up in the histogram of a channel: the topmost range with a
        // width of 0.5% of nominal has more than 1/10000 of the samples and more than twice those
        // of the equally wide range below. Returns the lower end of the pile-up, −1 without one.
        //
        // histogram[v] is the number of samples with value v after black subtraction, nominal the
        // nominal full scale.
        int pile_up(const uint32_t *histogram, int size, int nominal);
    } // namespace merge
} // namespace lightkiln

#endif // LIGHTKILN_HDR_MERGE_H
