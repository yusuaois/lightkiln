#ifndef LIGHTKILN_RAW_H
#define LIGHTKILN_RAW_H

#include <stdint.h>
#include <stddef.h>

#ifdef _WIN32
#ifdef LIGHTKILN_BUILDING_DLL
#define LIGHTKILN_API __declspec(dllexport)
#else
#define LIGHTKILN_API __declspec(dllimport)
#endif
#else
#define LIGHTKILN_API __attribute__((visibility("default")))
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
  // functions that need pixels (lightkiln_decode_*, lightkiln_read_lens_metadata). error_message is the
  // name of the compression in English. The same constant in Dart is kRawErrUnsupportedCompression
  // in raw_bridge.dart.
#define LIGHTKILN_ERR_UNSUPPORTED_COMPRESSION (-1003)

  // The decode was cancelled (lightkiln_cancel_request). The same constant in Dart is kRawErrCancelled
  // in raw_bridge.dart.
#define LIGHTKILN_ERR_CANCELLED (-1005)

  // Cancel token for the cancel argument of lightkiln_decode_rgba8.
  //
  // Any thread may call lightkiln_cancel_request at any time. The decode then ends with
  // LIGHTKILN_ERR_CANCELLED at the next checkpoint (between rows in unpack, between stages of
  // dcraw_process, per band in AHD, per chunk of the final conversion to 8 bits) and frees its
  // memory. Use a token for one decode only, and call lightkiln_cancel_free after that decode has
  // returned.
  typedef struct LightkilnCancel LightkilnCancel;

  // Result of a decode.
  typedef struct LightkilnDecodeResult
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
    // rotation. Equals width × height of lightkiln_decode_preview and lightkiln_decode_full. Every function
    // fills it, also for thumbnails, metadata and half-size decodes.
    //
    // Appended at the end, so that the offsets of the fields above stay the same. The library and
    // the Dart bindings (raw_bridge_bindings.dart) must be updated together.
    int32_t s0_width;
    int32_t s0_height;

    // 1 for a wide-range linear DNG (floating point, three channels, no mosaic), for which
    // lightkiln_decode_rgba8 returns a "wide image".
    int32_t wide;

    // For logs: camera, format, decoder, size and software, and after a decode the levels and whether data was damaged.
    // Empty when the file could not be opened.
    char description[384];
  } LightkilnDecodeResult;

  // Extracts the embedded thumbnail. With thumb_format 0 it is 8-bit RGB, already upright. This
  // includes decoded JPEG XL previews.
  LIGHTKILN_API LightkilnDecodeResult *lightkiln_extract_thumb(const char *path);

  // Decodes an RGB preview for the adjustment panels.
  LIGHTKILN_API LightkilnDecodeResult *lightkiln_decode_preview_fast(const char *path);
  LIGHTKILN_API LightkilnDecodeResult *lightkiln_decode_preview(const char *path);

  // Decodes full-resolution RGB.
  LIGHTKILN_API LightkilnDecodeResult *lightkiln_decode_full(const char *path);

  // Decodes full-resolution 8-bit sRGB RGBA: width × height × 4 bytes, alpha = 255, channels = 4,
  // bits_per_channel = 8.
  //
  // quality: 0 = PPG, 1 = AHD, as in lightkiln_decode_preview and lightkiln_decode_full.
  //
  // lut: 65536 bytes that map 16-bit linear values to 8-bit sRGB. The result is byte-identical to a
  // 16-bit decode followed by this table.
  //
  // cancel: cancel token, or NULL.
  //
  // The caller may take over the pixels: remember result->pixels, set it to null, call
  // lightkiln_free_result, and later release the pixels with lightkiln_free_pixels. Otherwise
  // lightkiln_free_result releases them.
  //
  // When result->wide is 1, the pixels are a "wide image" and quality and lut are ignored. A pixel
  // has 8 bytes (channels = 8): the high bytes of the three channels, 255, their low bytes, 255.
  // The 16-bit value is P(L) ÷ P(16), where L is linear sRGB after the white balance, color matrix
  // and BaselineExposure of the file (1 = white at first view) and P is the sRGB encoding function,
  // extended above 1 by its power function.
  LIGHTKILN_API LightkilnDecodeResult *lightkiln_decode_rgba8(const char *path, int32_t quality, const uint8_t *lut,
                                                  LightkilnCancel *cancel);

  LIGHTKILN_API LightkilnCancel *lightkiln_cancel_new(void);
  LIGHTKILN_API void lightkiln_cancel_request(LightkilnCancel *cancel);
  LIGHTKILN_API void lightkiln_cancel_free(LightkilnCancel *cancel);

  // Frees pixels taken over from a LightkilnDecodeResult. Memory of this library must be freed by this
  // library.
  LIGHTKILN_API void lightkiln_free_pixels(void *pixels);

  // Reads metadata only, without unpack: EXIF, lens, LibRaw flip and the size of S0 (s0_width,
  // s0_height). width and height are the visible sensor area before flip, pixel aspect ratio and
  // Fuji rotation (LibRaw sizes), not S0.
  LIGHTKILN_API LightkilnDecodeResult *lightkiln_read_metadata(const char *path);

  // Frees a result.
  LIGHTKILN_API void lightkiln_free_result(LightkilnDecodeResult *result);

  // Sets the correction of lateral chromatic aberration (aber[]). Call it before decoding.
  LIGHTKILN_API void lightkiln_set_ca_correction(int enabled, float ca_red, float ca_blue);

  // Reads lens metadata such as mount, focal length and aperture.
  LIGHTKILN_API LightkilnDecodeResult *lightkiln_read_lens_metadata(const char *path);

  // Tools
  LIGHTKILN_API const char *lightkiln_libraw_version(void);

  // ---- Merge bracketed RAW files into a wide-range linear DNG ----
  //
  // Order of calls:
  //
  // - lightkiln_merge_probe for every file (header only)
  // - lightkiln_merge_decode for every file: full-size linear values go to a temporary file, only small
  //   images stay in memory
  // - lightkiln_merge_plan: reference frame and exposure ratios
  // - the caller computes the alignment from the small images of lightkiln_merge_gray
  // - lightkiln_merge_run: merges and writes the file
  // - lightkiln_merge_frame_free for every frame
  //
  // Coordinates are in the visible area without rotation. The orientation flag is only copied into
  // the file. One cancel token can be used for all calls of a merge: once set, they end with
  // LIGHTKILN_ERR_CANCELLED.

  // This kind of photo is not supported. LightkilnMergeInfo.kind tells which one, error_message
  // explains it in English.
