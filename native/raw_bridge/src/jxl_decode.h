// 解 DNG 里的一段 JPEG XL：裸码流和带文件盒子的都认，按码流里标的颜色出，不转换
#ifndef E4PIX_JXL_DECODE_H
#define E4PIX_JXL_DECODE_H

#include "wide_dng.h"

namespace e4pix
{
    namespace wide
    {
        // 这一段该是什么样的，和码流里写的对不上就算坏
        struct JxlImage
        {
            int width = 0, height = 0;
            // true：给 float；false：给 uint16_t，满量程是 2^bits − 1
            bool floating = false;
            int bits = 16;
        };

        // 第 y 行从 x 起的 n 个像素，每个是 3 个 float 或者 3 个 uint16_t。会在几个线程上同时调，各给各的像素
        using JxlRow = std::function<void(size_t x, size_t y, size_t n, const void *rgb)>;

        // 用的内存有上限，按像素数算。结果和 threads 无关
        Status decode_jxl(const uint8_t *data, size_t size, const JxlImage &image, int threads,
                          const std::function<bool()> &cancelled, const JxlRow &on_row);
    } // namespace wide
} // namespace e4pix

#endif // E4PIX_JXL_DECODE_H
