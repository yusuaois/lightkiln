// Shared by lightkiln_raw.cpp and merge_job.cpp: cancel token, decoder, opening files, kind of a photo
// for merging.
#ifndef LIGHTKILN_RAW_INTERNAL_H
#define LIGHTKILN_RAW_INTERNAL_H

#include "lightkiln_raw.h"

#include <libraw/libraw.h>

#include <algorithm>
#include <atomic>
#include <memory>
#include <mutex>
#include <string>

// Cancel token (lightkiln_raw.h). Other threads set requested. raw is the LibRaw object that decodes
// with this token, guarded by mutex.
struct LightkilnCancel
{
    std::atomic<int> requested{0};
    std::mutex mutex;
    LibRaw *raw = nullptr;
};

namespace lightkiln
{
    namespace internal
    {
        // Progress callback of LibRaw. When it returns nonzero, LibRaw stops at this checkpoint
        // with LIBRAW_CANCELLED_BY_CALLBACK: between stages of dcraw_process, between the three
        // steps of PPG, and per band in AHD.
        inline int cancel_progress_cb(void *data, enum LibRaw_progress, int, int)
        {
            auto *c = static_cast<LightkilnCancel *>(data);
            return c && c->requested.load(std::memory_order_relaxed) ? 1 : 0;
        }

        // Registers LibRaw with the token during a decode. lightkiln_cancel_request then calls
        // setCancelFlag, which the row loops of unpack check (unpack calls the progress callback
        // only at its start and end). Must unregister before LibRaw is destroyed, so declare it
        // after that.
        struct CancelScope
        {
            LightkilnCancel *c;
            CancelScope(LightkilnCancel *cancel, LibRaw &raw) : c(cancel)
            {
                if (!c)
                    return;
                raw.set_progress_handler(cancel_progress_cb, c);
                std::lock_guard<std::mutex> lock(c->mutex);
                c->raw = &raw;
                if (c->requested.load())
                    raw.setCancelFlag();
            }
            ~CancelScope()
            {
                if (!c)
                    return;
                std::lock_guard<std::mutex> lock(c->mutex);
                c->raw = nullptr;
            }
            CancelScope(const CancelScope &) = delete;
            CancelScope &operator=(const CancelScope &) = delete;
            bool requested() const { return c && c->requested.load(std::memory_order_relaxed); }
        };

        // LibRaw with one more decoder: demosaiced integer DNGs compressed with JPEG XL.
        class Raw : public LibRaw
        {
          public:
            // Call it after opening. For such a file unpack then uses the decoder here, and the
            // rest is as for an uncompressed linear DNG.
            void use_jxl(const char *path);

          private:
            void load_jxl();
            std::string path_;
        };

        // Number of threads for decoding.
        int decode_threads();

        // Input stream for LibRaw. Declare it **before** the LibRaw object, because it has to live
        // longer.
        using RawStream = std::unique_ptr<LibRaw_abstract_datastream>;

        // The file fills only the first part of the curve table (65536 entries), and LibRaw has
        // preset the rest to entry i = i. Lossy compression can push the brightest samples a little
        // beyond the end of the curve, where they would become dark dots in white. Sets the rest to
        // the last value of the curve.
        inline void extend_curve(unsigned short *curve)
        {
            for (int i = 1; i < 65536; i++)
                if (curve[i] == i && curve[i - 1] > i)
                {
                    std::fill(curve + i, curve + 65536, curve[i - 1]);
                    return;
                }
        }

        // Opens a RAW file for raw. Returns false on failure, with the reason in result.
        bool open_raw(Raw &raw, const char *path, RawStream &stream, LightkilnDecodeResult *result);

        // Returns the name of the compression in English when there is no decoder for it, otherwise
        // nullptr. Call it after open_raw.
        const char *missing_decoder(LibRaw &raw);

        // Kind of a photo for merging (LIGHTKILN_MERGE_KIND_*), only by the nature of its data:
        //
        //   filters   mosaic pattern (0 = none)
        //   colors    number of channels
        //   layered   layered sensor
        //   diagonal  diagonal pixel layout
        //   square    square pixels
        //   dng       the file is a DNG
        //   floating  raw data is floating point
        int merge_kind(unsigned filters, int colors, bool layered, bool diagonal, bool square, bool dng, bool floating);
    } // namespace internal
} // namespace lightkiln

#endif // LIGHTKILN_RAW_INTERNAL_H