#define LIGHTKILN_ERR_MERGE_KIND (-1006)
  // The files cannot be merged together: kind, camera, visible size or mosaic pattern differ.
#define LIGHTKILN_ERR_MERGE_MISMATCH (-1007)
  // Reading or writing the temporary or output file failed.
#define LIGHTKILN_ERR_MERGE_IO (-1008)
  // Invalid argument.
#define LIGHTKILN_ERR_MERGE_ARGUMENT (-1009)

  // Kind of a photo, by the nature of its data. Supported:
#define LIGHTKILN_MERGE_KIND_MOSAIC 0 // mosaic with three colors
#define LIGHTKILN_MERGE_KIND_MONO 1   // no color filter, one channel
#define LIGHTKILN_MERGE_KIND_LINEAR 2 // integer linear DNG, already demosaiced
  // Not supported:
#define LIGHTKILN_MERGE_KIND_FOUR_COLOR 10 // four filter colors
#define LIGHTKILN_MERGE_KIND_LAYERED 11    // layered sensor
#define LIGHTKILN_MERGE_KIND_DIAGONAL 12   // diagonal pixel layout
#define LIGHTKILN_MERGE_KIND_DOWNSIZED 13  // reduced in the camera, no longer a mosaic
#define LIGHTKILN_MERGE_KIND_NON_SQUARE 14 // pixels are not square
#define LIGHTKILN_MERGE_KIND_FLOAT 15      // floating-point DNG, including merged files

#define LIGHTKILN_MERGE_MAX_FRAMES 9
  // Histogram of the resulting luminance. Bin 0 has values with log2 below −16 (and 0), then 8 bins
  // per stop over 24 stops, and the last bin has values with log2 of 8 or more. Luminance = (R + 2G
  // + B) / 4 after white balance, where the full scale of the reference is 1.
#define LIGHTKILN_MERGE_HIST_BINS 194

  // The members of the four structs below are aligned to 8 bytes, without padding in between or at
  // the end. Callers check this with lightkiln_merge_sizeof.

  // Properties of a photo. 560 bytes.
  typedef struct LightkilnMergeInfo
  {
    int64_t timestamp; // Unix seconds, 0 when missing
    int32_t error_code;
    int32_t kind;      // LIGHTKILN_MERGE_KIND_*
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
  } LightkilnMergeInfo;

  // Progress, readable from another thread (isolate) at any time. 16 bytes.
