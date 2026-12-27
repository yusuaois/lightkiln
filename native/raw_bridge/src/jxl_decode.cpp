#include "jxl_decode.h"

#include "threads.h"

#include <jxl/decode.h>

#include <algorithm>
#include <atomic>
#include <cstdlib>
#include <cstring>
#include <memory>

namespace
{
    using e4pix::wide::JxlRow;
    using e4pix::wide::Status;

    // 解码器能用的内存：固定的一份加每个像素的一份
    constexpr uint64_t kBaseBytes = uint64_t(64) << 20, kBytesPerPixel = 96;

    // 交给解码器的内存，数着用；用完了就给空
    class Memory
    {
      public:
        explicit Memory(uint64_t limit) : left_(static_cast<int64_t>(limit)) {}
        JxlMemoryManager manager() { return {this, alloc, free}; }
        // 系统给不出内存（不是用过了上限）
        bool starved() const { return starved_.load(); }

      private:
        // 每一份的前面记着它多大；和 malloc 一样按 16 字节对齐
        static constexpr size_t kHead = 16;

        static void *alloc(void *self, size_t size)
        {
            Memory &m = *static_cast<Memory *>(self);
            const int64_t bytes = static_cast<int64_t>(std::min<uint64_t>(size, INT64_MAX / 2));
            if (m.left_.fetch_sub(bytes) >= bytes)
            {
                if (auto *head = static_cast<uint8_t *>(std::malloc(size + kHead)))
                {
                    std::memcpy(head, &bytes, sizeof bytes);
                    return head + kHead;
                }
                m.starved_.store(true);
            }
            m.left_.fetch_add(bytes);
            return nullptr;
        }
        static void free(void *self, void *address)
        {
            if (!address)
                return;
            uint8_t *head = static_cast<uint8_t *>(address) - kHead;
            int64_t bytes;
            std::memcpy(&bytes, head, sizeof bytes);
            static_cast<Memory *>(self)->left_.fetch_add(bytes);
            std::free(head);
        }

        std::atomic<int64_t> left_;
        std::atomic<bool> starved_{false};
    };

    // 解码器把一批活交过来，在这里分给几个线程；每一件之前查一次取消
    struct Runner
    {
        size_t threads;
        const std::function<bool()> &cancelled;
        std::atomic<bool> stopped{false};

        static JxlParallelRetCode run(void *self, void *decoder, JxlParallelRunInit init, JxlParallelRunFunction work,
                                      uint32_t begin, uint32_t end)
        {
            Runner &r = *static_cast<Runner *>(self);
            const size_t count = std::max<size_t>(1, std::min<size_t>(r.threads, end - begin));
            if (const JxlParallelRetCode code = init(decoder, count))
                return code;
            std::atomic<uint64_t> next{begin};
            e4pix::run_threads(count, [&](size_t thread) {
                for (;;)
                {
                    const uint64_t i = next.fetch_add(1);
                    if (i >= end || r.stopped.load())
                        return;
                    if (r.cancelled && r.cancelled())
                        return r.stopped.store(true);
                    work(decoder, static_cast<uint32_t>(i), thread);
                }
            });
            return r.stopped.load() ? JXL_PARALLEL_RET_RUNNER_ERROR : JXL_PARALLEL_RET_SUCCESS;
        }
    };

    void give_row(void *on_row, size_t x, size_t y, size_t n, const void *rgb) { (*static_cast<const JxlRow *>(on_row))(x, y, n, rgb); }
} // namespace

namespace e4pix
{
    namespace wide
    {
        Status decode_jxl(const uint8_t *data, size_t size, const JxlImage &image, int threads,
                          const std::function<bool()> &cancelled, const JxlRow &on_row)
        {
            Memory memory(kBaseBytes + kBytesPerPixel * static_cast<uint64_t>(image.width) * static_cast<uint64_t>(image.height));
            Runner runner{static_cast<size_t>(std::max(threads, 1)), cancelled};
            const JxlMemoryManager manager = memory.manager();
            const std::unique_ptr<JxlDecoder, decltype(&JxlDecoderDestroy)> holder(JxlDecoderCreate(&manager), &JxlDecoderDestroy);
            JxlDecoder *const dec = holder.get();
            // 不合并图层：第一层就得是整张、而且只有它
            if (!dec || JxlDecoderSetParallelRunner(dec, Runner::run, &runner) != JXL_DEC_SUCCESS ||
                JxlDecoderSubscribeEvents(dec, JXL_DEC_BASIC_INFO | JXL_DEC_COLOR_ENCODING | JXL_DEC_FRAME | JXL_DEC_FULL_IMAGE) !=
                    JXL_DEC_SUCCESS ||
                JxlDecoderSetKeepOrientation(dec, JXL_TRUE) != JXL_DEC_SUCCESS ||
                JxlDecoderSetCoalescing(dec, JXL_FALSE) != JXL_DEC_SUCCESS ||
                JxlDecoderSetInput(dec, data, size) != JXL_DEC_SUCCESS)
                return Status::out_of_memory;
            JxlDecoderCloseInput(dec);

            const JxlPixelFormat format = {3, image.floating ? JXL_TYPE_FLOAT : JXL_TYPE_UINT16, JXL_NATIVE_ENDIAN, 0};
            JxlBasicInfo info;
            for (;;)
            {
                bool ok = false;
                switch (JxlDecoderProcessInput(dec))
                {
                case JXL_DEC_BASIC_INFO:
                    ok = JxlDecoderGetBasicInfo(dec, &info) == JXL_DEC_SUCCESS &&
                         info.xsize == static_cast<uint32_t>(image.width) && info.ysize == static_cast<uint32_t>(image.height) &&
                         info.num_color_channels == 3 && info.num_extra_channels == 0 && !info.have_animation &&
                         (info.exponent_bits_per_sample != 0) == image.floating;
                    break;
                case JXL_DEC_COLOR_ENCODING:
                {
                    // 有损的在码流里是另一种颜色空间，要说好解成标着的那一种；无损的存什么给什么
                    JxlColorEncoding color;
                    if (info.uses_original_profile)
                        ok = true;
                    else if (JxlDecoderGetColorAsEncodedProfile(dec, JXL_COLOR_PROFILE_TARGET_ORIGINAL, &color) != JXL_DEC_SUCCESS)
                        return Status::unsupported;
                    else
                        ok = JxlDecoderSetOutputColorProfile(dec, &color, nullptr, 0) == JXL_DEC_SUCCESS;
                    break;
                }
                case JXL_DEC_FRAME:
                {
                    JxlFrameHeader frame;
                    ok = JxlDecoderGetFrameHeader(dec, &frame) == JXL_DEC_SUCCESS && frame.is_last && !frame.layer_info.have_crop;
                    break;
                }
                case JXL_DEC_NEED_IMAGE_OUT_BUFFER:
                {
                    const JxlBitDepth depth = {JXL_BIT_DEPTH_CUSTOM, static_cast<uint32_t>(image.bits), 0};
                    ok = JxlDecoderSetImageOutCallback(dec, &format, give_row, const_cast<JxlRow *>(&on_row)) == JXL_DEC_SUCCESS &&
                         (image.floating || JxlDecoderSetImageOutBitDepth(dec, &depth) == JXL_DEC_SUCCESS);
                    break;
                }
                case JXL_DEC_FULL_IMAGE:
                    return Status::ok;
                default:
                    break;
                }
                if (!ok)
                    return runner.stopped.load() ? Status::cancelled : memory.starved() ? Status::out_of_memory : Status::corrupt;
            }
        }
    } // namespace wide
} // namespace e4pix
