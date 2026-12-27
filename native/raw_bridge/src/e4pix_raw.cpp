#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <string>
#endif

#define E4PIX_BUILDING_DLL
#include "e4pix_raw.h"
#include "jxl_decode.h"
#include "raw_internal.h"
#include "wide_image.h"

#include <libraw/libraw.h>
#include <cerrno>
#include <cstdio>
#include <cstring>
#include <cstdlib>
#include <algorithm>
#include <atomic>
#include <cmath>
#include <memory>
#include <mutex>
#include <new>
#include <thread>
#include <sys/stat.h>
#include <sys/types.h>

namespace
{
    using e4pix::internal::CancelScope;
    using e4pix::internal::Raw;

    // ---------- 内存与错误工具 ----------
    E4pixDecodeResult *alloc_result()
    {
        auto *r = static_cast<E4pixDecodeResult *>(std::calloc(1, sizeof(E4pixDecodeResult)));
        return r;
    }

    void set_error(E4pixDecodeResult *r, int code, const char *msg)
    {
        r->error_code = code != 0 ? code : -1;
        if (msg)
        {
            std::strncpy(r->error_message, msg, sizeof(r->error_message) - 1);
            r->error_message[sizeof(r->error_message) - 1] = '\0';
        }
    }

    // 文件本身打不开（不存在、没有权限、存储暂时不可用）：报告系统给的原因
    void set_open_error(E4pixDecodeResult *r, int err)
    {
        char msg[sizeof(r->error_message)];
        std::snprintf(msg, sizeof(msg), "Cannot open file: %s (errno %d)",
                      std::strerror(err), err);
        set_error(r, LIBRAW_IO_ERROR, msg);
    }

#ifndef _WIN32
    // LibRaw 0.22 默认不编 iostream 数据流（libraw.h 定义了 LIBRAW_NO_IOSTREAMS_DATASTREAM），
    // 非 Windows 上 LibRaw::open_file(const char*) 用 LibRaw_bigfile_datastream。它的构造函数
    // 在 stat() 失败时不初始化 _fsize，open_file 随后拿这个未初始化的值和文件大小上限比较
    // （open.cpp 的 open_file / open_datastream）。于是文件暂时打不开时，报什么错取决于那块
    // 堆内存里碰巧是什么：值大就是 LIBRAW_TOO_BIG「Image too big for processing」，否则是
    // IO 错误（S8 B8：PLK110 上一个 14MP 的 ARW 偶发一次，重试正常）。
    // Windows 上 LibRaw 用 LibRaw_bigfile_buffered_datastream（_fsize 初始化为 0），不受影响。
    //
    // 这里建同一种流，构造后用 fstat 取「已经打开的这个文件」的大小，打不开时记下 errno，
    // 交给 open_datastream；LibRaw 自己的 open_file 不再用。
    class FileStream : public LibRaw_bigfile_datastream
    {
    public:
        explicit FileStream(const char *path) : LibRaw_bigfile_datastream(path)
        {
            _fsize = 0;
            if (!f)
            {
                open_errno = errno != 0 ? errno : ENOENT; // fopen 失败时设置了 errno
                return;
            }
            struct stat st;
            if (fstat(fileno(f), &st) != 0)
            {
                open_errno = errno;
                std::fclose(f);
                f = nullptr;
                return;
            }
            _fsize = st.st_size;
        }

        int open_errno = 0;
    };
#endif

    // LibRaw 用的输入流。非 Windows 上由调用方持有（[open_file]），必须在 LibRaw 对象**之前**
    // 声明：LibRaw 析构时（recycle）不会释放调用方的流，流要比它活得久
    using RawStream = std::unique_ptr<LibRaw_abstract_datastream>;

    // 解码器对象有几百 KB，放在堆上：调用它的线程，栈可能比它还小。失败时把原因写进 [result]，返回空
    std::unique_ptr<Raw> new_raw(E4pixDecodeResult *result)
    {
        try
        {
            return std::unique_ptr<Raw>(new Raw);
        }
        catch (const std::bad_alloc &)
        {
            set_error(result, LIBRAW_UNSUFFICIENT_MEMORY, libraw_strerror(LIBRAW_UNSUFFICIENT_MEMORY));
            return nullptr;
        }
    }

    // 照片最多这么多像素：拼接的软件写到 5.12 亿为止
    constexpr int64_t kMaxPixels = int64_t(1) << 29;
    // 一个字节最多压得下这么多像素：压得最紧的 deflate 约 1000 比 1
    constexpr int64_t kMaxPixelsPerByte = 1000;

    // 声明的尺寸有没有可能是真的。解码时每个像素要 16 字节，所以在这之前看
    int check_size(LibRaw &raw)
    {
        const int64_t pixels = static_cast<int64_t>(raw.imgdata.sizes.raw_width) * raw.imgdata.sizes.raw_height;
        if (pixels > kMaxPixels)
            return LIBRAW_TOO_BIG;
        if (pixels / kMaxPixelsPerByte > raw.get_internal_data_pointer()->internal_data.input->size())
            return LIBRAW_DATA_ERROR;
        return LIBRAW_SUCCESS;
    }

