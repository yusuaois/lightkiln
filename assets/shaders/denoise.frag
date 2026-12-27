// denoise.frag —— 明度 + 颜色降噪的最后一步（新管线的 DocDenoiseNode：规范空间 C，修饰层之前）
//
// 按 shader 审计 Q8 改写（阶段 6 子步骤 e）：
// - 明度：亮度上的双边滤波，空间核是离散高斯，**按 L0 定**（σ = 1.5 L0 px / 2^k），各 LOD 覆盖同样的 L0 范围；
// - 颜色：低分辨率上求好的色度（`denoise_chroma_down.frag` → `denoise_chroma.frag`，因子 f）在这里上采样回规范层：
//   取双线性的 4 个低分辨率邻居，权重 = 双线性权重 × 亮度相似度 × 色度相似度（按亮度 / 强色度边缘引导，彩色边缘
//   不渗出 f 个像素），归一化；和为 0 时退回双线性。
// 空间权重由 Dart 算好传入（审计 P4）。
//
// 整层和一块区域画出来的同一个像素逐位相同（阶段 6 子步骤 d 起）：坐标是**层的像素坐标**（画一块区域时
// Dart 把画布平移到区域的左上角，FlutterFragCoord 不变），先取 floor 得到下标；取样按层的像素下标取最近的纹素，
// 钳到有效范围，与输入纹理是哪一块无关。低分辨率网格锚在层的原点（像素 (I, J) ↔ [f·I, f·I + f) × [f·J, f·J + f)）。
//
// 输入（按名字绑定）
//   uImage       上一步的图（sRGB 编码，预乘 alpha = 1），是层里 uInRect 那一块；FilterQuality.none
//   uInRect      uImage 在层里占的像素矩形：x, y = 左上角的下标，z, w = 尺寸。要包住输出矩形 ⊕ halo
//                （`denoiseHalo`），裁到层内
//   uValidRect   层的有效范围（像素）：left, top, right, bottom。邻域取样钳到它里面——图像边上钳到图像边，
//                区域边上读 halo 里的邻居
//   uLumaKernel  明度的一维空间权重：uLumaKernel[j / 4][j % 4] = 偏移 j − uLumaTaps 的权重（j = 0..2·uLumaTaps），
//                二维是乘积
//   uLumaTaps    明度核的半宽（整数，1..4）
//   uLumaInv2s2  明度的值域权重 exp(−d²·k) 里的 k = 1 / (2σ²)，σ = 值域 σ（亮度，编码值，下限 1e-4）。由 Dart
//                算好（f32Inv2Sigma2）：只依赖 uniform 的除法不在这里做——GPU 的除法不是精确舍入的
//   uLuma        明度降噪的混合比例 0..1（0 = 不做）
//   uChroma      `denoise_chroma.frag` 的结果（12 位的 (Cb, Cr)），是低分辨率层里 uChromaRect 那一块；FilterQuality.none。
//                uColor = 0 时绑一张占位图、不读
//   uChromaRect  uChroma 在低分辨率层里占的像素矩形（x, y, 宽, 高）
//   uLowSize     低分辨率层的尺寸（宽, 高）= ceil(层 / f)
//   uFactor      f（1、2、4）
//   uGuide       上采样的引导 σ：x = 亮度差，y = 色度差，下限 1e-4
//   uColor       颜色降噪的混合比例 0..1（0 = 不做）
//   uDither      量化的抖动：x, y = 0（画布已经平移，FlutterFragCoord 就是层的像素坐标）；z = 开关；w = 盐（见 quantize8）
// 输出      (rgb, 1)，量化到 8 位（带抖动，见 quantize8Near：变化不到 1/8 级的通道原样输出中心像素）；
//           两项都不做时原样输出中心像素
//
// 坐标约定：像素 (i, j) 覆盖 [i, i+1)，中心 (i+0.5, j+0.5)；低分辨率像素 I 的中心在规范层的 (I + 0.5)·f。
// FlutterFragCoord 在 Impeller 上是插值出来的，先取 floor 得到下标（§3.5.22）。
// 颜色空间：在 **sRGB 编码值**的 YCbCr（BT.709 系数）上做，不先转线性（与改动前相同）。
// 保护：尺寸下限 1；引导 σ 下限 1e-4（值域 σ 的下限在 Dart 侧）；权重和为 0 时保留中心像素（明度）/ 退回双线性（颜色）；
// 下标钳到有效范围和纹理内；循环上限是常量 9；输出钳到 [0, 1] 再量化。

#include <flutter/runtime_effect.glsl>
precision highp float;

uniform vec4  uInRect;
uniform vec4  uValidRect;
uniform vec4  uLumaKernel[3];
uniform float uLumaTaps;
uniform float uLumaInv2s2;
uniform float uLuma;
uniform vec4  uChromaRect;
uniform vec2  uLowSize;
uniform float uFactor;
uniform vec2  uGuide;
uniform float uColor;
uniform vec4  uDither;

uniform sampler2D uImage;
uniform sampler2D uChroma;

out vec4 fragColor;

#ifdef WIDE
#include "core/wide.frag"
#define STORE(v) quantize8(v, vec2(0.0))
#else
#define TEXEL(tex, t, tsz) texture(tex, ((t) + 0.5) / (tsz)).rgb
#define STORE(v) (v)
#define LOAD_CHROMA(c) (c)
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

float luma(vec3 c) { return dot(c, vec3(0.2126, 0.7152, 0.0722)); }

