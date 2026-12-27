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
  // Z f / Z6III 的高效压缩（HE / HE*，TicoRAW）、还有马赛克的 JPEG XL DNG。只有要解出像素的入口
  // （e4pix_decode_*、e4pix_read_lens_metadata）会返回它；error_message 是压缩格式的名字（英文）。
  // Dart 侧的同名常量在 raw_bridge.dart（kRawErrUnsupportedCompression）
#define E4PIX_ERR_UNSUPPORTED_COMPRESSION (-1003)

  // 解码被取消（e4pix_cancel_request）。Dart 侧的同名常量在 raw_bridge.dart（kRawErrCancelled）
#define E4PIX_ERR_CANCELLED (-1005)

  // 取消令牌：交给 e4pix_decode_rgba8 的 cancel。别的线程可以随时 e4pix_cancel_request，解码在下一个检查点
  // （unpack 的逐行循环、dcraw_process 的各个阶段之间、AHD 的每一条带、最后转 8 位的每一段）以
  // E4PIX_ERR_CANCELLED 结束，已经分配的内存都放掉。一个令牌只给一次解码用；用它的解码返回之后才能
  // e4pix_cancel_free
  typedef struct E4pixCancel E4pixCancel;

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

    // 1 = 宽范围的线性 DNG（浮点、三通道、没有马赛克），e4pix_decode_rgba8 给的是「宽图」
    int32_t wide;
  } E4pixDecodeResult;

  // 解码相机内嵌缩略图。thumb_format 为 0 时是 8 位 RGB，已经照照片的方向转正（JPEG XL 的预览也解好了给）
  E4PIX_API E4pixDecodeResult *e4pix_extract_thumb(const char *path);

  // 解码为预览RGB
  // 实时调整面板
  E4PIX_API E4pixDecodeResult *e4pix_decode_preview_fast(const char *path);
  E4PIX_API E4pixDecodeResult *e4pix_decode_preview(const char *path);

  // 解码为全分辨率RGB
  E4PIX_API E4pixDecodeResult *e4pix_decode_full(const char *path);

  // 解码为全分辨率的 8 位 sRGB RGBA（width × height × 4 字节，alpha = 255；channels = 4，bits_per_channel = 8）。
  // quality：0 = PPG，1 = AHD（与 e4pix_decode_preview / e4pix_decode_full 相同）。
  // lut：65536 字节，16 位线性值 → 8 位 sRGB 编码值（调用方给；与「16 位传回去再查这张表」逐字节相同）。
  // 结果的像素可以交给调用方长期持有：把 result->pixels 记下、置空，再 e4pix_free_result；像素用
  // e4pix_free_pixels 释放。没有交出去的像素仍由 e4pix_free_result 释放
  // cancel：取消令牌（可以是 NULL = 不能取消）
  // result->wide 为 1 时像素是「宽图」（quality、lut 不看）：每个像素 8 字节（channels = 8），三个通道的高 8 位、255、
  // 三个通道的低 8 位、255。存的是 P(L) ÷ P(16) 的 16 位：L 是照文件里的白平衡、颜色矩阵、BaselineExposure
  // 得到的线性 sRGB（1 = 第一眼的白），P 是 sRGB 的编码函数，1 以上照它的幂函数延伸
  E4PIX_API E4pixDecodeResult *e4pix_decode_rgba8(const char *path, int32_t quality, const uint8_t *lut,
                                                  E4pixCancel *cancel);

  E4PIX_API E4pixCancel *e4pix_cancel_new(void);
  E4PIX_API void e4pix_cancel_request(E4pixCancel *cancel);
  E4PIX_API void e4pix_cancel_free(E4pixCancel *cancel);

  // 释放从 E4pixDecodeResult 交出来的像素缓冲（本库分配的内存要用本库的 free）
  E4PIX_API void e4pix_free_pixels(void *pixels);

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

  // ---------- 包围曝光的几张 RAW 合成一个宽范围的线性 DNG ----------
  //
  // 次序：每张 e4pix_merge_probe（只读文件头）→ 每张 e4pix_merge_decode（全尺寸的线性值写进临时文件，
  // 内存里只留小图）→ e4pix_merge_plan（谁是参考张、各张的曝光比）→ 调用的人用 e4pix_merge_gray 的小图
  // 算对齐 → e4pix_merge_run（合成、写文件）→ 每张 e4pix_merge_frame_free。
  // 坐标都是没有转过的可见区；方向标记只是照抄进文件。
  // 取消：同一个令牌可以连着给这一次合成里的每一次调用，置位之后它们都以 E4PIX_ERR_CANCELLED 结束

  // 这一种照片不收，E4pixMergeInfo.kind 说是哪一种；error_message 是英文的说明
