// history_apply.frag —— 恢复历史画面（§3.5.2 HistoryApply）
//
// out = mix(in, snap, c)：in 是上一个节点的图，snap 是快照的画面（快照的子文档在同一个矩形上截到 Tap.localsApplied 的
// 结果），c 是这个局部调整的蒙版。蒙版的组件在这里当场折叠（foldMask，与 mask_compose.frag、local_apply.frag 逐字
// 相同的一段，architecture test 核对；折叠的定义、uMask / uCompOp / uCompA / uCompB / uOutput 的格式见
// mask_compose.frag），含 amount、invert。组件超过一个 pass 的容量（8 个、其中 3 个带纹理）时，前面几组先由
// mask_compose.frag 折叠成一张中间结果，当作第一个带纹理的组件进来（与 local_apply.frag 相同）。
//
// 输入
//   uInput     上一个节点的图（sRGB 编码，预乘 alpha = 1）；FilterQuality.none
//   uSnapshot  快照的画面：sRGB 编码，预乘 alpha = 1，与 uInput 同尺寸、是输出层里同一个矩形；FilterQuality.none
//   uCov0..2   带纹理的组件的覆盖率（预乘白色，读 .a），与 uInput 同尺寸；FilterQuality.none。不用的绑任意图
//   uDeveloped 当前文档调色之后的图（Tap.developed）：sRGB 编码，预乘 alpha = 1（不透明），与 uInput 同尺寸；
//              FilterQuality.none。明亮度范围、颜色范围组件读它；没有这两种组件时绑任意图（不读）
//   uMask、uCompOp[8]、uCompA[8]、uCompB[8]、uColorX[8]、uColorU[8]、uColorV[8]、uColorR[8]、uOutput
//              蒙版的折叠（见 mask_compose.frag）
//   uDither    量化的抖动：x, y = 这个矩形左上角在输出层（这一 LOD）里的像素下标；z = 开关；w = 盐（见 quantize8）
//   uSize      画布尺寸（像素）
// 输出      (rgb, 1)
//
// 颜色空间：混合在 **sRGB 编码值**上做（与 local_apply.frag 最后按覆盖率混合的那一步相同）；明亮度范围的亮度是
// uDeveloped 的 sRGB 编码值的加权和（见 local_apply.frag）。
// 坐标约定：画布像素中心 = FlutterFragCoord，与各个输入的纹素一一对应（都按最近邻读）。画布是输出层的整层或其中一个
// 矩形（tile），不缩放；解析蒙版用的 L0 位置 p = 像素中心·2^k + 原点，像素中心先吸附到 floor(p) + 0.5，同一个像素在
// 整层和在 tile 里得到同一个 p。
// 保护：画布尺寸的分母不小于 1；蒙版折叠的保护见 mask_compose.frag（覆盖率钳到 [0, 1]）；输出钳到 [0, 1]、量化到 8 位
// （quantize8Near：覆盖率为 0 的像素原样输出输入；为 1 的像素输出快照的 8 位值，抖动不移动正好在某一级上的值）。

#include <flutter/runtime_effect.glsl>

precision highp float;

uniform vec2 uSize;
uniform vec4 uOutput;
uniform vec4 uMask;
uniform vec4 uCompOp[8];
uniform vec4 uCompA[8];
uniform vec4 uCompB[8];
uniform vec4 uColorX[8];
uniform vec4 uColorU[8];
uniform vec4 uColorV[8];
uniform vec4 uColorR[8];
uniform vec4 uDither;

uniform sampler2D uInput;
uniform sampler2D uSnapshot;
uniform sampler2D uCov0;
uniform sampler2D uCov1;
uniform sampler2D uCov2;
uniform sampler2D uDeveloped;

out vec4 fragColor;

#ifdef WIDE
#include "wide.frag"
#define STORE(v) quantize8(v, vec2(0.0))
#else
#define TEXEL(tex, t, tsz) texture(tex, uv).rgb
#define STORE(v) (v)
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

// ---- 颜色的距离：mask_compose.frag、local_apply.frag 与 history_apply.frag 逐字相同（architecture test 核对），
// Dart 侧是 lib/core/color/color_distance.dart ----
// 颜色范围：像素和取的颜色都换成明暗 X 和颜色 (u, v)，再比。metric < 0.5（srgb）：X、u、v = R、G、B 各除以 √3；
// 否则（ycc）：X = BT.709 的亮度，u = (B − X) / 1.8556，v = (R − X) / 1.5748，都在 sRGB 编码值上算。
// 一次比四个颜色（一个 vec4 是四个颜色的同一个分量），取最近的；r = 1 / max(X, 0.02)，在 Dart 里算好：
//   g = 1 + λ·(Xp·r − 1)，d² = w·(Xp − X)² + (up − g·u)² + (vp − g·v)²
vec3 colorFeature(vec3 srgb, float metric) {
    vec3 c = clamp(srgb, 0.0, 1.0);
    if (metric < 0.5) return c * 0.57735026918962576;
    float x = dot(c, vec3(0.2126, 0.7152, 0.0722));
    return vec3(x, (c.b - x) * 0.53890925, (c.r - x) * 0.63500127);
}

float colorDistance(vec3 p, vec4 x, vec4 u, vec4 v, vec4 r, float w, float lambda) {
    vec4 g = vec4(1.0) + lambda * (p.x * r - vec4(1.0));
    vec4 dx = vec4(p.x) - x;
    vec4 du = vec4(p.y) - g * u;
    vec4 dv = vec4(p.z) - g * v;
    vec4 d2 = w * dx * dx + du * du + dv * dv;
    return sqrt(max(min(min(d2.x, d2.y), min(d2.z, d2.w)), 0.0));
}
// ---- 颜色的距离（结束） ----