vec3 rgb2ycbcr(vec3 c) {
    float y  = luma(c);
    float cb = (c.b - y) * 0.5389 + 0.5;
    float cr = (c.r - y) * 0.6350 + 0.5;
    return vec3(y, cb, cr);
}
vec3 ycbcr2rgb(vec3 ycc) {
    float y = ycc.x;
    float cb = ycc.y - 0.5;
    float cr = ycc.z - 0.5;
    float r = y + cr * 1.5748;
    float b = y + cb * 1.8556;
    float g = (y - 0.2126 * r - 0.0722 * b) / 0.7152;
    return vec3(r, g, b);
}

vec2 unpackChroma(vec3 t) {
    vec3 b = floor(t * 255.0 + 0.5);
    float loX = floor(b.z / 16.0);
    float loY = b.z - loX * 16.0;
    return vec2(b.x * 16.0 + loX, b.y * 16.0 + loY) / 4095.0;
}

// 层里下标为 idx 的纹素（下标先钳到有效范围）
vec3 fetchTexel(vec2 idx) {
    vec2 i = clamp(idx, uValidRect.xy, max(uValidRect.zw - 1.0, uValidRect.xy));
    vec2 tsz = max(uInRect.zw, vec2(1.0));
    vec2 t = clamp(i - uInRect.xy, vec2(0.0), tsz - vec2(1.0));
    return TEXEL(uImage, t, tsz);
}

// 低分辨率层里下标为 idx 的色度（下标钳到低分辨率层内）
vec2 fetchLow(vec2 idx) {
    vec2 i = clamp(idx, vec2(0.0), max(uLowSize - 1.0, vec2(0.0)));
    vec2 tsz = max(uChromaRect.zw, vec2(1.0));
    vec2 t = clamp(i - uChromaRect.xy, vec2(0.0), tsz - vec2(1.0));
    return LOAD_CHROMA(unpackChroma(texture(uChroma, (t + 0.5) / tsz).rgb));
}

// 低分辨率像素 cell（已钳到层内）那一块中心 2×2（f = 1 时就是它自己）的平均亮度：上采样的亮度引导
float guideLuma(vec2 cell, float f) {
    if (f < 1.5) return luma(fetchTexel(cell));
    vec2 c = cell * f + (f * 0.5 - 1.0);
    return 0.25 * (luma(fetchTexel(c)) + luma(fetchTexel(c + vec2(1.0, 0.0))) +
                   luma(fetchTexel(c + vec2(0.0, 1.0))) + luma(fetchTexel(c + vec2(1.0, 1.0))));
}

void main() {
    vec2 idx = floor(FlutterFragCoord().xy);
    vec3 centerRgb = fetchTexel(idx);
    vec3 centerYcc = rgb2ycbcr(centerRgb);

    if (uLuma < 0.001 && uColor < 0.001) {
        fragColor = vec4(STORE(centerRgb), 1.0);
        return;
    }

    // —— 明度：双边，空间核按 L0 定 ——
    float outY = centerYcc.x;
    if (uLuma > 0.001) {
        float accY = 0.0;
        float sumWY = 0.0;
        // 下标只用循环变量和常量组成（SkSL 的 ES2 规则不允许运行时下标）
        for (int j = 0; j < 9; j++) {
            if (float(j) > 2.0 * uLumaTaps) break;
            float wy = uLumaKernel[j / 4][j - (j / 4) * 4];
            for (int i = 0; i < 9; i++) {
                if (float(i) > 2.0 * uLumaTaps) break;
                float wx = uLumaKernel[i / 4][i - (i / 4) * 4];
                float y = luma(fetchTexel(idx + vec2(float(i), float(j)) - uLumaTaps));
                float dY = y - centerYcc.x;
                float w = wx * wy * exp(-dY * dY * uLumaInv2s2);
                accY += y * w;
                sumWY += w;
            }
        }
        if (sumWY > 0.0) outY = mix(centerYcc.x, accY / sumWY, uLuma);
    }

    // —— 颜色：低分辨率的结果按亮度 / 色度引导上采样 ——
    vec2 outC = centerYcc.yz;
    if (uColor > 0.001) {
        float f = max(uFactor, 1.0);
        vec2 u = (idx + 0.5) / f - 0.5;
        vec2 i0 = floor(u);
        vec2 fr = u - i0;
        vec2 hiCell = max(uLowSize - 1.0, vec2(0.0));
        float sy = max(uGuide.x, 1e-4);
        float sc = max(uGuide.y, 1e-4);
        vec2 acc = vec2(0.0);
        float sumW = 0.0;
        vec2 accB = vec2(0.0);
        for (int b = 0; b < 2; b++) {
            for (int a = 0; a < 2; a++) {
                vec2 o = vec2(float(a), float(b));
                vec2 cell = clamp(i0 + o, vec2(0.0), hiCell);
                float bil = (a == 0 ? 1.0 - fr.x : fr.x) * (b == 0 ? 1.0 - fr.y : fr.y);
                vec2 c = fetchLow(cell);
                float dY = centerYcc.x - guideLuma(cell, f);
                vec2 dC = centerYcc.yz - c;
                float w = bil * exp(-dY * dY / (2.0 * sy * sy)) * exp(-dot(dC, dC) / (2.0 * sc * sc));
                acc += c * w;
                sumW += w;
                accB += c * bil;
            }
        }
        vec2 filtered = sumW > 1e-6 ? acc / sumW : accB;
        outC = mix(centerYcc.yz, filtered, uColor);
    }

    vec3 outRgb = ycbcr2rgb(vec3(outY, outC));
    fragColor = vec4(quantize8Near(outRgb, centerRgb, idx), 1.0);
}
