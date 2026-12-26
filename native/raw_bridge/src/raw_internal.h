// e4pix_raw.cpp 和 merge_job.cpp 共用的：取消令牌、打开文件、合成时照片算哪一种
#ifndef E4PIX_RAW_INTERNAL_H
#define E4PIX_RAW_INTERNAL_H

#include "e4pix_raw.h"

#include <libraw/libraw.h>

#include <atomic>
#include <memory>
#include <mutex>

// 取消令牌（e4pix_raw.h）：requested 由别的线程置位；raw 是正在用这个令牌解码的 LibRaw（mutex 保护）
struct E4pixCancel
{
    std::atomic<int> requested{0};
    std::mutex mutex;
    LibRaw *raw = nullptr;
};

namespace e4pix
{
    namespace internal
    {
        // LibRaw 的进度回调：返回非 0 时 LibRaw 在这个检查点以 LIBRAW_CANCELLED_BY_CALLBACK 结束
        // （dcraw_process 的各个阶段之间、PPG 的三步之间、AHD 的每一条带）
        inline int cancel_progress_cb(void *data, enum LibRaw_progress, int, int)
        {
            auto *c = static_cast<E4pixCancel *>(data);
            return c && c->requested.load(std::memory_order_relaxed) ? 1 : 0;
        }

        // 解码期间把 LibRaw 登记到令牌上：e4pix_cancel_request 对它 setCancelFlag（unpack 的逐行循环查这个标志，
        // 进度回调在 unpack 里只在头尾各调一次）。离开作用域时取消登记——要在 LibRaw 析构之前，所以声明在它之后
        struct CancelScope
        {
            E4pixCancel *c;
            CancelScope(E4pixCancel *cancel, LibRaw &raw) : c(cancel)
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

        // LibRaw 用的输入流：要在 LibRaw 对象**之前**声明（流要比它活得久）
        using RawStream = std::unique_ptr<LibRaw_abstract_datastream>;

        // 打开 RAW 文件交给 raw。失败时把原因写进 result，返回 false
        bool open_raw(LibRaw &raw, const char *path, RawStream &stream, E4pixDecodeResult *result);

        // 文件用的压缩格式没有解码器时回它的名字（英文），有就回 nullptr。open_raw 之后调用
        const char *missing_decoder(LibRaw &raw);

        // 合成时这一张算哪一种（E4PIX_MERGE_KIND_*）。只看数据的性质：
        // filters = 马赛克的排列（0 = 没有），colors = 通道数，layered = 三层感光，diagonal = 像素斜着排，
        // square = 像素是方的，dng = 是 DNG，floating = 原始数据是浮点
        int merge_kind(unsigned filters, int colors, bool layered, bool diagonal, bool square, bool dng, bool floating);
    } // namespace internal
} // namespace e4pix

#endif // E4PIX_RAW_INTERNAL_H