    // 打开 RAW 文件交给 [raw]。失败时把原因写进 [result]，返回 false
    bool open_file(Raw &raw, const char *path, RawStream &stream, E4pixDecodeResult *result)
    {
        if (!path || !*path)
        {
            set_open_error(result, ENOENT);
            return false;
        }
        int err;
#ifdef _WIN32
        (void)stream;
        int wlen = MultiByteToWideChar(CP_UTF8, 0, path, -1, nullptr, 0);
        if (wlen <= 0)
        {
            err = raw.open_file(path);
        }
        else
        {
            std::wstring wpath(wlen - 1, L'\0');
            MultiByteToWideChar(CP_UTF8, 0, path, -1, &wpath[0], wlen);
            err = raw.open_file(wpath.c_str());
            // LibRaw 打不开文件时只报「Input/output error」：补上系统给的原因
            struct _stati64 st;
            if (err == LIBRAW_IO_ERROR && _wstati64(wpath.c_str(), &st) != 0)
            {
                set_open_error(result, errno);
                return false;
            }
        }
#else
        // 原生 UTF-8
        std::unique_ptr<FileStream> file;
        try
        {
            file.reset(new FileStream(path));
        }
        catch (const std::bad_alloc &)
        {
            set_error(result, LIBRAW_UNSUFFICIENT_MEMORY, libraw_strerror(LIBRAW_UNSUFFICIENT_MEMORY));
            return false;
        }
        if (!file->valid())
        {
            set_open_error(result, file->open_errno);
            return false;
        }
        stream = std::move(file);
        err = raw.open_datastream(stream.get());
#endif
        if (err == LIBRAW_SUCCESS)
            err = check_size(raw);
        if (err != LIBRAW_SUCCESS)
        {
            set_error(result, err, libraw_strerror(err));
            return false;
        }
        e4pix::internal::extend_curve(raw.imgdata.color.curve);
        raw.use_jxl(path);
        return true;
    }

    // LibRaw 认得这个文件（open 成功，相机在支持列表里），但没有它用的压缩格式的解码器：load_raw 是一个只会抛
    // LIBRAW_EXCEPTION_UNSUPPORTED_FORMAT 的占位函数，unpack() 因此返回 LIBRAW_FILE_UNSUPPORTED，说明是
    // 「Unsupported file format or not RAW file」，和「根本不是 RAW」是同一句话。get_decoder_info 在 unpack 之前
    // 就能看出来（decoder_flags 带 LIBRAW_DECODER_UNSUPPORTED_FORMAT）。LibRaw 0.22 里有三种：
    //   nikon_he_load_raw             Nikon Z 8 / Z 9 / Z f / Z6III 的高效压缩（HE / HE*：TicoRAW，基于 JPEG XS；
    //                                 tiff.cpp 按原始数据开头的 ff 10 ff 50 认出来）
    //   jxl_dng_load_raw_placeholder  JPEG XL 压缩的 DNG（要 Adobe DNG SDK，我们没有编进来）。三通道、解过马赛克的
    //                                 自己解，走到这里的是别的
    //   vc5_dng_load_raw_placeholder  GoPro 的 VC-5 DNG（要 GPR SDK，同上）
    // 返回压缩格式的名字（给用户看的，英文）；解码器支持这个文件时返回 nullptr。open_file 之后调用
    const char *unsupported_compression(LibRaw &raw)
    {
        libraw_decoder_info_t info;
        std::memset(&info, 0, sizeof(info));
        if (raw.get_decoder_info(&info) != LIBRAW_SUCCESS)
            return nullptr;
        if (!(info.decoder_flags & LIBRAW_DECODER_UNSUPPORTED_FORMAT))
            return nullptr;
        const char *name = info.decoder_name ? info.decoder_name : "";
        if (std::strstr(name, "nikon_he"))
            return "Nikon High Efficiency (HE / HE*)";
        if (std::strstr(name, "jxl_dng"))
            return raw.imgdata.idata.filters ? "JPEG XL mosaic DNG" : "JPEG XL DNG";
        if (std::strstr(name, "vc5_dng"))
            return "GoPro VC-5 DNG";
        // 以后 LibRaw 新加的占位解码器：报它的名字（静态字符串）
        return name[0] ? name : "unknown";
    }

    // 文件用的是不支持的压缩格式时把它写进 [result]（E4PIX_ERR_UNSUPPORTED_COMPRESSION，说明是格式的名字），
    // 返回 true：调用方不必再 unpack
    bool reject_unsupported_compression(LibRaw &raw, E4pixDecodeResult *result)
    {
        const char *compression = unsupported_compression(raw);
        if (!compression)
            return false;
        set_error(result, E4PIX_ERR_UNSUPPORTED_COMPRESSION, compression);
        return true;
    }

    // 宽范围的线性 DNG（见 E4pixDecodeResult::wide）
    bool is_wide(LibRaw &raw)
    {
        const auto &d = raw.imgdata.idata;
        return raw.is_floating_point() && d.dng_version && !d.filters && d.colors == 3;
    }

