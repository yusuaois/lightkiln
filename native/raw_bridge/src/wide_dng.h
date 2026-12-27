// 宽范围的线性 DNG：浮点、3 通道、LinearRaw。
// 写（Writer）：半精度、256 × 256 的块、deflate 加浮点预测器；IFD0 是一张不压缩的 8 位预览，主图在 SubIFD。
// 读（probe、scan）：只认像素怎么放（块的位置、压缩、预测器、位数、黑白电平……）；
// 颜色矩阵、白平衡、拍摄信息由解码库从同一个文件里认。
// 用 JPEG XL 压缩的，整数的 LinearRaw 也认
#ifndef E4PIX_WIDE_DNG_H
#define E4PIX_WIDE_DNG_H

#include "file_io.h"

#include <cstddef>
#include <cstdint>
#include <functional>
#include <string>
#include <vector>

namespace e4pix
{
    namespace wide
    {
        // 块的边长
        constexpr int kTile = 256;

        enum class Status : int32_t
        {
            ok = 0,
            cancelled = 1,
            bad_argument = 2,
            out_of_memory = 3,
            io_failed = 4,
            // 文件坏了
            corrupt = 5,
            // 不是浮点的线性 DNG
            not_wide = 6,
            // 是，但有读不了的东西（压缩方式、通道数、位数……）
            unsupported = 7
        };

        // 写进文件的东西，都取自参考张
        struct Meta
        {
            int width = 0, height = 0;
            // 存之前每个值乘它（2 的整数次幂）
            float scale = 1;
            double baseline_exposure = 0;
            // TIFF 的方向标记，1–8；预览和主图一样没有转过
            int orientation = 1;
            // ColorMatrix1：XYZ（D65）→ 相机，行优先
            double color_matrix[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1};
            // AsShotNeutral
            double neutral[3] = {1, 1, 1};
            // 空的、0 的不写。date_time 是 "YYYY:MM:DD HH:MM:SS"
            std::string make, model, lens, software, date_time;
            double exposure_time = 0, f_number = 0, focal_length = 0;
            uint32_t iso = 0;
            // 预览：8 位 RGB，行优先；open 之后就不再用
            const uint8_t *preview = nullptr;
            int preview_width = 0, preview_height = 0;
        };

        class Writer
        {
          public:
            Writer();
            // 没有 finish 就析构：删掉写了一半的文件
            ~Writer();
            Writer(const Writer &) = delete;
            Writer &operator=(const Writer &) = delete;

            // 新建文件，写好文件头和预览
            Status open(const char *utf8_path, const Meta &meta);
            // 把 [y0, y1) 行（每行 width × 3 个 float）压成块。y0 是 kTile 的整数倍，y1 = min(y0 + kTile, height)。
            // 任意线程、任意次序；失败回 nullptr
            void *encode(int y0, int y1, const float *rgb) const;
            // 按行的次序、一次一个，写进文件。encoded 归它
            bool commit(int y0, int y1, void *encoded);
            // encode 出来又不写的
            void discard(void *encoded) const;
            // 补上块的位置，刷到盘上，关文件。失败时文件已经删掉
            Status finish();
            // 关掉并删掉
            void abandon();

          private:
            struct Impl;
            Impl *impl_;
        };

        // 字节从哪里读
        class Bytes
        {
          public:
            virtual ~Bytes() = default;
            virtual uint64_t size() const = 0;
            // 读不满算失败。几个线程会同时调
            virtual bool read(uint64_t offset, void *dst, size_t count) const = 0;
        };

        // 磁盘上的文件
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

        // 一个多项式：y = Σ coefficient[k] · x^k，x、y 都是线性值，负数都当 0
        struct Curve
        {
            // 用在 [first, end) 这几个通道上
            int first = 0, end = 3;
            int degree = 1;
            double coefficient[9] = {0, 1};
        };

        // 主图怎么放
        struct Layout
        {
            int width = 0, height = 0;
            // 浮点的，每个样本 16、24、32 位；不是的话是 8–16 位的整数（只有 JPEG XL 的）
            bool floating = true;
            int bits = 16;
            // 1 不压缩，8 deflate，52546 JPEG XL；别的读不了（probe 回 unsupported 时这里是文件里写的那个）
            int compression = 1;
            // 1、3、34894、34895
            int predictor = 1;
            bool big_endian = false;
            // 一块多大；条带时 block_width = width。最右、最下的块：分块的存满一块，条带的只存剩下的行
            bool tiled = false;
            int block_width = 0, block_height = 0;
            std::vector<uint64_t> offsets, counts;
            // 整数的先查这张表（超出去的按最后一个），空的就不查
            std::vector<uint16_t> table;
            // 读出来的值 = (存的 − black) ÷ (white − black)，再依次过这几个多项式
            float black[3] = {0, 0, 0};
            float white[3] = {1, 1, 1};
            std::vector<Curve> curves;

            size_t blocks() const { return offsets.size(); }
        };

        // 认文件头，找到主图。每个数都查过，不会让后面多要内存
        Status probe(const Bytes &file, Layout &layout);

        class Reader
        {
          public:
            Reader();
            ~Reader();
            Reader(const Reader &) = delete;
            Reader &operator=(const Reader &) = delete;

            // 解第 index 块（JPEG XL 的不行，用 scan）。它在画面里的部分是 [x, x + w) × [y, y + h)，rgb 指向 w × h × 3 个 float（行优先，
            // 有限、不小于 0），到下一次调用之前有效
            Status block(const Bytes &file, const Layout &layout, size_t index, int &x, int &y, int &w, int &h,
                         const float *&rgb);

          private:
            std::vector<uint8_t> packed_, bytes_;
            std::vector<float> rgb_;
            void *inflater_ = nullptr;
        };

        // 一块一块读完整张。on_block 回 false 就停（回 cancelled）
        Status read(const Bytes &file, const Layout &layout,
                    const std::function<bool(int x, int y, int w, int h, const float *rgb)> &on_block);

        // 几个线程一起读完整张。on_row 拿到第 y 行从 x 起的 n 个像素（有限、不小于 0），在几个线程上同时调、次序不定；
        // 每个像素只来一次，值和 threads 无关。cancelled 回 true 就停
        Status scan(const Bytes &file, const Layout &layout, int threads, const std::function<bool()> &cancelled,
                    const std::function<void(int x, int y, int n, const float *rgb)> &on_row);

        // float → 半精度（最近、平手取偶；负数、NaN 是 0；太大的是最大的有限数）和反过来
        uint16_t to_half(float value);
        float from_half(uint16_t half);
    } // namespace wide
} // namespace e4pix

#endif // E4PIX_WIDE_DNG_H
