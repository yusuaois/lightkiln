// pyramid_down.frag —— 把一层 2×2 缩小成下一层（源图金字塔；规范空间 C）
//
// 源图的金字塔层级、「降噪之后再缩小」的预览底图都用它逐级减半（阶段 6 子步骤 g）。
// 输出层的像素 (I, J) ↔ 输入层的像素 [2I, 2I + 2) × [2J, 2J + 2)：**网格锚在层的原点**，与画的是哪一块无关，
// 所以整层和一块区域画出来的同一个像素逐位相同。输入层的宽 / 高是奇数时，输出层是 ceil(W / 2) × ceil(H / 2)，
// 最后一列 / 一行只平均落在输入层之内的纹素（1 个或 2 个），不把边上的纹素重复算进去。
//
// 输入（按名字绑定）
//   uImage      输入层的图（sRGB 编码，预乘 alpha = 1），是层里 uInRect 那一块。Dart 侧用 FilterQuality.none 绑定
//   uInRect     uImage 在输入层里占的像素矩形：x, y = 左上角的下标，z, w = 尺寸
//   uValidRect  输入层的有效范围（像素）：left, top, right, bottom（层的边，不是这一块的边）
//   uLinear     0 = 直接平均 sRGB 编码值（平时，`kPyramidLinearLight` = false）；1 = 在线性光里平均（留着的另一种
//               做法，见下面「颜色空间」）
//   uDither     量化的抖动：x, y = 0（画布已经平移）；z = 开关；w = 盐（见 quantize8）
// 画布：输出层的像素坐标（画一块区域时 Dart 把画布平移到区域的左上角，FlutterFragCoord 不变）
// 输出      2×2（边上 1×2 / 2×1 / 1×1）个纹素的平均，sRGB 编码，A = 1，量化到 8 位（带抖动）。四个 8 位值的平均
//           只有 0、¼、½、¾ 四种小数：四舍五入的话缩小几次之后均值就偏了（全尺寸上降噪、抖动过的结果缩小成预览时
//           又变回台阶），随机取整则每一层的均值都不偏
//
// 坐标约定：像素 (i, j) 覆盖 [i, i+1)；FlutterFragCoord 在 Impeller 上是插值出来的，先取 floor 得到下标（§3.5.22）。
// 颜色空间：平时在 **sRGB 编码值**上平均——界面把画面缩放到屏幕（Flutter 的图像缩放）和多数看图软件都在编码值上
// 做，层级也这样，放大倍率跨过一层时画面的亮度才不跳。代价是高反差的细节（星点、发丝、黑白相间的纹理）缩小后比
// 「按光的强度平均」偏暗：黑白各半在线性光里是 50% 的光（编码值约 188），在编码值上平均是 128（shader 审计 Q11）。
// uLinear = 1 是线性光的做法（每个纹素先解码，平均之后再编码）：等显示的缩放也改成线性光时再打开（§3.5.27）。
// 保护：尺寸下限 1；有效纹素数下限 1；下标钳到纹理内；pow 的底钳到 ≥ 0；循环上限是常量 2；输出钳到 [0, 1] 再量化。

#include <flutter/runtime_effect.glsl>
precision highp float;

uniform vec4 uInRect;
uniform vec4 uValidRect;
uniform float uLinear;
uniform vec4 uDither;

uniform sampler2D uImage;

out vec4 fragColor;