    void copy_metadata(LibRaw &raw, E4pixDecodeResult *r)
    {
        const auto &d = raw.imgdata;

        // LibRaw flip 位域（0/3/5/6），不是 EXIF 1-8
        r->orientation = d.sizes.flip;
        r->iso = static_cast<int32_t>(d.other.iso_speed);
        r->shutter = d.other.shutter;
        r->aperture = d.other.aperture;
        r->focal_length = d.other.focal_len;
        r->timestamp = static_cast<int64_t>(d.other.timestamp);

        std::strncpy(r->camera_make, d.idata.make, sizeof(r->camera_make) - 1);
        std::strncpy(r->camera_model, d.idata.model, sizeof(r->camera_model) - 1);
        if (d.lens.Lens[0])
        {
            std::strncpy(r->lens_model, d.lens.Lens, sizeof(r->lens_model) - 1);
        }

        // 相机记录的 as-shot 白平衡乘数
        for (int i = 0; i < 4; ++i)
        {
            r->cam_mul[i] = d.color.cam_mul[i];
        }

        // CA 校正系数（由 e4pix_set_ca_correction 在解码前设定，
        // 作为 params.aber[] 而非图像元数据存储）
        r->ca_red = 0.0f;
        r->ca_blue = 0.0f;

        // ── 镜头元数据（makernotes）──
        // 卡口名称映射（LibRaw 内部枚举 → 可读字符串）
        const auto &mn = d.lens.makernotes;
        if (mn.Lens[0])
        {
            std::strncpy(r->lens_make, mn.Lens, sizeof(r->lens_make) - 1);
        }
        // LensFormat / CameraFormat — 直接存为数字或者用宏名
        std::snprintf(r->lens_format, sizeof(r->lens_format), "%u", mn.LensFormat);
        std::snprintf(r->camera_mount, sizeof(r->camera_mount), "%u", mn.CameraMount);
        r->min_focal = mn.MinFocal;
        r->max_focal = mn.MaxFocal;
        r->min_focus_distance = mn.MinFocusDistance;
        r->max_aperture = mn.MaxAp4MinFocal;
        r->min_aperture = mn.MinAp4MaxFocal;
        std::snprintf(r->focal_type, sizeof(r->focal_type), "%hd", mn.FocalType);

        // 也尝试从 d.lens 获取焦距范围
        if (r->min_focal <= 0.0f && d.lens.MinFocal > 0.0f)
            r->min_focal = d.lens.MinFocal;
        if (r->max_focal <= 0.0f && d.lens.MaxFocal > 0.0f)
            r->max_focal = d.lens.MaxFocal;

        // LensMount — 使用数字 ID
        std::snprintf(r->lens_mount, sizeof(r->lens_mount), "%u", mn.LensMount);

        r->wide = is_wide(raw);
    }

    // ── CA 校正全局状态（被 e4pix_set_ca_correction 和 decode_internal 共享）──
    static float s_ca_red = 0.0f;
    static float s_ca_blue = 0.0f;
    static bool s_ca_enabled = false;

    // ---------- 预设处理参数 ----------
    // 输出 LINEAR 光，gamma=1
    void configure_for_develop(LibRaw &raw, bool half_size, int output_bps, int quality)
    {
        auto &p = raw.imgdata.params;

        p.half_size = half_size ? 1 : 0; // half size
        p.use_camera_wb = 1;             // 相机白平衡
        p.use_auto_wb = 0;
        p.output_bps = output_bps;
        p.output_color = 1;                   // sRGB 色彩矩阵
        p.no_auto_bright = 1;                 // 不自动拉伸亮度
        p.gamm[0] = 1.0;                      // gamma_power = 1
        p.gamm[1] = 1.0;                      // gamma_slope
        p.user_qual = (quality == 1) ? 3 : 2; // 3=AHD, 2=PPG
        p.no_interpolation = 0;
    }

    // S0（规范空间 C 的网格）：非 half-size 解码、按 flip 摆正后的输出尺寸。open_file 之后、
    // unpack 之前调用；参数与 e4pix_decode_preview / e4pix_decode_full 相同（S4：11 个真实样本
    // 包括竖拍、像素非方形的 D1X、Fuji SuperCCD 全部与解码输出一致）。不设置 aber：S4 测得
    // 开不开 CA 尺寸都一样，但 aber 必须在 open_file 之后设置（否则 open_datastream 会把宽高
    // 截成偶数），这里保持与解码相同的顺序
    void fill_s0(LibRaw &raw, E4pixDecodeResult *r)
    {
        configure_for_develop(raw, /*half_size=*/false, /*output_bps=*/16, /*quality=*/0);
        int w = 0, h = 0, colors = 0, bps = 0;
        raw.get_mem_image_format(&w, &h, &colors, &bps);
        r->s0_width = w;
        r->s0_height = h;
    }