#define E4PIX_ERR_MERGE_KIND (-1006)
  // 这几张不能放在一起合：种类、机身、可见区的尺寸、马赛克的排列有不一样的
#define E4PIX_ERR_MERGE_MISMATCH (-1007)
  // 临时文件、输出文件读写失败
#define E4PIX_ERR_MERGE_IO (-1008)
  // 参数不对
#define E4PIX_ERR_MERGE_ARGUMENT (-1009)

  // 照片的种类，只看数据的性质。收的三种：
#define E4PIX_MERGE_KIND_MOSAIC 0 // 三色的马赛克
#define E4PIX_MERGE_KIND_MONO 1   // 没有滤色片、一个通道
#define E4PIX_MERGE_KIND_LINEAR 2 // 已经解过马赛克的整数线性 DNG
  // 不收的：
#define E4PIX_MERGE_KIND_FOUR_COLOR 10 // 四种滤色片
#define E4PIX_MERGE_KIND_LAYERED 11    // 三层感光
#define E4PIX_MERGE_KIND_DIAGONAL 12   // 斜着排的像素
#define E4PIX_MERGE_KIND_DOWNSIZED 13  // 相机里缩小过、已经不是马赛克的
#define E4PIX_MERGE_KIND_NON_SQUARE 14 // 像素不是方的
#define E4PIX_MERGE_KIND_FLOAT 15      // 浮点的 DNG（合成出来的文件也是）

#define E4PIX_MERGE_MAX_FRAMES 9
  // 结果亮度的直方图：第 0 格是 log2 亮度 < −16 的（含 0），之后每档 8 格、共 24 档，最后一格是 ≥ 8 的。
  // 亮度 = 白平衡之后的 (R + 2G + B) / 4，参考张的满量程 = 1
#define E4PIX_MERGE_HIST_BINS 194

  // 下面四个结构里的成员都按 8 字节对齐排好，中间和末尾没有空隙；e4pix_merge_sizeof 给调用的人核对

  // 一张照片的情况。560 字节
  typedef struct E4pixMergeInfo
  {
    int64_t timestamp; // unix 秒；没有是 0
    int32_t error_code;
    int32_t kind;      // E4PIX_MERGE_KIND_*
    int32_t width;     // 可见区，没有转过
    int32_t height;
    int32_t flip;      // LibRaw 的 flip：0 / 3 / 5 / 6
    uint32_t pattern;  // 马赛克排列的指纹，只用来比是不是一样
    float iso;
    float shutter;     // 秒
    float aperture;
    float focal_length;
    char make[64];
    char model[64];
    char lens[128];
    char error_message[256];
  } E4pixMergeInfo;

  // 进度，别的线程（isolate）随时来读。16 字节
