// 合成核心：几张曝光不同、相机颜色空间的线性 RGB → 一张浮点的线性 RGB。
// 只吃缓冲区和参数：不碰文件，不碰解码库。
//
// 单位：线性值 = 像素 × Frame::scale，参考张的满量程 = 1，没有乘白平衡。结果用同一个单位。
// 坐标：整数下标 = 像素中心。小图的一格盖全尺寸的 kCell × kCell 个像素，
// 格 (i, j) 的中心在全尺寸的 (kCell·i + (kCell − 1) / 2, kCell·j + (kCell − 1) / 2)
#ifndef E4PIX_HDR_MERGE_H
#define E4PIX_HDR_MERGE_H

#include <atomic>
#include <cstddef>
#include <cstdint>

namespace e4pix
{
    namespace merge
    {
        constexpr int kCell = 4;
        constexpr int kMaxFrames = 9;

        // 结果亮度的直方图：第 0 格是 log2 亮度 < kHistMinLog2 的（含 0），之后每档 kHistPerStop 格，
        // 最后一格是 ≥ kHistMinLog2 + kHistStops 的
        constexpr int kHistMinLog2 = -16;
        constexpr int kHistStops = 24;
        constexpr int kHistPerStop = 8;
        constexpr int kHistBins = kHistStops * kHistPerStop + 2;

        // 全尺寸的 n 个像素是几格
        inline int cells(int n) { return (n + kCell - 1) / kCell; }

        // 一张的全尺寸像素
        class PixelSource
        {
          public:
            virtual ~PixelSource() = default;
            // 把 [x, x + w) × [y, y + h) 读进 dst（行优先，每个像素 3 个 uint16：R、G、B）。
            // 几个线程会同时调。读不出来回 false
            virtual bool read(int x, int y, int w, int h, uint16_t *dst) = 0;
        };

        struct Frame
        {
            PixelSource *pixels = nullptr;
            // 像素 × scale[c] = 线性值
            float scale[3] = {1, 1, 1};
            // 各通道的饱和线（线性值）
            float sat[3] = {1, 1, 1};
            // 相对参考张的曝光（参考张 = 1）
            double exposure = 1;
            // 这一张 → 参考张（3×3，行优先）。identity 为 true 时不看 matrix，不重新取样
            bool identity = true;
            double matrix[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1};
            // 小图，各 cells(width) × cells(height) × 3 个 uint16，没有对齐过：
            // thumb 是格内的平均（× scale = 线性值）；
            // cell_max 是格内每个通道原始数据的最大值（× cell_scale = 线性值）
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
            // 参考张是第几张：它不取样，exposure = 1，identity = true
            int reference = 0;
            Deghost deghost = Deghost::medium;
            // 削顶的格向外再算上几格（解马赛克的半径 r 个像素：⌈r / kCell⌉ + 1）
            int clip_grow_cells = 2;
            // 参考张的白平衡系数：全都削顶的地方按它抬成白的
            float wb[3] = {1, 1, 1};
            // 结果 → 亮度，记直方图用
            float luma[3] = {0.25f, 0.5f, 0.25f};
            // 估噪声：满阱（电子）、读出噪声（电子）
            double full_well = 50000;
            double read_noise = 3;
            // 一条带多少行；结果和它、和线程数逐位无关
            int strip_rows = 256;
            int threads = 1;
        };

        // 收结果的一方
        class StripSink
        {
          public:
            virtual ~StripSink() = default;
            // [y0, y1) 行的结果（每行 width × 3 个 float）。任意线程、任意次序。
            // 回的东西原样交给 commit；失败回 nullptr
            virtual void *encode(int y0, int y1, const float *rgb) = 0;
            // 按行的次序、一次一个。失败回 false。encoded 归它
            virtual bool commit(int y0, int y1, void *encoded) = 0;
            // encode 出来又轮不到 commit 的（取消、出错）
            virtual void discard(void *encoded) = 0;
        };

        struct Result
        {
            // 判成「动了」的块占多少（去重影关着时是 0）
            double moved_share = 0;
            // 大半都判成动了（多半是没对齐）：没有照做，按没动合的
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

        // 合成。cancel 非 0 时在下一条带之前停；rows_done 记做完了多少行（给别的线程看）
        Status merge(const Frame *frames, int count, const Options &options, StripSink &sink,
                     const std::atomic<int> *cancel, std::atomic<int> *rows_done, Result *result);

        struct Ratio
        {
            // b 的曝光 ÷ a 的曝光；没有能比的像素时是 0
            double ratio = 0;
            // 用上的样本占全部的多少
            double share = 0;
        };

        // 用两张的小图量曝光比。两张的 matrix 都对着同一张参考（没有对齐过就都是 identity）
        Ratio exposure_ratio(const Frame &a, const Frame &b, int width, int height);

        // 在一个通道的直方图上找饱和的堆积：最上面 0.5 % × nominal 宽的一段里的样本多于万分之一，
        // 而且比它下面同样宽的一段多一倍以上。回堆积的下沿；没有堆积回 −1。
        // histogram[v] = 值为 v 的样本数（减黑之后），nominal = 标称的满量程
        int pile_up(const uint32_t *histogram, int size, int nominal);
    } // namespace merge
} // namespace e4pix

#endif // E4PIX_HDR_MERGE_H