    // 解码
    E4pixDecodeResult *decode_internal(const char *path, bool half_size, int output_bps, int quality)
    {
        auto *result = alloc_result();
        if (!result)
            return nullptr;

        RawStream stream; // 在 raw 之前声明，见 open_file
        const std::unique_ptr<Raw> holder = new_raw(result);
        if (!holder)
            return result;
        Raw &raw = *holder;
        if (!open_file(raw, path, stream, result))
            return result;
        int err = 0;

        if (reject_unsupported_compression(raw, result))
        {
            raw.recycle();
            return result;
        }

        fill_s0(raw, result);
        configure_for_develop(raw, half_size, output_bps, quality);

        // 应用 CA 校正参数（aber[0]=red, aber[2]=blue）
        if (s_ca_enabled)
        {
            raw.imgdata.params.aber[0] = s_ca_red;
            raw.imgdata.params.aber[2] = s_ca_blue;
        }

        err = raw.unpack();
        if (err != LIBRAW_SUCCESS)
        {
            set_error(result, err, libraw_strerror(err));
            raw.recycle();
            return result;
        }

        err = raw.dcraw_process();
        if (err != LIBRAW_SUCCESS)
        {
            set_error(result, err, libraw_strerror(err));
            raw.recycle();
            return result;
        }

        int makemem_err = 0;
        libraw_processed_image_t *img = raw.dcraw_make_mem_image(&makemem_err);
        if (!img)
        {
            set_error(result, makemem_err,
                      makemem_err ? libraw_strerror(makemem_err) : "make_mem_image returned null");
            raw.recycle();
            return result;
        }

        if (img->type != LIBRAW_IMAGE_BITMAP)
        {
            set_error(result, -1001, "Expected bitmap output, got compressed type");
            LibRaw::dcraw_clear_mem(img);
            raw.recycle();
            return result;
        }

        // 拷贝像素数据
        result->width = img->width;
        result->height = img->height;
        result->channels = img->colors;
        result->bits_per_channel = img->bits;
        result->pixels_size = img->data_size;
        result->pixels = static_cast<uint8_t *>(std::malloc(img->data_size));
        if (!result->pixels)
        {
            set_error(result, -1002, "Out of memory copying pixels");
            LibRaw::dcraw_clear_mem(img);
            raw.recycle();
            return result;
        }
        std::memcpy(result->pixels, img->data, img->data_size);

        copy_metadata(raw, result);

        LibRaw::dcraw_clear_mem(img);
        raw.recycle();

        result->error_code = 0;
        return result;
    }

    // 像素自己读，颜色和方向是 LibRaw 从同一个文件里认的
    void decode_wide(const char *path, LibRaw &raw, E4pixCancel *cancel, E4pixDecodeResult *result)
    {
        using namespace e4pix::wide;
        const auto &d = raw.imgdata;
        Look look;
        look.left = d.sizes.left_margin;
        look.top = d.sizes.top_margin;
        look.width = d.sizes.width;
        look.height = d.sizes.height;
        look.flip = d.sizes.flip;
        const float *wb = d.color.cam_mul;
        const float least = std::min(wb[0], std::min(wb[1], wb[2]));
        const float ev = d.color.dng_levels.baseline_exposure;
        const float exposure = ev > -100 ? std::exp2(ev) : 1; // 文件里没有时 LibRaw 给 −999
        for (int c = 0; c < 3; c++)
        {
            look.gain[c] = exposure * (least > 0 ? wb[c] / least : 1);
            for (int k = 0; k < 3; k++)
                look.matrix[c * 3 + k] = d.color.rgb_cam[c][k];
        }

        const size_t bytes = static_cast<size_t>(look.width) * static_cast<size_t>(look.height) * 8;
        std::unique_ptr<uint8_t, decltype(&std::free)> pixels(nullptr, &std::free);
        FileBytes file;
        Layout layout;
        Status status = file.open(path) ? probe(file, layout) : Status::io_failed;
        if (status == Status::ok)
        {
            pixels.reset(static_cast<uint8_t *>(std::malloc(bytes)));
            const int threads = e4pix::internal::decode_threads();
            const auto cancelled = [cancel] { return cancel && cancel->requested.load() != 0; };
            status = pixels ? develop(file, layout, look, threads, cancelled, pixels.get()) : Status::out_of_memory;
        }
        switch (status)
        {
        case Status::ok:
            break;
        case Status::cancelled:
            return set_error(result, E4PIX_ERR_CANCELLED, "Cancelled");
        case Status::out_of_memory:
            return set_error(result, -1002, "Out of memory reading pixels");
        case Status::io_failed:
            return set_error(result, LIBRAW_IO_ERROR, "Cannot read file");
        case Status::unsupported:
            return set_error(result, E4PIX_ERR_UNSUPPORTED_COMPRESSION, "floating point DNG");
        default:
            return set_error(result, LIBRAW_DATA_ERROR, "Damaged floating point DNG");
        }

        copy_metadata(raw, result);
        const bool turned = look.flip & 4;
        result->width = turned ? look.height : look.width;
        result->height = turned ? look.width : look.height;
        result->channels = 8;
        result->bits_per_channel = 8;
        result->pixels = pixels.release();
        result->pixels_size = bytes;
    }