// ---- 蒙版折叠：mask_compose.frag、local_apply.frag 与 history_apply.frag 逐字相同（architecture test 核对），
// Dart 侧是 lib/render/graph/v2/mask_fold.dart ----
const int MASK_COMPONENTS = 8;

float linearMask(vec2 p, vec4 a) {
    vec2 s = a.xy;
    vec2 dir = a.zw - s;
    float lenSq = dot(dir, dir);
    if (lenSq < 1e-12) return 0.0;
    return smoothstep(0.0, 1.0, dot(p - s, dir) / lenSq);
}

float radialMask(vec2 p, vec4 a, vec4 b) {
    vec2 local = p - a.xy;
    local = vec2(b.x * local.x - b.y * local.y, b.y * local.x + b.x * local.y);
    float rx = max(a.z, 1e-3);
    float ry = max(a.w, 1e-3);
    float d = (local.x * local.x) / (rx * rx) + (local.y * local.y) / (ry * ry);
    float feather = clamp(b.z, 0.0, 1.0);
    float inside = feather < 1e-6 ? step(d, 1.0) : 1.0 - smoothstep(1.0 - feather, 1.0, d);
    return b.w > 0.5 ? 1.0 - inside : inside;
}

float rangeEdgeUp(float lo, float hi, float x) {
    return hi - lo < 1e-6 ? step(hi, x) : smoothstep(lo, hi, x);
}

float rangeMask(vec3 developed, vec4 r) {
    float lum = dot(clamp(developed, 0.0, 1.0), vec3(0.2126, 0.7152, 0.0722));
    if (r.x < 0.5) return 1.0 - smoothstep(0.0, 0.75, lum);
    if (r.x < 1.5) return smoothstep(0.0, 0.5, lum) * (1.0 - smoothstep(0.5, 1.0, lum));
    if (r.x < 2.5) return smoothstep(0.25, 1.0, lum);
    float f = max(r.w, 0.0);
    return rangeEdgeUp(r.y - f, r.y, lum) * (1.0 - rangeEdgeUp(r.z, r.z + f, lum));
}

// p：这个像素的 L0 输出位置；uv：这个像素在各张输入纹理里的坐标（都与画布同尺寸）。
// 纹理只在用到的那一项里读：一个画笔组件的局部调整每个像素只读一张覆盖率（它的大部分像素覆盖率是 0，
// local_apply 在那里提前返回——三张覆盖率和调色之后的图都先读出来的话，这条最常走的路要多读三四次纹理，
// 手机上 1:1 改一次曝光 115 → 160 ms）。都按最近邻读、只有一级 mip，在分支里读没有导数的问题
float foldMask(vec2 p, vec2 uv) {
    float c = 0.0;
    for (int i = 0; i < MASK_COMPONENTS; i++) {
        if (float(i) >= uMask.x) break;
        vec4 op = uCompOp[i];
        float x;
        if (op.z < 0.5) {
            x = texture(uCov0, uv).a;
        } else if (op.z < 1.5) {
            x = texture(uCov1, uv).a;
        } else if (op.z < 2.5) {
            x = texture(uCov2, uv).a;
        } else if (op.z < 3.5) {
            x = linearMask(p, uCompA[i]);
        } else if (op.z < 4.5) {
            x = radialMask(p, uCompA[i], uCompB[i]);
        } else if (op.z < 5.5) {
            x = rangeMask(texture(uDeveloped, uv).rgb, uCompA[i]);
        } else {
            vec4 band = uCompA[i];
            vec3 f = colorFeature(texture(uDeveloped, uv).rgb, uCompB[i].x);
            float d = colorDistance(f, uColorX[i], uColorU[i], uColorV[i], uColorR[i], band.z, band.w);
            float k = clamp((d - band.x) * band.y, 0.0, 1.0);
            x = 1.0 - k * k * (3.0 - 2.0 * k);
        }
        float o = clamp(op.y, 0.0, 1.0);
        x = clamp(x, 0.0, 1.0) * o;
        if (op.x < 0.5) {
            c = c + (1.0 - c) * x;
        } else if (op.x < 1.5) {
            c = c * (1.0 - x);
        } else {
            c = c * (1.0 - o + x);
        }
        c = clamp(c, 0.0, 1.0);
    }
    if (uMask.z > 0.5) c = 1.0 - c;
    return clamp(c * clamp(uMask.y, 0.0, 1.0), 0.0, 1.0);
}
// ---- 蒙版折叠（结束） ----

void main() {
    vec2 fc = floor(FlutterFragCoord().xy) + 0.5;
    vec2 uv = fc / max(uSize, vec2(1.0));
    vec3 src = TEXEL(uInput, fc - 0.5, max(uSize, vec2(1.0)));
    vec2 p = fc * uOutput.z + uOutput.xy;
    float c = foldMask(p, uv);
    if (c <= 0.0) {
        fragColor = vec4(STORE(src), 1.0);
        return;
    }
    vec3 snap = TEXEL(uSnapshot, fc - 0.5, max(uSize, vec2(1.0)));
    // 量化到 8 位（带抖动；变化不到 1/8 级的通道原样输出输入）。fc − 0.5 = 画布里的像素下标
    fragColor = vec4(quantize8Near(mix(src, snap, c), src, fc - 0.5), 1.0);
}
