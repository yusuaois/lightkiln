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

  // error_code 里本库自己的错误码（其余是 LibRaw 的：负数见 libraw_const.h 的 LibRaw_errors，正数是 errno）。
  //
  // LibRaw 认得这个文件（能打开，缩略图、元数据都读得出），但没有它用的压缩格式的解码器。例：Nikon Z 8 / Z 9 /
  // Z f / Z6III 的高效压缩（HE / HE*，TicoRAW）、没有 DNG SDK 时的 JPEG XL DNG。只有要解出像素的入口
  // （e4pix_decode_*、e4pix_read_lens_metadata）会返回它；error_message 是压缩格式的名字（英文）。
  // Dart 侧的同名常量在 raw_bridge.dart（kRawErrUnsupportedCompression）
#define E4PIX_ERR_UNSUPPORTED_COMPRESSION (-1003)

  // 解码结果结构
  typedef struct E4pixDecodeResult
  {
    // 错误信息：0 = 成功
    int32_t error_code;
    char error_message[256];

    // 像素维度
    int32_t width;
    int32_t height;
    int32_t channels;         
    int32_t bits_per_channel; // 8 或 16

    // 像素数据
    uint8_t *pixels;
    size_t pixels_size; // 字节数 = width * height * channels * (bits/8)

    // EXIF 元数据
    // LibRaw 的 flip 位域（imgdata.sizes.flip：bit0 水平镜像、bit1 垂直镜像、bit2 转置），
    // 实际见到 0 / 3 / 5 / 6；**不是** EXIF Orientation 1-8。默认 user_flip = -1 时解码输出
    // 已经按它摆正（spike S4）
    int32_t orientation;
    int32_t iso;
    float shutter;      // 秒
    float aperture;     // f-number
    float focal_length; // mm
    char camera_make[64];
    char camera_model[64];
    char lens_model[128];
    int64_t timestamp; // unix epoch seconds

    // 白平衡系数
    float cam_mul[4]; // R, G1, B, G2

    // CA 校正系数（来自 LibRaw aber[]）
    float ca_red;
    float ca_blue;

    // ── 镜头元数据（来自 makernotes）──
    char lens_mount[32];            // LibRaw_camera_mounts 枚举名
    char lens_format[16];           // e.g. "FF", "APS-C"
    char camera_mount[32];          // 机身卡口
    char focal_type[16];            // "Prime" / "Zoom"
    float min_focal;                // 最小焦距 mm
    float max_focal;                // 最大焦距 mm
    float min_focus_distance;       // 最近对焦距离 m
    float max_aperture;             // 最大光圈（最小 f-number）
    float min_aperture;             // 最小光圈（最大 f-number）
    char lens_make[128];            // 镜头制造商

    // 缩略图标记：1=该结果是相机内嵌缩略图
    int32_t is_embedded_thumb;
    int32_t thumb_format; // 0=bitmap, 1=jpeg

    // ── 规范空间 C 的网格（S0）──
    // 非 half-size 解码、按 flip 摆正（含像素宽高比、Fuji 旋转）之后的输出尺寸，
    // 与 e4pix_decode_preview / e4pix_decode_full 的 width × height 相同（spike S4）。
    // 所有入口都填（缩略图、元数据、half-size 解码也填全尺寸的 S0）。
    // 追加在末尾：前面字段的偏移不变；DLL 与 Dart 绑定（raw_bridge_bindings.dart）必须同时更新
    int32_t s0_width;
    int32_t s0_height;
  } E4pixDecodeResult;

  // 解码相机内嵌缩略图
  E4PIX_API E4pixDecodeResult *e4pix_extract_thumb(const char *path);

  // 解码为预览RGB
  // 实时调整面板
  E4PIX_API E4pixDecodeResult *e4pix_decode_preview_fast(const char *path);
  E4PIX_API E4pixDecodeResult *e4pix_decode_preview(const char *path);

  // 解码为全分辨率RGB
  E4PIX_API E4pixDecodeResult *e4pix_decode_full(const char *path);

  // 仅元数据（不 unpack）：EXIF、镜头、LibRaw flip、S0 宽高（s0_width / s0_height）。
  // width / height 是翻转、像素宽高比、Fuji 旋转之前的传感器可见区（LibRaw sizes），不是 S0
  E4PIX_API E4pixDecodeResult *e4pix_read_metadata(const char *path);

  // 释放结果
  E4PIX_API void e4pix_free_result(E4pixDecodeResult *result);

  // CA 校正设置（解码前调用，设置 aber[] 参数）
  E4PIX_API void e4pix_set_ca_correction(int enabled, float ca_red, float ca_blue);

  // 读取镜头元数据（透镜卡口/焦距/光圈等）
  E4PIX_API E4pixDecodeResult *e4pix_read_lens_metadata(const char *path);

  // 工具
  E4PIX_API const char *e4pix_libraw_version(void);

#ifdef __cplusplus
}
#endif

#endif // E4PIX_RAW_H