    // 预览里从 (x, y) 起的 n 个 RGB 写到转正以后的位置：flip 的 1、2、4 位依次是左右翻、上下翻、行列对调，
    // 按这个次序做。width、height 是转正以前的
    template <typename T>
    void put_upright(uint8_t *out, size_t width, size_t height, int flip, size_t x, size_t y, size_t n, const T *rgb)
    {
        const size_t row = flip & 2 ? height - 1 - y : y;
        for (size_t i = 0; i < n; i++, rgb += 3)
        {
            const size_t column = flip & 1 ? width - 1 - x - i : x + i;
            uint8_t *to = out + (flip & 4 ? column * height + row : row * width + column) * 3;
            for (size_t c = 0; c < 3; c++)
                to[c] = static_cast<uint8_t>(rgb[c]);
        }
    }

    // JPEG XL 的内嵌预览解成 8 位 RGB，转正
    void decode_jxl_thumb(LibRaw &raw, E4pixDecodeResult *result)
    {
        using namespace e4pix::wide;
        constexpr size_t kMaxPixels = size_t(1) << 27;
        const auto &thumb = raw.imgdata.thumbnail;
        const size_t width = thumb.twidth, height = thumb.theight, pixels = width * height;
        const int flip = raw.imgdata.sizes.flip;
        if (pixels && pixels <= kMaxPixels)
            result->pixels = static_cast<uint8_t *>(std::malloc(pixels * 3));
        const auto put = [&](size_t x, size_t y, size_t n, const void *rgb) {
            put_upright(result->pixels, width, height, flip, x, y, n, static_cast<const uint16_t *>(rgb));
        };
        const JxlImage image = {static_cast<int>(width), static_cast<int>(height), false, 8};
        if (!result->pixels || decode_jxl(reinterpret_cast<const uint8_t *>(thumb.thumb), thumb.tlength, image,
                                          e4pix::internal::decode_threads(), nullptr, put) != Status::ok)
            return set_error(result, LIBRAW_UNSUPPORTED_THUMBNAIL, libraw_strerror(LIBRAW_UNSUPPORTED_THUMBNAIL));
        result->is_embedded_thumb = 1;
        result->width = static_cast<int32_t>(flip & 4 ? height : width);
        result->height = static_cast<int32_t>(flip & 4 ? width : height);
        result->channels = 3;
        result->bits_per_channel = 8;
        result->pixels_size = pixels * 3;
        copy_metadata(raw, result);
    }