#define E4PIX_MERGE_STAGE_UNPACK 1   // 解压原始数据；done / total 不走
#define E4PIX_MERGE_STAGE_DEVELOP 2  // 解马赛克；done / total 不走
#define E4PIX_MERGE_STAGE_STORE 3    // 存临时文件、做小图；done / total 是行
#define E4PIX_MERGE_STAGE_PREPARE 4  // 量曝光比、开输出文件；done / total 不走
#define E4PIX_MERGE_STAGE_MERGE 5    // 合成；done / total 是行
#define E4PIX_MERGE_STAGE_FINISH 6   // 收尾、刷盘
  typedef struct E4pixMergeProgress
  {
    int32_t stage;
    int32_t done;
    int32_t total;
    int32_t reserved;
  } E4pixMergeProgress;

  // 谁是参考张、各张的曝光。376 字节
  typedef struct E4pixMergePlan
  {
    // 相对参考张的曝光（参考张 = 1）
    double exposure[E4PIX_MERGE_MAX_FRAMES];
    // 按曝光排好之后，这一张和比它短的那一张之间的比：1 = 用像素量出来的，0 = 量不出来、用的拍摄信息
    // （最短的那一张是 1）
    int32_t measured[E4PIX_MERGE_MAX_FRAMES];
    int32_t reference;
    int32_t error_code;
    int32_t reserved;
    char error_message[256];
  } E4pixMergePlan;

  // 合成的结果。1944 字节
  typedef struct E4pixMergeResult
  {
    uint64_t histogram[E4PIX_MERGE_HIST_BINS];
    double exposure[E4PIX_MERGE_MAX_FRAMES];
    // 判成「动了」的占多少（去重影关着时是 0）
    double moved_share;
    // 写进文件的 BaselineExposure
    double baseline_exposure;
    int32_t measured[E4PIX_MERGE_MAX_FRAMES];
    int32_t reference;
    // 1 = 大半都判成动了（多半是没对齐），没有照做，按没动合的
    int32_t deghost_dropped;
    int32_t error_code;
    char error_message[256];
  } E4pixMergeResult;

  // dir（UTF-8）所在的盘还能写多少字节；量不出来回 −1。临时文件每张每个像素 6 字节，输出另算
  E4PIX_API int64_t e4pix_free_space(const char *dir);

  // which：0 = E4pixMergeInfo，1 = E4pixMergeProgress，2 = E4pixMergePlan，3 = E4pixMergeResult；别的回 0
  E4PIX_API int32_t e4pix_merge_sizeof(int32_t which);

  // 一张的全尺寸线性值和小图
  typedef struct E4pixMergeFrame E4pixMergeFrame;

  // 只读文件头，不解码：尺寸、种类、拍摄信息。回 info->error_code（0 = 能收）
  E4PIX_API int32_t e4pix_merge_probe(const char *path, E4pixMergeInfo *info);

  // 解一张。全尺寸的线性值写进 temp_path（新建；每个像素 6 字节），这个文件由 e4pix_merge_frame_free 删。
  // 失败回 NULL，原因在 info 里，临时文件已经删掉。progress 可以是 NULL
  E4PIX_API E4pixMergeFrame *e4pix_merge_decode(const char *path, const char *temp_path, E4pixCancel *cancel,
                                                E4pixMergeProgress *progress, E4pixMergeInfo *info);
  E4PIX_API void e4pix_merge_frame_free(E4pixMergeFrame *frame);

  // 对齐用的灰度小图：level 0 的长边不超过 2400，level 1 不超过 600（面积平均缩的，原图不到就不缩）。
  // 小图的 (i, j) 对着全尺寸的 (i × 宽的比 + (宽的比 − 1) / 2, …)，宽的比 = 全尺寸的宽 ÷ 小图的宽
  E4PIX_API int32_t e4pix_merge_gray_size(const E4pixMergeFrame *frame, int32_t level, int32_t *width, int32_t *height);
  // 线性亮度 × gain（一般给 1 ÷ 这一张的曝光）、削到 1、编码成 sRGB 的 8 位，写进 out（宽 × 高 字节）
  E4PIX_API int32_t e4pix_merge_gray(const E4pixMergeFrame *frame, int32_t level, float gain, uint8_t *out);

  // 这几张能不能一起合、谁是参考张（曝光居中的；偶数张时是中间两张里短的）、各张的曝光。
  // 曝光比按相邻的两张用像素量、再连乘；量不出来的那一对用拍摄信息。回 plan->error_code
  E4PIX_API int32_t e4pix_merge_plan(const E4pixMergeFrame *const *frames, int32_t count, E4pixMergePlan *plan);

  // 合成，写进 output_path（新建；调用的人给临时的名字，成功之后自己改名；失败、取消时文件已经删掉）。
  // matrices：count × 9 个 double，第 i 张 → 参考张的 3×3（行优先，全尺寸、没有转过的像素坐标）；
  // NULL = 都不用对齐。参考张的那一份不看。
  // deghost：0 关，1 / 2 / 3 = 低 / 中 / 高。threads：用几个线程。
  // 曝光比照着 matrices 重新量一遍。回 result->error_code
  E4PIX_API int32_t e4pix_merge_run(const E4pixMergeFrame *const *frames, int32_t count, const double *matrices,
                                    int32_t deghost, int32_t threads, const char *output_path, E4pixCancel *cancel,
                                    E4pixMergeProgress *progress, E4pixMergeResult *result);

#ifdef __cplusplus
}
#endif

#endif // E4PIX_RAW_H