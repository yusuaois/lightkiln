#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <string>
#endif

#define E4PIX_BUILDING_DLL
#include "e4pix_raw.h"

#include <libraw/libraw.h>
#include <cerrno>
#include <cstdio>
#include <cstring>
#include <cstdlib>
#include <algorithm>
#include <memory>
#include <new>
#include <sys/stat.h>
#include <sys/types.h>

namespace
{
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

    // 打开 RAW 文件交给 [raw]。失败时把原因写进 [result]，返回 false
    bool open_file(LibRaw &raw, const char *path, RawStream &stream, E4pixDecodeResult *result)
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
        if (err != LIBRAW_SUCCESS)
        {
            set_error(result, err, libraw_strerror(err));
            return false;
        }
        return true;
    }

    // LibRaw 认得这个文件（open 成功，相机在支持列表里），但没有它用的压缩格式的解码器：load_raw 是一个只会抛
    // LIBRAW_EXCEPTION_UNSUPPORTED_FORMAT 的占位函数，unpack() 因此返回 LIBRAW_FILE_UNSUPPORTED，说明是
    // 「Unsupported file format or not RAW file」，和「根本不是 RAW」是同一句话。get_decoder_info 在 unpack 之前
    // 就能看出来（decoder_flags 带 LIBRAW_DECODER_UNSUPPORTED_FORMAT）。LibRaw 0.22 里有三种：
    //   nikon_he_load_raw             Nikon Z 8 / Z 9 / Z f / Z6III 的高效压缩（HE / HE*：TicoRAW，基于 JPEG XS；
    //                                 tiff.cpp 按原始数据开头的 ff 10 ff 50 认出来）
    //   jxl_dng_load_raw_placeholder  JPEG XL 压缩的 DNG（要 Adobe DNG SDK，我们没有编进来）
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
            return "JPEG XL DNG";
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
        LibRaw raw;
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

} // namespace

extern "C" E4pixDecodeResult *e4pix_extract_thumb(const char *path)
{
    auto *result = alloc_result();
    if (!result)
        return nullptr;

    RawStream stream; // 在 raw 之前声明，见 open_file
    LibRaw raw;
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

    int makemem_err = 0;
    libraw_processed_image_t *thumb = raw.dcraw_make_mem_thumb(&makemem_err);
    if (!thumb)
    {
        set_error(result, makemem_err,
                  makemem_err ? libraw_strerror(makemem_err) : "no thumbnail");
        raw.recycle();
        return result;
    }

    result->is_embedded_thumb = 1;
    result->thumb_format = (thumb->type == LIBRAW_IMAGE_JPEG) ? 1 : 0;
    result->width = thumb->width;
    result->height = thumb->height;
    result->channels = thumb->colors;
    result->bits_per_channel = thumb->bits;
    result->pixels_size = thumb->data_size;
    result->pixels = static_cast<uint8_t *>(std::malloc(thumb->data_size));
    if (result->pixels)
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

extern "C" E4pixDecodeResult *e4pix_read_metadata(const char *path)
{
    auto *result = alloc_result();
    if (!result)
        return nullptr;

    RawStream stream; // 在 raw 之前声明，见 open_file
    LibRaw raw;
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
    LibRaw raw;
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