    // 解码成 8 位 sRGB 的 RGBA（阶段 6 子步骤 g）。
    //
    // 像素与 decode_internal 的 16 位结果经 lut 查表之后逐字节相同：16 位的值由同一个 LibRaw::copy_mem_image
    // 给出（dcraw_make_mem_image 内部调用的就是它），lut 是调用方的同一张表。
    //
    // 峰值内存（每像素字节）：decode_internal 是 LibRaw 的工作缓冲 8 + 原始数据 2 + dcraw_make_mem_image 的 6 +
    // 再 memcpy 一份的 6 = 22；这里是 8 + 2 + 自己的 6 = 16，LibRaw 释放之后原地转成 4。结果留在这块内存里，
    // 调用方只拿地址（不再拷进调用方的堆、不再整份发给另一个线程）
    // 取消：见 e4pix_raw.h 的 E4pixCancel。每一步之前查一次；LibRaw 自己在检查点返回 LIBRAW_CANCELLED_BY_CALLBACK
    E4pixDecodeResult *decode_rgba8_internal(const char *path, int quality, const uint8_t *lut, E4pixCancel *cancel)
    {
        auto *result = alloc_result();
        if (!result)
            return nullptr;
        if (!lut)
        {
            set_error(result, -1004, "lut is null");
            return result;
        }

        RawStream stream; // 在 raw 之前声明，见 open_file
        const std::unique_ptr<Raw> holder = new_raw(result);
        if (!holder)
            return result;
        Raw &raw = *holder;
        CancelScope scope(cancel, raw); // 在 raw 之后声明：先于它析构
        // 被取消：统一报 E4PIX_ERR_CANCELLED（LibRaw 报的是 LIBRAW_CANCELLED_BY_CALLBACK）
        auto cancelled = [&](int err) {
            if (err != LIBRAW_CANCELLED_BY_CALLBACK && !scope.requested())
                return false;
            set_error(result, E4PIX_ERR_CANCELLED, "Cancelled");
            return true;
        };
        if (cancelled(LIBRAW_SUCCESS))
            return result;
        if (!open_file(raw, path, stream, result))
        {
            cancelled(LIBRAW_SUCCESS); // 打开途中被取消的也报 E4PIX_ERR_CANCELLED
            return result;
        }

        if (is_wide(raw))
        {
            fill_s0(raw, result);
            decode_wide(path, raw, cancel, result);
            return result;
        }

        if (reject_unsupported_compression(raw, result))
        {
            raw.recycle();
            return result;
        }

        fill_s0(raw, result);
        configure_for_develop(raw, /*half_size=*/false, /*output_bps=*/16, quality);
        if (s_ca_enabled)
        {
            raw.imgdata.params.aber[0] = s_ca_red;
            raw.imgdata.params.aber[2] = s_ca_blue;
        }

        int err = raw.unpack();
        if (err != LIBRAW_SUCCESS || scope.requested())
        {
            if (!cancelled(err))
                set_error(result, err, libraw_strerror(err));
            raw.recycle();
            return result;
        }

        err = raw.dcraw_process();
        if (err != LIBRAW_SUCCESS || scope.requested())
        {
            if (!cancelled(err))
                set_error(result, err, libraw_strerror(err));
            raw.recycle();
            return result;
        }

        // 与 dcraw_make_mem_image 相同的格式和步长
        int w = 0, h = 0, colors = 0, bps = 0;
        raw.get_mem_image_format(&w, &h, &colors, &bps);
        if (w <= 0 || h <= 0 || bps != 16 || (colors != 3 && colors != 1))
        {
            set_error(result, -1001, "Expected 16-bit RGB or gray output");
            raw.recycle();
            return result;
        }
        const size_t n = static_cast<size_t>(w) * static_cast<size_t>(h);
        const size_t in_px = static_cast<size_t>(colors) * 2; // 一个像素的 16 位数据字节数
        // 灰度（1 个分量，2 字节）转成 RGBA（4 字节）不能原地做：按 4 字节分配，数据放在后半段
        const size_t alloc = n * (in_px > 4 ? in_px : 4);
        auto *buf = static_cast<uint8_t *>(std::malloc(alloc));
        if (!buf)
        {
            set_error(result, -1002, "Out of memory copying pixels");
            raw.recycle();
            return result;
        }
        uint8_t *src = buf + (alloc - n * in_px);
        err = raw.copy_mem_image(src, static_cast<int>(static_cast<size_t>(w) * in_px), /*bgr=*/0);
        if (err != LIBRAW_SUCCESS || scope.requested())
        {
            std::free(buf);
            if (!cancelled(err))
                set_error(result, err, libraw_strerror(err));
            raw.recycle();
            return result;
        }

        copy_metadata(raw, result);
        // 工作缓冲先放掉，再转换
        raw.recycle();

        // 原地 16 位 → 8 位 RGBA：第 i 个像素读 src + in_px·i 起的 in_px 字节，写 buf + 4i 起的 4 字节。
        // RGB（in_px = 6，src = buf）：写的位置 4i + 3 < 6i + 6，不会盖住还没读的像素；
        // 灰度（in_px = 2，src = buf + 2n）：写的位置 4i + 3 < 2n + 2i + 2 ⇔ i < n − 0.5，同样不会。
        // 每 100 万像素查一次取消
        const size_t chunk = static_cast<size_t>(1) << 20;
        for (size_t begin = 0; begin < n; begin += chunk)
        {
            if (scope.requested())
            {
                std::free(buf);
                cancelled(LIBRAW_SUCCESS);
                return result;
            }
            const size_t end = std::min(n, begin + chunk);
            if (colors == 3)
            {
                for (size_t i = begin; i < end; i++)
                {
                    uint16_t px[3];
                    std::memcpy(px, src + 6 * i, 6);
                    uint8_t *o = buf + 4 * i;
                    o[0] = lut[px[0]];
                    o[1] = lut[px[1]];
                    o[2] = lut[px[2]];
                    o[3] = 255;
                }
            }
            else
            {
                for (size_t i = begin; i < end; i++)
                {
                    uint16_t v;
                    std::memcpy(&v, src + 2 * i, 2);
                    const uint8_t g = lut[v];
                    uint8_t *o = buf + 4 * i;
                    o[0] = g;
                    o[1] = g;
                    o[2] = g;
                    o[3] = 255;
                }
            }
        }
        // 缩到 4 字节 / 像素（缩小失败时原来的块仍然有效）
        if (alloc > n * 4)
        {
            if (auto *small = static_cast<uint8_t *>(std::realloc(buf, n * 4)))
                buf = small;
        }

        result->width = w;
        result->height = h;
        result->channels = 4;
        result->bits_per_channel = 8;
        result->pixels = buf;
        result->pixels_size = n * 4;
        result->error_code = 0;
        return result;
    }

} // namespace

int e4pix::internal::decode_threads()
{
    return static_cast<int>(std::min(std::max(std::thread::hardware_concurrency(), 1u), 8u));
}

void e4pix::internal::Raw::use_jxl(const char *path)
{
    const auto &d = imgdata.idata;
    const char *decoder = unpack_function_name();
    if (!decoder || !std::strstr(decoder, "jxl_dng") || d.filters || d.colors != 3 || is_floating_point())
        return;
    path_ = path;
    load_raw = static_cast<void (LibRaw::*)()>(&Raw::load_jxl);
}