#define LIGHTKILN_MERGE_STAGE_UNPACK 1   // unpack the raw data; done and total stay unchanged
#define LIGHTKILN_MERGE_STAGE_DEVELOP 2  // demosaic; done and total stay unchanged
#define LIGHTKILN_MERGE_STAGE_STORE 3    // write the temporary file and make the small images; done and total are rows
#define LIGHTKILN_MERGE_STAGE_PREPARE 4  // measure exposure ratios and open the output file; done and total stay unchanged
#define LIGHTKILN_MERGE_STAGE_MERGE 5    // merge; done and total are rows
#define LIGHTKILN_MERGE_STAGE_FINISH 6   // finish and flush to disk
  typedef struct LightkilnMergeProgress
  {
    int32_t stage;
    int32_t done;
    int32_t total;
    int32_t reserved;
  } LightkilnMergeProgress;

  // Reference photo and exposures. 376 bytes.
  typedef struct LightkilnMergePlan
  {
    // Exposure relative to the reference, which is 1.
    double exposure[LIGHTKILN_MERGE_MAX_FRAMES];
    // With the frames sorted by exposure, how the ratio to the next shorter one was found: 1 =
    // measured from pixels, 0 = not measurable and taken from the capture data. 1 for the shortest
    // frame.
    int32_t measured[LIGHTKILN_MERGE_MAX_FRAMES];
    int32_t reference;
    int32_t error_code;
    int32_t reserved;
    char error_message[256];
  } LightkilnMergePlan;

  // Result of a merge. 1944 bytes.
  typedef struct LightkilnMergeResult
  {
    uint64_t histogram[LIGHTKILN_MERGE_HIST_BINS];
    double exposure[LIGHTKILN_MERGE_MAX_FRAMES];
    // Share detected as moved, 0 without ghost removal.
    double moved_share;
    // BaselineExposure written to the file.
    double baseline_exposure;
    int32_t measured[LIGHTKILN_MERGE_MAX_FRAMES];
    int32_t reference;
    // 1 when most of the picture was detected as moved, usually because of a failed alignment. The
    // detection was then ignored.
    int32_t deghost_dropped;
    int32_t error_code;
    char error_message[256];
  } LightkilnMergeResult;

  // Returns the free space in bytes on the disk of dir (UTF-8), −1 when unknown. The temporary
  // files need 6 bytes per pixel and frame, plus the output.
  LIGHTKILN_API int64_t lightkiln_free_space(const char *dir);

  // Returns the size of a struct. which: 0 = LightkilnMergeInfo, 1 = LightkilnMergeProgress, 2 =
  // LightkilnMergePlan, 3 = LightkilnMergeResult. 0 for others.
  LIGHTKILN_API int32_t lightkiln_merge_sizeof(int32_t which);

  // Full-size linear values and small images of a frame.
  typedef struct LightkilnMergeFrame LightkilnMergeFrame;

  // Reads the header without decoding: size, kind and capture data. Returns info->error_code, 0
  // when the file can be merged.
  LIGHTKILN_API int32_t lightkiln_merge_probe(const char *path, LightkilnMergeInfo *info);

  // Decodes a frame. Writes the full-size linear values to temp_path, a new file with 6 bytes per
  // pixel, which lightkiln_merge_frame_free deletes. Returns NULL on failure, with the reason in info
  // and the temporary file deleted. progress may be NULL.
  LIGHTKILN_API LightkilnMergeFrame *lightkiln_merge_decode(const char *path, const char *temp_path, LightkilnCancel *cancel,
                                                LightkilnMergeProgress *progress, LightkilnMergeInfo *info);
  LIGHTKILN_API void lightkiln_merge_frame_free(LightkilnMergeFrame *frame);

  // Size of the small gray images for the alignment. The long edge is at most 2400 for level 0 and
  // 600 for level 1, reduced by area averaging and never enlarged.
  //
  // With r = full width ÷ small width, column i of the small image is at r · i + (r − 1) / 2 in the
  // full image, and rows likewise.
  LIGHTKILN_API int32_t lightkiln_merge_gray_size(const LightkilnMergeFrame *frame, int32_t level, int32_t *width, int32_t *height);
  // Writes linear luminance × gain (usually 1 ÷ exposure of the frame), clipped to 1 and encoded as
  // 8-bit sRGB, to out (width × height bytes).
  LIGHTKILN_API int32_t lightkiln_merge_gray(const LightkilnMergeFrame *frame, int32_t level, float gain, uint8_t *out);

  // Checks whether the frames can be merged and determines the reference and all exposures. The
  // reference has the middle exposure, for an even count the shorter of the two in the middle.
  //
  // Exposure ratios are measured from the pixels of neighboring frames and multiplied. A pair that
  // cannot be measured uses the capture data. Returns plan->error_code.
  LIGHTKILN_API int32_t lightkiln_merge_plan(const LightkilnMergeFrame *const *frames, int32_t count, LightkilnMergePlan *plan);

  // Merges the frames into output_path, a new file. Callers pass a temporary name and rename it
  // after success. After a failure or cancellation the file is already deleted.
  //
  // matrices: count × 9 doubles, the 3×3 matrix from frame i to the reference (row-major, full-size
  // pixel coordinates without rotation). NULL means no alignment. The entry of the reference is
  // ignored.
  //
  // deghost: 0 = off, 1, 2, 3 = low, medium, high. threads: number of threads. Exposure ratios are
  // measured again with matrices. Returns result->error_code.
  LIGHTKILN_API int32_t lightkiln_merge_run(const LightkilnMergeFrame *const *frames, int32_t count, const double *matrices,
                                    int32_t deghost, int32_t threads, const char *output_path, LightkilnCancel *cancel,
                                    LightkilnMergeProgress *progress, LightkilnMergeResult *result);

#ifdef __cplusplus
}
#endif

#endif // LIGHTKILN_RAW_H