#ifdef WIDE
#include "wide.frag"
#else
#define TOP 1.0
#define LINEAR_TOP 1.0
#define TEXEL(tex, t, tsz) texture(tex, ((t) + 0.5) / (tsz)).rgb
// ---- 8 位量化的抖动：denoise / pyramid_down / geometry_warp / develop / local_apply / history_apply 逐字相同（architecture test 核对），
// Dart 侧是 lib/render/dither.dart ----
// 图像写进 8 位的渲染目标之前在这里量化：q = floor(v·255 + 0.5 + d) / 255。d 是 ±(0.5 − 1/64) 级里均匀分布的抖动
// （随机取整）：v 落在两级之间时取上面一级的概率 ≈ 它离下面一级的距离，所以一片像素的均值不随量化变（降噪之后的平滑
// 渐变被后面的曝光放大时不出台阶），每个像素与四舍五入最多差 1 级；正好在某一级上的值（±1/64 级之内）不动。
// 三个通道用同一个 d：灰的像素量化之后仍然是灰的（黑白照片的 R = G = B 不被破坏，色度上不多出噪声）。
// d 只由「层里的像素下标 + 这个 pass 的盐」决定：uDither = (这次绘制的画布原点在层里的像素下标 x, y；开关；盐)，
// pixel 是画布里的像素下标（floor(FlutterFragCoord)，整数）。下标 + 原点是整数，float32 里精确：同一个像素画整层
// 还是画一块得到同一个 d。哈希是 Hoskins 的 hash13（只有乘、加、fract，不用 sin）。uDither.z < 0.5 时 d = 0。
// quantize8Near：这个像素有同一位置的 8 位输入 ref（调色、局部调整、降噪）时用它——变化不到 1/8 级的通道原样输出
// ref。「这个 pass 没有改动的像素一位都不变」因此不依赖浮点的精度（sRGB → 线性 → sRGB 往返的误差在软件光栅化器上
// 有 0.03 级，超过抖动留的 1/64 级）。
// 保护：v 先钳到 [0, 1]；|d| < 0.5，结果在 [0, 255] 级之内。
float ditherNoise(vec2 pixel) {
    vec3 p = fract(vec3(pixel + uDither.xy, uDither.w) * 0.1031);
    p += dot(p, p.zyx + 31.32);
    return fract((p.x + p.y) * p.z);
}

vec3 quantize8(vec3 v, vec2 pixel) {
    float d = uDither.z > 0.5 ? (ditherNoise(pixel) - 0.5) * (1.0 - 1.0 / 32.0) : 0.0;
    return floor(clamp(v, 0.0, 1.0) * 255.0 + 0.5 + d) / 255.0;
}

vec3 quantize8Near(vec3 v, vec3 ref, vec2 pixel) {
    vec3 keep = step(abs(clamp(v, 0.0, 1.0) - ref) * 255.0, vec3(0.125));
    return mix(quantize8(v, pixel), ref, keep);
}
// ---- 8 位量化的抖动（结束） ----
#endif

vec3 toLinear(vec3 c) {
    c = clamp(c, 0.0, TOP);
    vec3 lo = c / 12.92;
    vec3 hi = pow((c + 0.055) / 1.055, vec3(2.4));
    return mix(hi, lo, vec3(lessThanEqual(c, vec3(0.04045))));
}

vec3 toSrgb(vec3 l) {
    l = clamp(l, 0.0, LINEAR_TOP);
    vec3 lo = l * 12.92;
    vec3 hi = 1.055 * pow(l, vec3(1.0 / 2.4)) - 0.055;
    return mix(hi, lo, vec3(lessThanEqual(l, vec3(0.0031308))));
}

void main() {
    vec2 idx = floor(FlutterFragCoord().xy);
    vec2 base = idx * 2.0;
    vec2 tsz = max(uInRect.zw, vec2(1.0));
    bool linear = uLinear > 0.5;
    vec3 acc = vec3(0.0);
    vec3 first = vec3(0.0);
    float n = 0.0;
    for (int dy = 0; dy < 2; dy++) {
        for (int dx = 0; dx < 2; dx++) {
            vec2 q = base + vec2(float(dx), float(dy));
            if (q.x < uValidRect.x || q.y < uValidRect.y || q.x >= uValidRect.z || q.y >= uValidRect.w) continue;
            vec2 tq = clamp(q - uInRect.xy, vec2(0.0), tsz - vec2(1.0));
            vec3 c = TEXEL(uImage, tq, tsz);
            if (n < 0.5) first = c;
            acc += linear ? toLinear(c) : c;
            n += 1.0;
        }
    }
    vec3 m = acc / max(n, 1.0);
    // 平均与第一个纹素差不到 1/8 级时原样输出它：编码值上平均时这只在平均正好等于它时发生（平均的小数只有
    // 0、¼、½、¾），线性光里平均时纯色块不因为往返的浮点误差变
    fragColor = vec4(quantize8Near(linear ? toSrgb(m) : m, first, idx), 1.0);
}