// LibRaw 已经备好 image：可见区那么宽，每个像素 4 个数，全是 0
void e4pix::internal::Raw::load_jxl()
{
    using namespace e4pix::wide;
    const auto &size = imgdata.sizes;
    const int left = size.left_margin, top = size.top_margin, width = size.width, height = size.height;
    FileBytes file;
    Layout layout;
    Status status = file.open(path_.c_str()) ? probe(file, layout) : Status::io_failed;
    if (status == Status::ok && (layout.width != size.raw_width || layout.height != size.raw_height))
        status = Status::unsupported;
    if (status == Status::ok)
    {
        // 换回存的那种数：黑白电平还由 LibRaw 去减、去除
        float unit[3];
        for (int c = 0; c < 3; c++)
            unit[c] = layout.white[c] - layout.black[c];
        const auto cancelled = [this] {
            return callbacks.progress_cb && callbacks.progress_cb(callbacks.progresscb_data, LIBRAW_PROGRESS_LOAD_RAW, 0, 2) != 0;
        };
        status = scan(file, layout, decode_threads(), cancelled, [&](int x, int y, int n, const float *rgb) {
            if (y < top || y >= top + height)
                return;
            ushort(*row)[4] = imgdata.image + static_cast<size_t>(y - top) * static_cast<size_t>(width);
            for (int i = std::max(0, left - x); i < std::min(n, left + width - x); i++)
                for (int c = 0; c < 3; c++)
                    row[x + i - left][c] =
                        static_cast<ushort>(std::min(rgb[i * 3 + c] * unit[c] + layout.black[c] + 0.5f, 65535.0f));
        });
    }
    switch (status)
    {
    case Status::ok:
        return;
    case Status::cancelled:
        throw LIBRAW_EXCEPTION_CANCELLED_BY_CALLBACK;
    case Status::out_of_memory:
        throw LIBRAW_EXCEPTION_ALLOC;
    case Status::io_failed:
        throw LIBRAW_EXCEPTION_IO_EOF;
    case Status::unsupported:
        throw LIBRAW_EXCEPTION_UNSUPPORTED_FORMAT;
    default:
        throw LIBRAW_EXCEPTION_DECODE_RAW;
    }
}

bool e4pix::internal::open_raw(Raw &raw, const char *path, RawStream &stream, E4pixDecodeResult *result)
{
    return open_file(raw, path, stream, result);
}

const char *e4pix::internal::missing_decoder(LibRaw &raw)
{
    return unsupported_compression(raw);
}

// [jxl]：挑最大的一张时，JPEG XL 的也算在里面
static E4pixDecodeResult *extract_thumb(const char *path, bool jxl)
{
    auto *result = alloc_result();
    if (!result)
        return nullptr;

    RawStream stream; // 在 raw 之前声明，见 open_file
    const std::unique_ptr<Raw> holder = new_raw(result);
    if (!holder)
        return result;
    Raw &raw = *holder;
    if (jxl)
        raw.imgdata.rawparams.options |= LIBRAW_RAWOPTIONS_ALLOW_JPEGXL_PREVIEWS;
    if (!open_file(raw, path, stream, result))
        return result;
    int err = 0;

    fill_s0(raw, result);
    err = raw.unpack_thumb();
    if (err != LIBRAW_SUCCESS)
    {
        set_error(result, err, libraw_strerror(err));
        raw.recycle();
        return result;
    }

    if (raw.imgdata.thumbnail.tformat == LIBRAW_THUMBNAIL_JPEGXL)
    {
        decode_jxl_thumb(raw, result);
        raw.recycle();
        return result;
    }

    int makemem_err = 0;
    libraw_processed_image_t *thumb = raw.dcraw_make_mem_thumb(&makemem_err);
    if (!thumb)
    {
        set_error(result, makemem_err,
                  makemem_err ? libraw_strerror(makemem_err) : "no thumbnail");
        raw.recycle();
        return result;
    }

    // JPEG 自己带着方向；没有压缩的 RGB 不带，在这里转正
    const size_t width = thumb->width, height = thumb->height;
    const bool rgb = thumb->type == LIBRAW_IMAGE_BITMAP && thumb->colors == 3 && thumb->data_size == width * height * 3;
    const int flip = rgb ? raw.imgdata.sizes.flip : 0;
    result->is_embedded_thumb = 1;
    result->thumb_format = (thumb->type == LIBRAW_IMAGE_JPEG) ? 1 : 0;
    result->width = static_cast<int32_t>(flip & 4 ? height : width);
    result->height = static_cast<int32_t>(flip & 4 ? width : height);
    result->channels = thumb->colors;
    result->bits_per_channel = thumb->bits;
    result->pixels_size = thumb->data_size;
    result->pixels = static_cast<uint8_t *>(std::malloc(thumb->data_size));
    if (result->pixels && flip)
    {
        for (size_t y = 0; y < height; y++)
            put_upright(result->pixels, width, height, flip, 0, y, width, thumb->data + y * width * 3);
    }
    else if (result->pixels)
    {
        std::memcpy(result->pixels, thumb->data, thumb->data_size);
    }
    else
    {
        set_error(result, -1002, "OOM");
    }

    copy_metadata(raw, result);

    LibRaw::dcraw_clear_mem(thumb);
    raw.recycle();
    return result;
}

