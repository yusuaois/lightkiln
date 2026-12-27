#ifndef E4PIX_RAW_H
#define E4PIX_RAW_H

#include <stdint.h>
#include <stddef.h>

#ifdef _WIN32
#ifdef E4PIX_BUILDING_DLL
#define E4PIX_API __declspec(dllexport)
#else
#define E4PIX_API __declspec(dllimport)
#endif
#else
#define E4PIX_API __attribute__((visibility("default")))
#endif

#ifdef __cplusplus
extern "C"
{
#endif

  // Error codes of this library in error_code. All others come from LibRaw: negative ones are
  // LibRaw_errors in libraw_const.h, positive ones are errno.
  //
  // LibRaw recognizes the file (it opens, thumbnail and metadata can be read) but has no decoder
  // for its compression, such as a JPEG XL DNG with a mosaic or a GoPro VC-5 DNG. Returned only by
  // functions that need pixels (e4pix_decode_*, e4pix_read_lens_metadata). error_message is the
  // name of the compression in English. The same constant in Dart is kRawErrUnsupportedCompression
  // in raw_bridge.dart.
#define E4PIX_ERR_UNSUPPORTED_COMPRESSION (-1003)

  // The decode was cancelled (e4pix_cancel_request). The same constant in Dart is kRawErrCancelled
  // in raw_bridge.dart.
#define E4PIX_ERR_CANCELLED (-1005)

  // Cancel token for the cancel argument of e4pix_decode_rgba8.
  //
  // Any thread may call e4pix_cancel_request at any time. The decode then ends with
  // E4PIX_ERR_CANCELLED at the next checkpoint (between rows in unpack, between stages of
  // dcraw_process, per band in AHD, per chunk of the final conversion to 8 bits) and frees its
  // memory. Use a token for one decode only, and call e4pix_cancel_free after that decode has
  // returned.
  typedef struct E4pixCancel E4pixCancel;

  // Result of a decode.
  typedef struct E4pixDecodeResult
  {
    // 0 = success.
    int32_t error_code;
    char error_message[256];

    // Size in pixels.
    int32_t width;
    int32_t height;
    int32_t channels;         
    int32_t bits_per_channel; // 8 or 16

    uint8_t *pixels;
    size_t pixels_size; // bytes = width * height * channels * (bits/8)

    // EXIF metadata.
    //
    // orientation is the flip bit field of LibRaw (imgdata.sizes.flip: bit 0 horizontal mirror, bit
    // 1 vertical mirror, bit 2 transpose), in practice 0, 3, 5 or 6. It is **not** the EXIF
    // Orientation 1-8. With the default user_flip = -1 the decoded image is already upright.
    int32_t orientation;
    int32_t iso;
    float shutter;      // seconds
    float aperture;     // f-number
    float focal_length; // mm
    char camera_make[64];
    char camera_model[64];
    char lens_model[128];
    int64_t timestamp; // unix epoch seconds

    // White balance multipliers.
    float cam_mul[4]; // R, G1, B, G2

    // Correction of lateral chromatic aberration (aber[] of LibRaw).
    float ca_red;
    float ca_blue;

    // ---- Lens metadata from the makernotes ----
    char lens_mount[32];            // name in the LibRaw_camera_mounts enum
    char lens_format[16];           // e.g. "FF", "APS-C"
    char camera_mount[32];          // mount of the camera body
    char focal_type[16];            // "Prime" / "Zoom"
    float min_focal;                // minimum focal length in mm
    float max_focal;                // maximum focal length in mm
    float min_focus_distance;       // closest focus distance in m
    float max_aperture;             // maximum aperture (lowest f-number)
    float min_aperture;             // minimum aperture (highest f-number)
    char lens_make[128];            // lens manufacturer

    // 1 when the result is the embedded thumbnail of the camera.
    int32_t is_embedded_thumb;
    int32_t thumb_format; // 0=bitmap, 1=jpeg

    // ---- Grid of canonical space (S0) ----
    //
    // Output size of a full-size decode, upright by flip and including pixel aspect ratio and Fuji
    // rotation. Equals width × height of e4pix_decode_preview and e4pix_decode_full. Every function
    // fills it, also for thumbnails, metadata and half-size decodes.
    //
    // Appended at the end, so that the offsets of the fields above stay the same. The library and
    // the Dart bindings (raw_bridge_bindings.dart) must be updated together.
    int32_t s0_width;
    int32_t s0_height;

    // 1 for a wide-range linear DNG (floating point, three channels, no mosaic), for which
    // e4pix_decode_rgba8 returns a "wide image".
    int32_t wide;
  } E4pixDecodeResult;

  // Extracts the embedded thumbnail. With thumb_format 0 it is 8-bit RGB, already upright. This
  // includes decoded JPEG XL previews.
  E4PIX_API E4pixDecodeResult *e4pix_extract_thumb(const char *path);

  // Decodes an RGB preview for the adjustment panels.
  E4PIX_API E4pixDecodeResult *e4pix_decode_preview_fast(const char *path);
  E4PIX_API E4pixDecodeResult *e4pix_decode_preview(const char *path);

  // Decodes full-resolution RGB.
  E4PIX_API E4pixDecodeResult *e4pix_decode_full(const char *path);

  // Decodes full-resolution 8-bit sRGB RGBA: width × height × 4 bytes, alpha = 255, channels = 4,
  // bits_per_channel = 8.
  //
  // quality: 0 = PPG, 1 = AHD, as in e4pix_decode_preview and e4pix_decode_full.
  //
  // lut: 65536 bytes that map 16-bit linear values to 8-bit sRGB. The result is byte-identical to a
  // 16-bit decode followed by this table.
  //
  // cancel: cancel token, or NULL.
  //
  // The caller may take over the pixels: remember result->pixels, set it to null, call
  // e4pix_free_result, and later release the pixels with e4pix_free_pixels. Otherwise
  // e4pix_free_result releases them.
  //
  // When result->wide is 1, the pixels are a "wide image" and quality and lut are ignored. A pixel
  // has 8 bytes (channels = 8): the high bytes of the three channels, 255, their low bytes, 255.
  // The 16-bit value is P(L) ÷ P(16), where L is linear sRGB after the white balance, color matrix
  // and BaselineExposure of the file (1 = white at first view) and P is the sRGB encoding function,
  // extended above 1 by its power function.
  E4PIX_API E4pixDecodeResult *e4pix_decode_rgba8(const char *path, int32_t quality, const uint8_t *lut,
                                                  E4pixCancel *cancel);

  E4PIX_API E4pixCancel *e4pix_cancel_new(void);
  E4PIX_API void e4pix_cancel_request(E4pixCancel *cancel);
  E4PIX_API void e4pix_cancel_free(E4pixCancel *cancel);

  // Frees pixels taken over from an E4pixDecodeResult. Memory of this library must be freed by this
  // library.
  E4PIX_API void e4pix_free_pixels(void *pixels);

  // Reads metadata only, without unpack: EXIF, lens, LibRaw flip and the size of S0 (s0_width,
  // s0_height). width and height are the visible sensor area before flip, pixel aspect ratio and
  // Fuji rotation (LibRaw sizes), not S0.
  E4PIX_API E4pixDecodeResult *e4pix_read_metadata(const char *path);

  // Frees a result.
  E4PIX_API void e4pix_free_result(E4pixDecodeResult *result);

  // Sets the correction of lateral chromatic aberration (aber[]). Call it before decoding.
  E4PIX_API void e4pix_set_ca_correction(int enabled, float ca_red, float ca_blue);

  // Reads lens metadata such as mount, focal length and aperture.
  E4PIX_API E4pixDecodeResult *e4pix_read_lens_metadata(const char *path);

  // Tools
  E4PIX_API const char *e4pix_libraw_version(void);

  // ---- Merge bracketed RAW files into a wide-range linear DNG ----
  //
  // Order of calls:
  //
  // - e4pix_merge_probe for every file (header only)
  // - e4pix_merge_decode for every file: full-size linear values go to a temporary file, only small
  //   images stay in memory
  // - e4pix_merge_plan: reference frame and exposure ratios
  // - the caller computes the alignment from the small images of e4pix_merge_gray
  // - e4pix_merge_run: merges and writes the file
  // - e4pix_merge_frame_free for every frame
  //
  // Coordinates are in the visible area without rotation. The orientation flag is only copied into
  // the file. One cancel token can be used for all calls of a merge: once set, they end with
  // E4PIX_ERR_CANCELLED.

  // This kind of photo is not supported. E4pixMergeInfo.kind tells which one, error_message
  // explains it in English.
#define E4PIX_ERR_MERGE_KIND (-1006)
  // The files cannot be merged together: kind, camera, visible size or mosaic pattern differ.
#define E4PIX_ERR_MERGE_MISMATCH (-1007)
  // Reading or writing the temporary or output file failed.
#define E4PIX_ERR_MERGE_IO (-1008)
  // Invalid argument.
#define E4PIX_ERR_MERGE_ARGUMENT (-1009)

  // Kind of a photo, by the nature of its data. Supported:
#define E4PIX_MERGE_KIND_MOSAIC 0 // mosaic with three colors
#define E4PIX_MERGE_KIND_MONO 1   // no color filter, one channel
#define E4PIX_MERGE_KIND_LINEAR 2 // integer linear DNG, already demosaiced
  // Not supported:
#define E4PIX_MERGE_KIND_FOUR_COLOR 10 // four filter colors
#define E4PIX_MERGE_KIND_LAYERED 11    // layered sensor
#define E4PIX_MERGE_KIND_DIAGONAL 12   // diagonal pixel layout
#define E4PIX_MERGE_KIND_DOWNSIZED 13  // reduced in the camera, no longer a mosaic
#define E4PIX_MERGE_KIND_NON_SQUARE 14 // pixels are not square
#define E4PIX_MERGE_KIND_FLOAT 15      // floating-point DNG, including merged files

#define E4PIX_MERGE_MAX_FRAMES 9
  // Histogram of the resulting luminance. Bin 0 has values with log2 below −16 (and 0), then 8 bins
  // per stop over 24 stops, and the last bin has values with log2 of 8 or more. Luminance = (R + 2G
  // + B) / 4 after white balance, where the full scale of the reference is 1.
#define E4PIX_MERGE_HIST_BINS 194

  // The members of the four structs below are aligned to 8 bytes, without padding in between or at
  // the end. Callers check this with e4pix_merge_sizeof.

  // Properties of a photo. 560 bytes.
  typedef struct E4pixMergeInfo
  {
    int64_t timestamp; // Unix seconds, 0 when missing
    int32_t error_code;
    int32_t kind;      // E4PIX_MERGE_KIND_*
    int32_t width;     // visible area, without rotation
    int32_t height;
    int32_t flip;      // flip of LibRaw: 0, 3, 5 or 6
    uint32_t pattern;  // Fingerprint of the mosaic pattern, only for comparing.
    float iso;
    float shutter;     // seconds
    float aperture;
    float focal_length;
    char make[64];
    char model[64];
    char lens[128];
    char error_message[256];
  } E4pixMergeInfo;

  // Progress, readable from another thread (isolate) at any time. 16 bytes.
#define E4PIX_MERGE_STAGE_UNPACK 1   // unpack the raw data; done and total stay unchanged
#define E4PIX_MERGE_STAGE_DEVELOP 2  // demosaic; done and total stay unchanged
#define E4PIX_MERGE_STAGE_STORE 3    // write the temporary file and make the small images; done and total are rows
#define E4PIX_MERGE_STAGE_PREPARE 4  // measure exposure ratios and open the output file; done and total stay unchanged
#define E4PIX_MERGE_STAGE_MERGE 5    // merge; done and total are rows
#define E4PIX_MERGE_STAGE_FINISH 6   // finish and flush to disk
  typedef struct E4pixMergeProgress
  {
    int32_t stage;
    int32_t done;
    int32_t total;
    int32_t reserved;
  } E4pixMergeProgress;

  // Reference photo and exposures. 376 bytes.
  typedef struct E4pixMergePlan
  {
    // Exposure relative to the reference, which is 1.
    double exposure[E4PIX_MERGE_MAX_FRAMES];
    // With the frames sorted by exposure, how the ratio to the next shorter one was found: 1 =
    // measured from pixels, 0 = not measurable and taken from the capture data. 1 for the shortest
    // frame.
    int32_t measured[E4PIX_MERGE_MAX_FRAMES];
    int32_t reference;
    int32_t error_code;
    int32_t reserved;
    char error_message[256];
  } E4pixMergePlan;

  // Result of a merge. 1944 bytes.
  typedef struct E4pixMergeResult
  {
    uint64_t histogram[E4PIX_MERGE_HIST_BINS];
    double exposure[E4PIX_MERGE_MAX_FRAMES];
    // Share detected as moved, 0 without ghost removal.
    double moved_share;
    // BaselineExposure written to the file.
    double baseline_exposure;
    int32_t measured[E4PIX_MERGE_MAX_FRAMES];
    int32_t reference;
    // 1 when most of the picture was detected as moved, usually because of a failed alignment. The
    // detection was then ignored.
    int32_t deghost_dropped;
    int32_t error_code;
    char error_message[256];
  } E4pixMergeResult;

  // Returns the free space in bytes on the disk of dir (UTF-8), −1 when unknown. The temporary
  // files need 6 bytes per pixel and frame, plus the output.
  E4PIX_API int64_t e4pix_free_space(const char *dir);

  // Returns the size of a struct. which: 0 = E4pixMergeInfo, 1 = E4pixMergeProgress, 2 =
  // E4pixMergePlan, 3 = E4pixMergeResult. 0 for others.
  E4PIX_API int32_t e4pix_merge_sizeof(int32_t which);

  // Full-size linear values and small images of a frame.
  typedef struct E4pixMergeFrame E4pixMergeFrame;

  // Reads the header without decoding: size, kind and capture data. Returns info->error_code, 0
  // when the file can be merged.
  E4PIX_API int32_t e4pix_merge_probe(const char *path, E4pixMergeInfo *info);

  // Decodes a frame. Writes the full-size linear values to temp_path, a new file with 6 bytes per
  // pixel, which e4pix_merge_frame_free deletes. Returns NULL on failure, with the reason in info
  // and the temporary file deleted. progress may be NULL.
  E4PIX_API E4pixMergeFrame *e4pix_merge_decode(const char *path, const char *temp_path, E4pixCancel *cancel,
                                                E4pixMergeProgress *progress, E4pixMergeInfo *info);
  E4PIX_API void e4pix_merge_frame_free(E4pixMergeFrame *frame);

  // Size of the small gray images for the alignment. The long edge is at most 2400 for level 0 and
  // 600 for level 1, reduced by area averaging and never enlarged.
  //
  // With r = full width ÷ small width, column i of the small image is at r · i + (r − 1) / 2 in the
  // full image, and rows likewise.
  E4PIX_API int32_t e4pix_merge_gray_size(const E4pixMergeFrame *frame, int32_t level, int32_t *width, int32_t *height);
  // Writes linear luminance × gain (usually 1 ÷ exposure of the frame), clipped to 1 and encoded as
  // 8-bit sRGB, to out (width × height bytes).
  E4PIX_API int32_t e4pix_merge_gray(const E4pixMergeFrame *frame, int32_t level, float gain, uint8_t *out);

  // Checks whether the frames can be merged and determines the reference and all exposures. The
  // reference has the middle exposure, for an even count the shorter of the two in the middle.
  //
  // Exposure ratios are measured from the pixels of neighboring frames and multiplied. A pair that
  // cannot be measured uses the capture data. Returns plan->error_code.
  E4PIX_API int32_t e4pix_merge_plan(const E4pixMergeFrame *const *frames, int32_t count, E4pixMergePlan *plan);

  // Merges the frames into output_path, a new file. Callers pass a temporary name and rename it
  // after success. After a failure or cancellation the file is already deleted.
  //
  // matrices: count × 9 doubles, the 3×3 matrix from frame i to the reference (row-major, full-size
  // pixel coordinates without rotation). NULL means no alignment. The entry of the reference is
  // ignored.
  //
  // deghost: 0 = off, 1, 2, 3 = low, medium, high. threads: number of threads. Exposure ratios are
  // measured again with matrices. Returns result->error_code.
  E4PIX_API int32_t e4pix_merge_run(const E4pixMergeFrame *const *frames, int32_t count, const double *matrices,
                                    int32_t deghost, int32_t threads, const char *output_path, E4pixCancel *cancel,
                                    E4pixMergeProgress *progress, E4pixMergeResult *result);

#ifdef __cplusplus
}
#endif

#endif // E4PIX_RAW_H