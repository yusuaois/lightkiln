// 宽范围的线性 DNG → 渲染用的「宽图」：摆正、白平衡、转到线性 sRGB、编码、拆成高低两半
#ifndef E4PIX_WIDE_IMAGE_H
#define E4PIX_WIDE_IMAGE_H

#include "wide_dng.h"

namespace e4pix
{
    namespace wide
    {
        // 能装下的最亮的线性值；1 = 第一眼的白
        constexpr float kTop = 16;

        // 怎么从文件里的值得到线性 sRGB，画面是文件里的哪一块、怎么转
        struct Look
        {
            // 可见区在主图里的左上角和大小（没有转过）
            int left = 0, top = 0, width = 0, height = 0;
            // LibRaw 的 flip：0 / 3 / 5 / 6
            int flip = 0;
            // 每个通道先乘它
            float gain[3] = {1, 1, 1};
            // 再乘这个矩阵（相机 → 线性 sRGB，行优先）
            float matrix[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1};
        };

        // 线性值 → 16 位：P(线性) ÷ P(kTop)，P 是 sRGB 的编码函数，1 以上照它的幂函数延伸
        uint16_t encode(float linear);

        // 读完整张写进 out：每个像素 8 字节，前 4 个是三个通道的高 8 位和 255，后 4 个是低 8 位和 255。
        // 行优先，画面已经摆正（flip 含 4 时宽高对调）。threads 个线程各解各的块
        Status develop(const Bytes &file, const Layout &layout, const Look &look, int threads,
                       const std::function<bool()> &cancelled, uint8_t *out);
    } // namespace wide
} // namespace e4pix

#endif // E4PIX_WIDE_IMAGE_H