extern "C" E4pixDecodeResult *e4pix_extract_thumb(const char *path)
{
    auto *result = extract_thumb(path, /*jxl=*/true);
    if (!result || result->error_code != LIBRAW_UNSUPPORTED_THUMBNAIL)
        return result;
    // 最大的那张解不了：不要 JPEG XL 的，再挑一张
    e4pix_free_result(result);
    return extract_thumb(path, /*jxl=*/false);
}

extern "C" E4pixDecodeResult *e4pix_decode_preview_fast(const char *path)
{
    fprintf(stderr, "[e4pix] preview_fast called\n");
    fflush(stderr);
    return decode_internal(path, /*half_size=*/true, /*bps=*/16, /*quality=*/0);
}

extern "C" E4pixDecodeResult *e4pix_decode_preview(const char *path)
{
    fprintf(stderr, "[e4pix] preview called\n");
    fflush(stderr);
    return decode_internal(path, /*half_size=*/false, /*bps=*/16, /*quality=*/0);
}

extern "C" E4pixDecodeResult *e4pix_decode_full(const char *path)
{
    return decode_internal(path, /*half_size=*/false, /*bps=*/16, /*quality=*/1);
}

extern "C" E4pixDecodeResult *e4pix_decode_rgba8(const char *path, int32_t quality, const uint8_t *lut,
                                                 E4pixCancel *cancel)
{
    return decode_rgba8_internal(path, quality, lut, cancel);
}

extern "C" E4pixCancel *e4pix_cancel_new(void)
{
    return new (std::nothrow) E4pixCancel();
}

extern "C" void e4pix_cancel_request(E4pixCancel *cancel)
{
    if (!cancel)
        return;
    cancel->requested.store(1);
    std::lock_guard<std::mutex> lock(cancel->mutex);
    if (cancel->raw)
        cancel->raw->setCancelFlag();
}

extern "C" void e4pix_cancel_free(E4pixCancel *cancel)
{
    delete cancel;
}

extern "C" void e4pix_free_pixels(void *pixels)
{
    std::free(pixels);
}

extern "C" E4pixDecodeResult *e4pix_read_metadata(const char *path)
{
    auto *result = alloc_result();
    if (!result)
        return nullptr;

    RawStream stream; // 在 raw 之前声明，见 open_file
    const std::unique_ptr<Raw> holder = new_raw(result);
    if (!holder)
        return result;
    Raw &raw = *holder;
    if (!open_file(raw, path, stream, result))
        return result;

    // width / height 维持原意（传感器可见区）；S0 在 s0_width / s0_height
    result->width = raw.imgdata.sizes.width;
    result->height = raw.imgdata.sizes.height;
    result->channels = 3;
    result->bits_per_channel = 0; // 未解码
    fill_s0(raw, result);
    copy_metadata(raw, result);
    raw.recycle();

    result->error_code = 0;
    return result;
}

extern "C" void e4pix_free_result(E4pixDecodeResult *result)
{
    if (!result)
        return;
    if (result->pixels)
    {
        std::free(result->pixels);
        result->pixels = nullptr;
    }
    std::free(result);
}

// ──────────────────────────────────────────────────────────────────────
// CA 校正设置（修改全局 aber[]，影响后续所有 decode 调用）
// ──────────────────────────────────────────────────────────────────────
extern "C" void e4pix_set_ca_correction(int enabled, float ca_red, float ca_blue)
{
    s_ca_enabled = (enabled != 0);
    s_ca_red = ca_red;
    s_ca_blue = ca_blue;
}

// ──────────────────────────────────────────────────────────────────────
// 镜头元数据读取（不解码像素，仅返回镜头信息）
// ──────────────────────────────────────────────────────────────────────
extern "C" E4pixDecodeResult *e4pix_read_lens_metadata(const char *path)
{
    auto *result = alloc_result();
    if (!result)
        return nullptr;

    RawStream stream; // 在 raw 之前声明，见 open_file
    const std::unique_ptr<Raw> holder = new_raw(result);
    if (!holder)
        return result;
    Raw &raw = *holder;
    if (!open_file(raw, path, stream, result))
        return result;
    int err = 0;

    if (reject_unsupported_compression(raw, result))
    {
        raw.recycle();
        return result;
    }

    fill_s0(raw, result);
    // 仅 unpack（不解码），读取元数据后即可获取 lens 信息
    err = raw.unpack();
    if (err != LIBRAW_SUCCESS)
    {
        set_error(result, err, libraw_strerror(err));
        raw.recycle();
        return result;
    }

    result->width = raw.imgdata.sizes.width;
    result->height = raw.imgdata.sizes.height;
    result->channels = 3;
    result->bits_per_channel = 0; // 未解码
    copy_metadata(raw, result);
    raw.recycle();

    result->error_code = 0;
    return result;
}

extern "C" const char *e4pix_libraw_version(void)
{
    return LibRaw::version();
}