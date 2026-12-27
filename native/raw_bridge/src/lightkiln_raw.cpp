#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <string>
#endif

#define LIGHTKILN_BUILDING_DLL
#include "lightkiln_raw.h"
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
    using lightkiln::internal::CancelScope;
    using lightkiln::internal::Raw;

    // ---- Memory and errors ----
    LightkilnDecodeResult *alloc_result()
    {
        auto *r = static_cast<LightkilnDecodeResult *>(std::calloc(1, sizeof(LightkilnDecodeResult)));
        return r;
    }

    void set_error(LightkilnDecodeResult *r, int code, const char *msg)
    {
        r->error_code = code != 0 ? code : -1;
        if (msg)
        {
            std::strncpy(r->error_message, msg, sizeof(r->error_message) - 1);
            r->error_message[sizeof(r->error_message) - 1] = '\0';
        }
    }

    // The file cannot be opened (missing, no permission, storage unavailable): report the reason
    // given by the system.
    void set_open_error(LightkilnDecodeResult *r, int err)
    {
        char msg[sizeof(r->error_message)];
        std::snprintf(msg, sizeof(msg), "Cannot open file: %s (errno %d)",
                      std::strerror(err), err);
        set_error(r, LIBRAW_IO_ERROR, msg);
    }

#ifndef _WIN32
    // Used instead of open_file of LibRaw, which reports only an IO error when a file cannot be
    // opened. Creates the same kind of stream, keeps errno, takes the size of the opened file from
    // fstat, and goes to open_datastream.
    class FileStream : public LibRaw_bigfile_datastream
    {
    public:
        explicit FileStream(const char *path) : LibRaw_bigfile_datastream(path)
        {
            _fsize = 0;
            if (!f)
            {
                open_errno = errno != 0 ? errno : ENOENT; // set by fopen on failure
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

    // Input stream for LibRaw. Outside Windows the caller owns it ([open_file]) and must declare it
    // **before** the LibRaw object: LibRaw does not free it in its destructor (recycle), so the
    // stream has to live longer.
    using RawStream = std::unique_ptr<LibRaw_abstract_datastream>;

    // The decoder object takes several hundred KB, more than the stack of a calling thread may
    // have, so it goes on the heap. Returns null on failure, with the reason in [result].
    std::unique_ptr<Raw> new_raw(LightkilnDecodeResult *result)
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

    // Most pixels a photo can have. Stitching software writes up to 512 million.
    constexpr int64_t kMaxPixels = int64_t(1) << 29;
    // Most pixels a byte can hold: deflate compresses at most about 1000 to 1.
    constexpr int64_t kMaxPixelsPerByte = 1000;

    // Checks whether the declared size is plausible. Must run before decoding, which needs 16 bytes
    // per pixel.
    int check_size(LibRaw &raw)
    {
        const int64_t pixels = static_cast<int64_t>(raw.imgdata.sizes.raw_width) * raw.imgdata.sizes.raw_height;
        if (pixels > kMaxPixels)
            return LIBRAW_TOO_BIG;
        if (pixels / kMaxPixelsPerByte > raw.get_internal_data_pointer()->internal_data.input->size())
            return LIBRAW_DATA_ERROR;
        return LIBRAW_SUCCESS;
    }

    // Writes what the file is to description. Call it after opening, when nothing has been changed yet.
    void describe_file(LibRaw &raw, LightkilnDecodeResult *r)
    {
        const auto &d = raw.imgdata;
        const auto &id = d.idata;
        const char *decoder = raw.unpack_function_name();
        char dng[24] = "";
        if (id.dng_version)
            std::snprintf(dng, sizeof(dng), "DNG %u.%u, ", id.dng_version >> 24, (id.dng_version >> 16) & 0xff);
        // Set when neither the file nor the camera table has a color matrix.
        const bool no_matrix = raw.get_internal_data_pointer()->internal_output_params.raw_color != 0;
        std::snprintf(r->description, sizeof(r->description), "%s %s, %s%s, %u bit, %s, %ux%u, %s%s%s%s%s",
                      id.make, id.model, dng, decoder ? decoder : "unknown decoder", d.color.raw_bps,
                      id.filters == 9 ? "X-Trans" : id.filters ? "Bayer" : "no mosaic",
                      static_cast<unsigned>(d.sizes.raw_width), static_cast<unsigned>(d.sizes.raw_height),
                      id.software[0] ? "software " : "no software name", id.software,
                      d.color.cam_mul[0] > 0 ? "" : ", no white balance", no_matrix ? ", no color matrix" : "",
                      raw.is_floating_point() ? ", floating point" : "");
    }

    // Adds what the decode found: the black and white level of the file, the brightest value, and damaged data.
    void describe_data(LibRaw &raw, LightkilnDecodeResult *r)
    {
        // The levels as stored in the file. Processing subtracts the black level from the others.
        const auto &levels = raw.imgdata.rawdata.color;
        const unsigned black = levels.black + levels.cblack[0] + (levels.cblack[4] && levels.cblack[5] ? levels.cblack[6] : 0);
        size_t used = std::strlen(r->description);
        std::snprintf(r->description + used, sizeof(r->description) - used, ", black %u, white %u, brightest %u",
                      black, levels.maximum, raw.imgdata.color.data_maximum + black);
        used = std::strlen(r->description);
        if (const int damaged = raw.error_count())
            std::snprintf(r->description + used, sizeof(r->description) - used, ", damaged data (%d)", damaged);
    }

    // Opens a RAW file for [raw]. Returns false on failure, with the reason in [result].
    bool open_file(Raw &raw, const char *path, RawStream &stream, LightkilnDecodeResult *result)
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
            // LibRaw reports only "Input/output error" when it cannot open a file: add the reason
            // given by the system.
            struct _stati64 st;
            if (err == LIBRAW_IO_ERROR && _wstati64(wpath.c_str(), &st) != 0)
            {
                set_open_error(result, errno);
                return false;
            }
        }
#else
        // Paths are UTF-8 here.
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
        {
            describe_file(raw, result);
            err = check_size(raw);
        }
        if (err != LIBRAW_SUCCESS)
        {
            set_error(result, err, libraw_strerror(err));
            return false;
        }
        lightkiln::internal::extend_curve(raw.imgdata.color.curve);
        raw.use_jxl(path);
        return true;
    }

    // Returns the name of the compression in English when LibRaw recognizes the file but has no
    // decoder for it, otherwise nullptr. Call it after open_file.
    //
    // For such files load_raw is a placeholder that throws LIBRAW_EXCEPTION_UNSUPPORTED_FORMAT, and
    // unpack() returns LIBRAW_FILE_UNSUPPORTED with the same text as for a file that is no RAW at
    // all. get_decoder_info shows it before unpack (LIBRAW_DECODER_UNSUPPORTED_FORMAT in
    // decoder_flags). There are two:
    //
    //   jxl_dng_load_raw_placeholder  DNG with JPEG XL, which needs the Adobe DNG SDK (not
    //                                 included). Demosaiced ones with three channels are decoded by
    //                                 this library and do not get here.
    //   vc5_dng_load_raw_placeholder  GoPro VC-5 DNG, which needs the GPR SDK (not included)
    const char *unsupported_compression(LibRaw &raw)
    {
        libraw_decoder_info_t info;
        std::memset(&info, 0, sizeof(info));
        if (raw.get_decoder_info(&info) != LIBRAW_SUCCESS)
            return nullptr;
        if (!(info.decoder_flags & LIBRAW_DECODER_UNSUPPORTED_FORMAT))
            return nullptr;
        const char *name = info.decoder_name ? info.decoder_name : "";
        if (std::strstr(name, "jxl_dng"))
            return raw.imgdata.idata.filters ? "JPEG XL mosaic DNG" : "JPEG XL DNG";
        if (std::strstr(name, "vc5_dng"))
            return "GoPro VC-5 DNG";
        // Placeholders added by a later LibRaw: return their name, a static string.
        return name[0] ? name : "unknown";
    }

    // Returns true when the compression of the file is not supported, and writes that to [result]
    // (LIGHTKILN_ERR_UNSUPPORTED_COMPRESSION with its name). The caller then need not unpack.
    bool reject_unsupported_compression(LibRaw &raw, LightkilnDecodeResult *result)
    {
        const char *compression = unsupported_compression(raw);
        if (!compression)
            return false;
        set_error(result, LIGHTKILN_ERR_UNSUPPORTED_COMPRESSION, compression);
        return true;
    }

    // Whether the file is a wide-range linear DNG (see LightkilnDecodeResult::wide).
    bool is_wide(LibRaw &raw)
    {
        const auto &d = raw.imgdata.idata;
        return raw.is_floating_point() && d.dng_version && !d.filters && d.colors == 3;
    }

    void copy_metadata(LibRaw &raw, LightkilnDecodeResult *r)
    {
        const auto &d = raw.imgdata;

        // Flip bit field of LibRaw (0, 3, 5, 6), not EXIF 1-8.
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

        // White balance multipliers as shot.
        for (int i = 0; i < 4; ++i)
        {
            r->cam_mul[i] = d.color.cam_mul[i];
        }

        // Correction of lateral chromatic aberration. It is set by lightkiln_set_ca_correction as
        // params.aber[] and is not part of the metadata.
        r->ca_red = 0.0f;
        r->ca_blue = 0.0f;

        // ---- Lens metadata (makernotes) ----
        const auto &mn = d.lens.makernotes;
        if (mn.Lens[0])
        {
            std::strncpy(r->lens_make, mn.Lens, sizeof(r->lens_make) - 1);
        }
        // LensFormat and CameraFormat are stored as numbers.
        std::snprintf(r->lens_format, sizeof(r->lens_format), "%u", mn.LensFormat);
        std::snprintf(r->camera_mount, sizeof(r->camera_mount), "%u", mn.CameraMount);
        r->min_focal = mn.MinFocal;
        r->max_focal = mn.MaxFocal;
        r->min_focus_distance = mn.MinFocusDistance;
        r->max_aperture = mn.MaxAp4MinFocal;
        r->min_aperture = mn.MinAp4MaxFocal;
        std::snprintf(r->focal_type, sizeof(r->focal_type), "%hd", mn.FocalType);

        // Fall back to the focal range in d.lens.
        if (r->min_focal <= 0.0f && d.lens.MinFocal > 0.0f)
            r->min_focal = d.lens.MinFocal;
        if (r->max_focal <= 0.0f && d.lens.MaxFocal > 0.0f)
            r->max_focal = d.lens.MaxFocal;

        // LensMount is stored as a number.
        std::snprintf(r->lens_mount, sizeof(r->lens_mount), "%u", mn.LensMount);

        r->wide = is_wide(raw);
    }

    // ---- Correction of lateral chromatic aberration, shared by lightkiln_set_ca_correction and decode_internal ----
    static float s_ca_red = 0.0f;
    static float s_ca_blue = 0.0f;
    static bool s_ca_enabled = false;

    // ---- Processing parameters ----
    //
    // The output is linear light, gamma = 1.
    void configure_for_develop(LibRaw &raw, bool half_size, int output_bps, int quality)
    {
        auto &p = raw.imgdata.params;

        p.half_size = half_size ? 1 : 0; // half size
        p.use_camera_wb = 1;             // white balance of the camera
        p.use_auto_wb = 0;
        p.output_bps = output_bps;
        p.output_color = 1;                   // sRGB color matrix
        p.no_auto_bright = 1;                 // no automatic brightening
        p.gamm[0] = 1.0;                      // gamma_power = 1
        p.gamm[1] = 1.0;                      // gamma_slope
        p.user_qual = (quality == 1) ? 3 : 2; // 3=AHD, 2=PPG
        p.no_interpolation = 0;
    }

    // Fills the size of S0, the grid of canonical space: the output of a full-size decode, upright
    // by flip. Call it after open_file and before unpack.
    //
    // Uses the parameters of lightkiln_decode_preview and lightkiln_decode_full, so the size matches their
    // output. Does not set aber, which does not change the size. Set aber only after open_file, or
    // open_datastream truncates width and height to even numbers.
    void fill_s0(LibRaw &raw, LightkilnDecodeResult *r)
    {
        configure_for_develop(raw, /*half_size=*/false, /*output_bps=*/16, /*quality=*/0);
        int w = 0, h = 0, colors = 0, bps = 0;
        raw.get_mem_image_format(&w, &h, &colors, &bps);
        r->s0_width = w;
        r->s0_height = h;
    }

    // ---- Decode ----
    LightkilnDecodeResult *decode_internal(const char *path, bool half_size, int output_bps, int quality)
    {
        auto *result = alloc_result();
        if (!result)
            return nullptr;

        RawStream stream; // declared before raw, see open_file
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

        // Correction of lateral chromatic aberration (aber[0] = red, aber[2] = blue).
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

        // Copy the pixels.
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
        describe_data(raw, result);

        LibRaw::dcraw_clear_mem(img);
        raw.recycle();

        result->error_code = 0;
        return result;
    }

    // Reads the pixels itself. Color and orientation come from LibRaw for the same file.
    void decode_wide(const char *path, LibRaw &raw, LightkilnCancel *cancel, LightkilnDecodeResult *result)
    {
        using namespace lightkiln::wide;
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
        const float exposure = ev > -100 ? std::exp2(ev) : 1; // LibRaw returns −999 when the file has none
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
            const int threads = lightkiln::internal::decode_threads();
            const auto cancelled = [cancel] { return cancel && cancel->requested.load() != 0; };
            status = pixels ? develop(file, layout, look, threads, cancelled, pixels.get()) : Status::out_of_memory;
        }
        switch (status)
        {
        case Status::ok:
            break;
        case Status::cancelled:
            return set_error(result, LIGHTKILN_ERR_CANCELLED, "Cancelled");
        case Status::out_of_memory:
            return set_error(result, -1002, "Out of memory reading pixels");
        case Status::io_failed:
            return set_error(result, LIBRAW_IO_ERROR, "Cannot read file");
        case Status::unsupported:
            return set_error(result, LIGHTKILN_ERR_UNSUPPORTED_COMPRESSION, "floating point DNG");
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

    // Writes n RGB pixels of a preview, starting at (x, y), to their upright positions. Bits 1, 2
    // and 4 of flip mirror horizontally, mirror vertically and transpose, in this order. width and
    // height are those before flipping.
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

    // Decodes an embedded JPEG XL preview into upright 8-bit RGB.
    void decode_jxl_thumb(LibRaw &raw, LightkilnDecodeResult *result)
    {
        using namespace lightkiln::wide;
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
                                          lightkiln::internal::decode_threads(), nullptr, put) != Status::ok)
            return set_error(result, LIBRAW_UNSUPPORTED_THUMBNAIL, libraw_strerror(LIBRAW_UNSUPPORTED_THUMBNAIL));
        result->is_embedded_thumb = 1;
        result->width = static_cast<int32_t>(flip & 4 ? height : width);
        result->height = static_cast<int32_t>(flip & 4 ? width : height);
        result->channels = 3;
        result->bits_per_channel = 8;
        result->pixels_size = pixels * 3;
        copy_metadata(raw, result);
    }

    // Decodes 8-bit sRGB RGBA.
    //
    // Byte-identical to the 16-bit result of decode_internal after the lut: the 16-bit values come
    // from the same LibRaw::copy_mem_image, which dcraw_make_mem_image calls.
    //
    // Peak memory in bytes per pixel: 8 for the working buffer of LibRaw + 2 for the raw data + 6
    // for the buffer here = 16, converted in place to 4 after LibRaw has freed its memory.
    // decode_internal needs 22, because it has two copies of 6. The caller gets only the address,
    // without another copy.
    //
    // For cancellation see LightkilnCancel in lightkiln_raw.h. It is checked before every step, and LibRaw
    // returns LIBRAW_CANCELLED_BY_CALLBACK at its own checkpoints.
    LightkilnDecodeResult *decode_rgba8_internal(const char *path, int quality, const uint8_t *lut, LightkilnCancel *cancel)
    {
        auto *result = alloc_result();
        if (!result)
            return nullptr;
        if (!lut)
        {
            set_error(result, -1004, "lut is null");
            return result;
        }

        RawStream stream; // declared before raw, see open_file
        const std::unique_ptr<Raw> holder = new_raw(result);
        if (!holder)
            return result;
        Raw &raw = *holder;
        CancelScope scope(cancel, raw); // declared after raw, so that it is destroyed first
        // Report every cancellation as LIGHTKILN_ERR_CANCELLED, also LIBRAW_CANCELLED_BY_CALLBACK from
        // LibRaw.
        auto cancelled = [&](int err) {
            if (err != LIBRAW_CANCELLED_BY_CALLBACK && !scope.requested())
                return false;
            set_error(result, LIGHTKILN_ERR_CANCELLED, "Cancelled");
            return true;
        };
        if (cancelled(LIBRAW_SUCCESS))
            return result;
        if (!open_file(raw, path, stream, result))
        {
            cancelled(LIBRAW_SUCCESS); // also when cancelled while opening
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

        // Same format and stride as dcraw_make_mem_image.
        int w = 0, h = 0, colors = 0, bps = 0;
        raw.get_mem_image_format(&w, &h, &colors, &bps);
        if (w <= 0 || h <= 0 || bps != 16 || (colors != 3 && colors != 1))
        {
            set_error(result, -1001, "Expected 16-bit RGB or gray output");
            raw.recycle();
            return result;
        }
        const size_t n = static_cast<size_t>(w) * static_cast<size_t>(h);
        const size_t in_px = static_cast<size_t>(colors) * 2; // bytes of 16-bit data per pixel
        // Gray (one component, 2 bytes) cannot become RGBA (4 bytes) in place: allocate 4 bytes per
        // pixel and put the data into the second half.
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
        describe_data(raw, result);
        // Free the working buffer before the conversion.
        raw.recycle();

        // Convert 16-bit to 8-bit RGBA in place. Pixel i reads in_px bytes at src + in_px · i and
        // writes 4 bytes at buf + 4i.
        //
        // Unread pixels are never overwritten: for RGB (in_px = 6, src = buf) 4i + 3 < 6i + 6, and
        // for gray (in_px = 2, src = buf + 2n) 4i + 3 < 2n + 2i + 2 ⇔ i < n − 0.5.
        //
        // Cancellation is checked once per million pixels.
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
        // Shrink to 4 bytes per pixel. When that fails, the old block stays valid.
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

int lightkiln::internal::decode_threads()
{
    return static_cast<int>(std::min(std::max(std::thread::hardware_concurrency(), 1u), 8u));
}

void lightkiln::internal::Raw::use_jxl(const char *path)
{
    const auto &d = imgdata.idata;
    const char *decoder = unpack_function_name();
    if (!decoder || !std::strstr(decoder, "jxl_dng") || d.filters || d.colors != 3 || is_floating_point())
        return;
    path_ = path;
    load_raw = static_cast<void (LibRaw::*)()>(&Raw::load_jxl);
}

// LibRaw has already allocated image: as wide as the visible area, 4 values per pixel, all 0.
void lightkiln::internal::Raw::load_jxl()
{
    using namespace lightkiln::wide;
    const auto &size = imgdata.sizes;
    const int left = size.left_margin, top = size.top_margin, width = size.width, height = size.height;
    FileBytes file;
    Layout layout;
    Status status = file.open(path_.c_str()) ? probe(file, layout) : Status::io_failed;
    if (status == Status::ok && (layout.width != size.raw_width || layout.height != size.raw_height))
        status = Status::unsupported;
    if (status == Status::ok)
    {
        // Convert back to stored values, because LibRaw still subtracts the black level and divides
        // by the white level.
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

bool lightkiln::internal::open_raw(Raw &raw, const char *path, RawStream &stream, LightkilnDecodeResult *result)
{
    return open_file(raw, path, stream, result);
}

const char *lightkiln::internal::missing_decoder(LibRaw &raw)
{
    return unsupported_compression(raw);
}

// [jxl]: also consider JPEG XL when choosing the largest thumbnail.
static LightkilnDecodeResult *extract_thumb(const char *path, bool jxl)
{
    auto *result = alloc_result();
    if (!result)
        return nullptr;

    RawStream stream; // declared before raw, see open_file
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

    // A JPEG carries its orientation. Uncompressed RGB does not and is made upright here.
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

extern "C" LightkilnDecodeResult *lightkiln_extract_thumb(const char *path)
{
    auto *result = extract_thumb(path, /*jxl=*/true);
    if (!result || result->error_code != LIBRAW_UNSUPPORTED_THUMBNAIL)
        return result;
    // The largest one cannot be decoded: choose again without JPEG XL.
    lightkiln_free_result(result);
    return extract_thumb(path, /*jxl=*/false);
}

extern "C" LightkilnDecodeResult *lightkiln_decode_preview_fast(const char *path)
{
    fprintf(stderr, "[lightkiln] preview_fast called\n");
    fflush(stderr);
    return decode_internal(path, /*half_size=*/true, /*bps=*/16, /*quality=*/0);
}

extern "C" LightkilnDecodeResult *lightkiln_decode_preview(const char *path)
{
    fprintf(stderr, "[lightkiln] preview called\n");
    fflush(stderr);
    return decode_internal(path, /*half_size=*/false, /*bps=*/16, /*quality=*/0);
}

extern "C" LightkilnDecodeResult *lightkiln_decode_full(const char *path)
{
    return decode_internal(path, /*half_size=*/false, /*bps=*/16, /*quality=*/1);
}

extern "C" LightkilnDecodeResult *lightkiln_decode_rgba8(const char *path, int32_t quality, const uint8_t *lut,
                                                 LightkilnCancel *cancel)
{
    return decode_rgba8_internal(path, quality, lut, cancel);
}

extern "C" LightkilnCancel *lightkiln_cancel_new(void)
{
    return new (std::nothrow) LightkilnCancel();
}

extern "C" void lightkiln_cancel_request(LightkilnCancel *cancel)
{
    if (!cancel)
        return;
    cancel->requested.store(1);
    std::lock_guard<std::mutex> lock(cancel->mutex);
    if (cancel->raw)
        cancel->raw->setCancelFlag();
}

extern "C" void lightkiln_cancel_free(LightkilnCancel *cancel)
{
    delete cancel;
}

extern "C" void lightkiln_free_pixels(void *pixels)
{
    std::free(pixels);
}

extern "C" LightkilnDecodeResult *lightkiln_read_metadata(const char *path)
{
    auto *result = alloc_result();
    if (!result)
        return nullptr;

    RawStream stream; // declared before raw, see open_file
    const std::unique_ptr<Raw> holder = new_raw(result);
    if (!holder)
        return result;
    Raw &raw = *holder;
    if (!open_file(raw, path, stream, result))
        return result;

    // width and height are the visible sensor area. S0 is in s0_width and s0_height.
    result->width = raw.imgdata.sizes.width;
    result->height = raw.imgdata.sizes.height;
    result->channels = 3;
    result->bits_per_channel = 0; // not decoded
    fill_s0(raw, result);
    copy_metadata(raw, result);
    raw.recycle();

    result->error_code = 0;
    return result;
}

extern "C" void lightkiln_free_result(LightkilnDecodeResult *result)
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

// ---- Correction of lateral chromatic aberration (global aber[], used by all later decodes) ----
extern "C" void lightkiln_set_ca_correction(int enabled, float ca_red, float ca_blue)
{
    s_ca_enabled = (enabled != 0);
    s_ca_red = ca_red;
    s_ca_blue = ca_blue;
}

// ---- Lens metadata, without decoding pixels ----
extern "C" LightkilnDecodeResult *lightkiln_read_lens_metadata(const char *path)
{
    auto *result = alloc_result();
    if (!result)
        return nullptr;

    RawStream stream; // declared before raw, see open_file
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
    // The lens data is available after unpack, without further processing.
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
    result->bits_per_channel = 0; // not decoded
    copy_metadata(raw, result);
    raw.recycle();

    result->error_code = 0;
    return result;
}

extern "C" const char *lightkiln_libraw_version(void)
{
    return LibRaw::version();
}