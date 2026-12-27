// develop.frag —— 全局调色（§3.1.6 的 Develop 节点；输出空间 O，在 geometry_warp 之后、局部调整之前）
//
// 输入（全部按名字绑定，名字表在 named_uniforms.dart 的 shaderUniformNames；sampler 按声明顺序）
//   uImage       geometry_warp 的输出：sRGB 编码、预乘 alpha = 1，与画布同尺寸；uSize = 画布尺寸（像素）
//   uExposure    曝光（EV，−5..5），线性光里乘 2^EV
//   uTempScale   色温：(K − 5500) / 4500，钳到 [−1, 1]；uTint 色调（滑块 / 100）
//   uTone[32]、uToneInfo  影调曲线（对比度、高光、阴影、白色、黑色五个滑块在 Dart 侧合成的单调 1D
//                亮度曲线，ToneCurve；格式见 applyTone）
//   uSaturation、uVibrance：滑块 / 100，[−1, 1]
//   uHue* / uSat* / uLum*  HSL 8 段（红 橙 黄 绿 | 青 蓝 紫 品红），滑块 / 100
//   uLut / uLutB 3D LUT，HALD 条带布局（N 个 N×N 的块横排：宽 N²、高 N），存 sRGB 编码值；uLutSize = N，
//                uHasLut 开关，uLutIntensity 混合量（B 同理）。不用时绑 uImage 占位，开关为 0 时不读
//   uCurve       曲线表 256×5（8 位，curve_baker.dart）：第 0 行主曲线、1–3 行 R / G / B、4 行明度；
//                uHasCurve 开关
//   uGrain*      颗粒参数（见 applyGrain）；uGrainOriginX / Y、uGrainLodScale、uGrainRefHeight：
//                颗粒噪声场放在输出 L0 全局坐标上（§3.5.10）
//   uDither      量化的抖动：x, y = 这个矩形左上角在输出层（这一 LOD）里的像素下标；z = 开关；w = 盐（见 quantize8）
// 输出          (rgb, 1)，sRGB 编码，量化到 8 位（带抖动，见 quantize8Near：变化不到 1/8 级的通道原样输出输入）
//
// 坐标约定：像素 (i, j) 覆盖 [i, i+1)；FlutterFragCoord 是画布像素中心（S1），与 uImage 的纹素一一对应
// （uImage 按最近邻读）。画布是输出层的整层或其中一个矩形（tile），不缩放；颗粒的位置
// = 像素中心·2^k + 这个矩形左上角的 L0 位置（uGrainOriginX / Y），先把像素中心吸附到 floor(p) + 0.5
// （Impeller 上 FlutterFragCoord 差几个浮点末位，§3.5.22）：整数 + 0.5 乘 2 的幂再加整数都是精确的，
// 所以同一个像素在整层和在 tile 里得到同一个位置，颗粒逐位相同。
//
// 各步的颜色空间（顺序见 main）：
//   1 sRGB → 线性；2 白平衡、3 曝光：线性光；4 影调曲线：在感知亮度上查表，按比例作用于线性 RGB；
//   5 钳到 [0, 1] 后编码；6 曲线、7 HSL（三项都按 HSL 饱和度加权）、8 饱和度 / 自然饱和度（BT.709
//   亮度）、9 LUT、10 颗粒：sRGB 编码值。
//
// 保护：pow 的底数钳到 ≥ 0；uSize 下限 1；影调曲线的 Y 下限 1e-6；LUT 的 N 下限 2；HSL 的除法分母有下限；曲线的明度比
// 在 y ≤ 1e-4 时不做；颗粒的格子尺寸下限 0.5、uGrainLodScale / uGrainRefHeight 下限 1、Box-Muller 的
// u1 下限 1e-4；输出钳到 [0, 1] 再量化。

#include <flutter/runtime_effect.glsl>

precision highp float;

// ---- 基础调整 ----
uniform vec2  uSize;
uniform float uExposure;
uniform float uTempScale;
uniform float uTint;
uniform float uSaturation;
uniform float uVibrance;

// ---- 影调曲线（对比度、高光、阴影、白色、黑色，见 applyTone）----
uniform vec4  uTone[32];
uniform vec2  uToneInfo;

// ---- HSL 8 段 ----
// 顺序：红(R) 橙(O) 黄(Y) 绿(G) 青(C) 蓝(B) 紫(P) 品红(M)
uniform vec4  uHueROYG;
uniform vec4  uHueCBPM;
uniform vec4  uSatROYG;
uniform vec4  uSatCBPM;
uniform vec4  uLumROYG;
uniform vec4  uLumCBPM;

// ---- LUT A ----
uniform float uLutIntensity;
uniform float uLutSize;
uniform float uHasLut;
// ---- LUT B ----
uniform float uLutIntensityB;
uniform float uLutSizeB;
uniform float uHasLutB;

// ---- 曲线 ----
uniform float uHasCurve;         // >0.5 启用

// ---- 颗粒 ----
uniform float uGrainAmount;      // 强度 0-1
uniform float uGrainSize;        // 尺寸(相对) 0.1-10
uniform float uGrainShadowThr;   // 阴影阈值 0-1
uniform float uGrainHighlightThr;// 高光阈值 0-1
uniform float uGrainShadowStr;   // 阴影强度比
uniform float uGrainHighlightStr;// 高光强度比
uniform float uGrainShadowSize;  // 阴影尺寸比
uniform float uGrainHighlightSize;// 高光尺寸比
uniform float uGrainRedRatio;    // 红通道系数
uniform float uGrainBlueRatio;   // 蓝通道系数
uniform float uGrainCorrelation; // 通道相关性
uniform float uGrainColorPreserve;// 色彩保护

// ---- 颗粒的全局坐标：在输出 L0 全局坐标上生成噪声，与渲染分辨率、绘制区域的原点无关；
// LOD k 下取 L0 噪声场在 2^k 足迹内的平均（§3.5.10） ----
uniform float uGrainOriginX;     // 这次绘制区域左上角的 L0 x
uniform float uGrainOriginY;     // 这次绘制区域左上角的 L0 y
uniform float uGrainLodScale;    // 1 个渲染像素 = 几个 L0 像素（2^k）
uniform float uGrainRefHeight;   // 颗粒尺寸的参考高度（L0 像素）

// ---- 量化的抖动（见 quantize8）----
uniform vec4  uDither;

uniform sampler2D uImage;
uniform sampler2D uLut;          // LUT A
uniform sampler2D uLutB;         // LUT B
uniform sampler2D uCurve;

out vec4 fragColor;

#ifdef WIDE
#include "core/wide.frag"
#else
#define TOP 1.0
#define LINEAR_TOP 1.0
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

// ============================================================================
// 色彩空间
// ============================================================================
vec3 srgbToLinear(vec3 c) {
    bvec3 cutoff = lessThanEqual(c, vec3(0.04045));
    vec3 lo = c / 12.92;
    vec3 hi = pow(max((c + 0.055) / 1.055, vec3(0.0)), vec3(2.4));
    return mix(hi, lo, vec3(cutoff));
}
vec3 linearToSrgb(vec3 c) {
    c = clamp(c, 0.0, LINEAR_TOP);
    bvec3 cutoff = lessThanEqual(c, vec3(0.0031308));
    vec3 lo = c * 12.92;
    vec3 hi = 1.055 * pow(c, vec3(1.0 / 2.4)) - 0.055;
    return mix(hi, lo, vec3(cutoff));
}
float luma(vec3 c) { return dot(c, vec3(0.2126, 0.7152, 0.0722)); }

// ============================================================================
// HSL 转换
// ============================================================================
vec3 rgb2hsl(vec3 c) {
    float maxC = max(max(c.r, c.g), c.b);
    float minC = min(min(c.r, c.g), c.b);
    float d = maxC - minC;
    float l = (maxC + minC) * 0.5;
    float h = 0.0, s = 0.0;
    if (d > 1e-5) {
        s = (l < 0.5) ? d / (maxC + minC) : d / max(2.0 - maxC - minC, 1e-5);
        if (maxC == c.r)      h = (c.g - c.b) / d + (c.g < c.b ? 6.0 : 0.0);
        else if (maxC == c.g) h = (c.b - c.r) / d + 2.0;
        else                  h = (c.r - c.g) / d + 4.0;
        h /= 6.0;
    }
    return vec3(h, s, l);
}

float h2c(float p, float q, float t) {
    if (t < 0.0) t += 1.0;
    if (t > 1.0) t -= 1.0;
    if (t < 1.0/6.0) return p + (q - p) * 6.0 * t;
    if (t < 0.5)     return q;
    if (t < 2.0/3.0) return p + (q - p) * (2.0/3.0 - t) * 6.0;
    return p;
}

vec3 hsl2rgb(vec3 hsl) {
    if (hsl.y < 1e-5) return vec3(hsl.z);
    float q = hsl.z < 0.5 ? hsl.z * (1.0 + hsl.y) : hsl.z + hsl.y - hsl.z * hsl.y;
    float p = 2.0 * hsl.z - q;
    return vec3(h2c(p, q, hsl.x + 1.0/3.0),
                h2c(p, q, hsl.x),
                h2c(p, q, hsl.x - 1.0/3.0));
}

// ============================================================================
// HSL 8 段应用
// ============================================================================
// 红 橙 黄 绿 青 蓝 紫 品红
const float HC0 = 0.0;     // R   0°
const float HC1 = 0.0833;  // O   30°
const float HC2 = 0.1667;  // Y   60°
const float HC3 = 0.3333;  // G   120°
const float HC4 = 0.5;     // C   180°
const float HC5 = 0.6667;  // B   240°
const float HC6 = 0.792;   // P   285°
const float HC7 = 0.903;   // M   325°

// 按索引(0..7)从两个 vec4 取分量:0-3=ROYG, 4-7=CBPM
float pickBand(vec4 a, vec4 b, int i) {
    if (i == 0) return a.x;
    if (i == 1) return a.y;
    if (i == 2) return a.z;
    if (i == 3) return a.w;
    if (i == 4) return b.x;
    if (i == 5) return b.y;
    if (i == 6) return b.z;
    return b.w;
}

vec3 applyHsl8(vec3 rgb) {
    vec3 hsl = rgb2hsl(rgb);
    float h = hsl.x;

    int iA; int iB; float t;
    if      (h < HC1) { iA = 0; iB = 1; t = (h - HC0) / (HC1 - HC0); }
    else if (h < HC2) { iA = 1; iB = 2; t = (h - HC1) / (HC2 - HC1); }
    else if (h < HC3) { iA = 2; iB = 3; t = (h - HC2) / (HC3 - HC2); }
    else if (h < HC4) { iA = 3; iB = 4; t = (h - HC3) / (HC4 - HC3); }
    else if (h < HC5) { iA = 4; iB = 5; t = (h - HC4) / (HC5 - HC4); }
    else if (h < HC6) { iA = 5; iB = 6; t = (h - HC5) / (HC6 - HC5); }
    else if (h < HC7) { iA = 6; iB = 7; t = (h - HC6) / (HC7 - HC6); }
    else              { iA = 7; iB = 0; t = (h - HC7) / (1.0  - HC7); }

    // 相邻两段权重 (1-t)、t；三项都乘以饱和度权重 satW：灰色（s = 0）的色相没有意义（rgb2hsl 返回 0，
    // 落在红–橙段），低饱和像素的色相是噪声。s ≤ 0.02 时不调整，s ≥ 0.20 时全量。
    // 再乘一个按彩度（最大通道减最小通道）的权重：s 在接近白、接近黑时会冲到 1，差一两级就拿到全部调整，
    // 浅色天空会出斑、暗部会冒彩点。彩度不小于 0.12（约 31 级）的像素这一项是 1，结果不变
    float chroma = max(max(rgb.r, rgb.g), rgb.b) - min(min(rgb.r, rgb.g), rgb.b);
    float satW = smoothstep(0.02, 0.20, hsl.y) * smoothstep(0.0, 0.12, chroma);
    float hAdj = satW * mix(pickBand(uHueROYG, uHueCBPM, iA),
                            pickBand(uHueROYG, uHueCBPM, iB), t);
    float sAdj = satW * mix(pickBand(uSatROYG, uSatCBPM, iA),
                            pickBand(uSatROYG, uSatCBPM, iB), t);
    float lAdj = satW * mix(pickBand(uLumROYG, uLumCBPM, iA),
                            pickBand(uLumROYG, uLumCBPM, iB), t);

    hsl.x = mod(hsl.x + hAdj * 0.083, 1.0);          // 色相 ±~30°
    hsl.y = clamp(hsl.y * (1.0 + sAdj), 0.0, 1.0);   // 饱和度
    hsl.z = clamp(hsl.z + lAdj * 0.3,  0.0, 1.0);    // 明度

    return hsl2rgb(hsl);
}

// ============================================================================
// 基础调整算子
// ============================================================================
vec3 applyWB(vec3 c, float t, float tint) {
    return c * vec3(1.0 + t * 0.4, 1.0 - tint * 0.2, 1.0 - t * 0.4);
}
vec3 applyExposure(vec3 c, float ev) { return c * pow(2.0, ev); }
vec3 applySaturation(vec3 c, float s) { return mix(vec3(luma(c)), c, 1.0 + s); }
vec3 applyVibrance(vec3 c, float v) {
    float maxC = max(max(c.r, c.g), c.b);
    float minC = min(min(c.r, c.g), c.b);
    float chroma = maxC - minC;
    float skin = clamp((c.r - max(c.g, c.b)) * 2.0, 0.0, 1.0);
    float amount = v * (1.0 - chroma) * (1.0 - skin * 0.5);
    return mix(vec3(luma(c)), c, 1.0 + amount);
}

// ============================================================================
// ---- 影调曲线：develop.frag 与 local_apply.frag 逐字相同（architecture test 核对），
// Dart 侧是 lib/render/tone_curve.dart 的 ToneCurve ----
// 表：uTone 的 128 个点是 F(vᵢ)，vᵢ 在 [0, 1.5] 上按 u = ln(1 + v/0.1) 等距（暗部密），v 是感知亮度（sRGB 编码函数作用在线性 BT.709 亮度上，
// 亮度 > 1 时按同一个幂函数延伸）；F 单调递增、F(0) = 0。v > 1.5 时 F 是直线，斜率 uToneInfo.y。
// uToneInfo.x > 0.5 时启用（五个滑块全为 0 时整段跳过）。
// 作用方式：rgb *= P⁻¹(F(P(Y))) / Y（线性光里按比例缩放，保色相）。
// 保护：Y 下限 1e-6（F(0) = 0 且表在 0 附近是直线，比值有限）；pow 的底数钳到 ≥ 0。
// 表的索引不能是运行时的值（SkSL 只允许常量 / 循环下标），所以用帽子权重把 128 个点各乘一遍：
// 分段线性插值，结果与 ToneCurve.lookup 相同。
const int TONE_VEC4 = 32;
#ifdef WIDE
const float TONE_VMAX = TOP;
#else
const float TONE_VMAX = 1.5;
#endif
const float TONE_KNEE = 0.1;

float toneEncode(float y) {
    return y <= 0.0031308 ? 12.92 * y : 1.055 * pow(max(y, 0.0), 1.0 / 2.4) - 0.055;
}

float toneDecode(float v) {
    return v <= 0.04045 ? v / 12.92 : pow(max((v + 0.055) / 1.055, 0.0), 2.4);
}

float toneLookup(float v) {
    float x = log(1.0 + clamp(v, 0.0, TONE_VMAX) / TONE_KNEE) / log(1.0 + TONE_VMAX / TONE_KNEE)
        * (float(TONE_VEC4 * 4) - 1.0);
    float acc = 0.0;
    for (int i = 0; i < TONE_VEC4; i++) {
        float k = float(i * 4);
        vec4 w = max(vec4(0.0), vec4(1.0) - abs(vec4(x) - vec4(k, k + 1.0, k + 2.0, k + 3.0)));
        acc += dot(w, uTone[i]);
    }
    return acc + max(v - TONE_VMAX, 0.0) * uToneInfo.y;
}

vec3 applyTone(vec3 lin) {
    if (uToneInfo.x < 0.5) return lin;
    float y = max(dot(lin, vec3(0.2126, 0.7152, 0.0722)), 1e-6);
    float y2 = toneDecode(toneLookup(toneEncode(y)));
    return lin * (y2 / y);
}
// ---- 影调曲线（结束） ----

// ============================================================================
// 3D LUT (HALD-strip 布局：N×N tile 横向排列，宽 N², 高 N)
// 用 NEAREST 行为（手工对齐到 texel 中心）+ 手动 trilinear 插值
// ============================================================================
vec3 sampleLutCell(float r, float g, float b, float N) {
    vec2 cellPos = vec2(b * N + r, g);
    vec2 texSize = vec2(N * N, N);
    return texture(uLut, (cellPos + 0.5) / texSize).rgb;
}

vec3 sampleLut3D(vec3 c, float N) {
    N = max(N, 2.0);
    c = clamp(c, 0.0, 1.0);
    vec3 idx = c * (N - 1.0);
    vec3 i0 = floor(idx);
    vec3 i1 = min(i0 + 1.0, vec3(N - 1.0));
    vec3 f  = idx - i0;

    vec3 c000 = sampleLutCell(i0.r, i0.g, i0.b, N);
    vec3 c100 = sampleLutCell(i1.r, i0.g, i0.b, N);
    vec3 c010 = sampleLutCell(i0.r, i1.g, i0.b, N);
    vec3 c110 = sampleLutCell(i1.r, i1.g, i0.b, N);
    vec3 c001 = sampleLutCell(i0.r, i0.g, i1.b, N);
    vec3 c101 = sampleLutCell(i1.r, i0.g, i1.b, N);
    vec3 c011 = sampleLutCell(i0.r, i1.g, i1.b, N);
    vec3 c111 = sampleLutCell(i1.r, i1.g, i1.b, N);

    vec3 c00 = mix(c000, c100, f.r);
    vec3 c10 = mix(c010, c110, f.r);
    vec3 c01 = mix(c001, c101, f.r);
    vec3 c11 = mix(c011, c111, f.r);
    vec3 c0  = mix(c00, c10, f.g);
    vec3 c1  = mix(c01, c11, f.g);
    return mix(c0, c1, f.b);
}

vec3 sampleLutCellB(float r, float g, float b, float N) {
    vec2 cellPos = vec2(b * N + r, g);
    vec2 texSize = vec2(N * N, N);
    return texture(uLutB, (cellPos + 0.5) / texSize).rgb;
}

vec3 sampleLut3DB(vec3 c, float N) {
    N = max(N, 2.0);
    c = clamp(c, 0.0, 1.0);
    vec3 idx = c * (N - 1.0);
    vec3 i0 = floor(idx);
    vec3 i1 = min(i0 + 1.0, vec3(N - 1.0));
    vec3 f  = idx - i0;
    vec3 c000 = sampleLutCellB(i0.r, i0.g, i0.b, N);
    vec3 c100 = sampleLutCellB(i1.r, i0.g, i0.b, N);
    vec3 c010 = sampleLutCellB(i0.r, i1.g, i0.b, N);
    vec3 c110 = sampleLutCellB(i1.r, i1.g, i0.b, N);
    vec3 c001 = sampleLutCellB(i0.r, i0.g, i1.b, N);
    vec3 c101 = sampleLutCellB(i1.r, i0.g, i1.b, N);
    vec3 c011 = sampleLutCellB(i0.r, i1.g, i1.b, N);
    vec3 c111 = sampleLutCellB(i1.r, i1.g, i1.b, N);
    vec3 c00 = mix(c000, c100, f.r);
    vec3 c10 = mix(c010, c110, f.r);
    vec3 c01 = mix(c001, c101, f.r);
    vec3 c11 = mix(c011, c111, f.r);
    vec3 c0  = mix(c00, c10, f.g);
    vec3 c1  = mix(c01, c11, f.g);
    return mix(c0, c1, f.b);
}

// 曲线 LUT，输入亮度 v∈[0,1] → 输出
float sampleCurveRow(float v, float row) {
    return texture(uCurve, vec2(clamp(v, 0.0, 1.0), (row + 0.5) / 5.0)).r;
}
vec3 applyCurve(vec3 c) {
    // 1 R/G/B 各曲线
    float r = sampleCurveRow(c.r, 1.0);
    float g = sampleCurveRow(c.g, 2.0);
    float b = sampleCurveRow(c.b, 3.0);
    // 2 主曲线
    vec3 rgb = vec3(
        sampleCurveRow(r, 0.0),
        sampleCurveRow(g, 0.0),
        sampleCurveRow(b, 0.0)
    );
    // 3 明度曲线
    float y = luma(rgb);
    if (y > 1e-4) {
        float y2 = sampleCurveRow(y, 4.0);
        rgb *= (y2 / y);
    }
    return clamp(rgb, 0.0, 1.0);
}

// ============================================================================
// Grain 颗粒噪声
// Box-Muller 高斯 + 影调分区 + 通道差异 + 色彩保护
// ============================================================================
// Lut2Photo 多重哈希随机数
float grainRandom(vec2 co, float seed) {
    vec2 p = co + seed;
    float h1 = fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453123);
    float h2 = fract(sin(dot(p, vec2(269.5, 183.3))) * 43758.5453123);
    return fract(h1 + h2);
}
// Box-Muller 高斯（均值 0，标准差 1）
float grainGauss(vec2 uv, float seed) {
    float u1 = max(grainRandom(uv, seed), 0.0001);
    float u2 = grainRandom(uv, seed + 0.5);
    return sqrt(-2.0 * log(u1)) * cos(6.28318 * u2);
}
// 空间高斯值噪声
float grainNoise(vec2 p, float seed) {
    vec2 i = floor(p);
    vec2 f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    float a = grainGauss(i,                  seed);
    float b = grainGauss(i + vec2(1.0, 0.0), seed);
    float c = grainGauss(i + vec2(0.0, 1.0), seed);
    float d = grainGauss(i + vec2(1.0, 1.0), seed);
    return mix(mix(a, b, f.x), mix(c, d, f.x), f.y);
}
// 影调过渡（阴影比 → 中间调 1.0 → 高光比，过渡宽度 0.04）
float grainToneRatio(float l, float thrLo, float thrHi, float lo, float hi) {
    const float tw = 0.04;
    if (l < thrLo - tw) return lo;
    if (l < thrLo + tw) return mix(lo, 1.0, smoothstep(0.0, 1.0, (l - thrLo + tw) / (2.0 * tw)));
    if (l < thrHi - tw) return 1.0;
    if (l < thrHi + tw) return mix(1.0, hi, smoothstep(0.0, 1.0, (l - thrHi + tw) / (2.0 * tw)));
    return hi;
}

// 一个点上的三通道颗粒噪声（p 以格子为单位）
vec3 grainAt(vec2 p) {
    const float SEED = 73.0;    // 固定种子
    // 基础噪声 + 三通道（按相关性混合独立噪声，绿为基准 1.0）
    float base = grainNoise(p, SEED);
    float rN = mix(grainNoise(p, SEED + 0.1), base, uGrainCorrelation) * uGrainRedRatio;
    float gN = mix(grainNoise(p, SEED + 0.2), base, uGrainCorrelation);
    float bN = mix(grainNoise(p, SEED + 0.3), base, uGrainCorrelation) * uGrainBlueRatio;
    return vec3(rN, gN, bN);
}

// fragCoord：渲染像素中心。噪声场定义在 L0 全局坐标上：pos = fragCoord·2^k + 原点
// 颜色空间：噪声加在 sRGB 编码的显示值上（与改动前相同）；格子尺寸下限 0.5 L0 像素，uGrainLodScale、
// uGrainRefHeight 下限 1
vec3 applyGrain(vec3 c, vec2 fragCoord) {
    if (uGrainAmount < 0.001) return c;
    const float REF  = 1000.0;  // 参考高度（分辨率无关）
    const float CELL = 1.6;     // grainSize=1 的格子像素：小=细脆 大=粗
    const float AMP  = 0.15;    // 主幅度：颗粒整体强弱

    // Rec.601 亮度
    float l = dot(c, vec3(0.299, 0.587, 0.114));
    float strRatio  = grainToneRatio(l, uGrainShadowThr, uGrainHighlightThr,
                                     uGrainShadowStr,  uGrainHighlightStr);
    float sizeRatio = grainToneRatio(l, uGrainShadowThr, uGrainHighlightThr,
                                     uGrainShadowSize, uGrainHighlightSize);

    // 格子大小（L0 像素）随参考高度缩放
    float cellPx = max(uGrainSize * sizeRatio * CELL * (max(uGrainRefHeight, 1.0) / REF), 0.5);
    float s = max(uGrainLodScale, 1.0);
    vec2 center = fragCoord * s + vec2(uGrainOriginX, uGrainOriginY);

    vec3 noise;
    if (s <= 1.0) {
        noise = grainAt(center / cellPx);
    } else {
        // LOD k：在 2^k × 2^k 的 L0 足迹里取 n×n 个点的平均（n ≤ 4），近似 L0 噪声场的盒式平均。
        // 点距大于格子时这些点近似独立，平均值的标准差只降到 1/n，而真正的盒式平均降到
        // ≈ 1.346·cell/2^k（光滑插值的值噪声），所以再乘一个修正系数
        int n = int(min(s, 4.0) + 0.5);
        // 点的间距 1 / n：n 只可能是 2、3、4（s 是 2 的幂时是 2 或 4），直接写出来，不在这里除——
        // 两个操作数都只来自 uniform 的除法不放在 shader 里（GPU 的除法不是精确舍入的，见 lib/render/float32.dart）
        float tapStep = n == 2 ? 0.5 : (n == 3 ? 1.0 / 3.0 : 0.25);
        vec3 sum = vec3(0.0);
        for (int a = 0; a < 4; a++) {
            if (a >= n) break;
            for (int b = 0; b < 4; b++) {
                if (b >= n) break;
                vec2 off = (vec2(float(a), float(b)) + 0.5) * tapStep - 0.5;
                sum += grainAt((center + off * s) / cellPx);
            }
        }
        float fn = float(n);
        noise = sum / (fn * fn) * min(1.0, 1.346 * cellPx * fn / s);
    }

    // 饱和度往下调时，颗粒的彩色部分跟着减，亮度部分不变：−100 时三个通道加同一个数，黑白照片的
    // R = G = B 不被破坏。不小于 0 时不走这一步，结果一位不变
    if (uSaturation < 0.0) noise = mix(vec3(luma(noise)), noise, 1.0 + uSaturation);

    // 强度 = amount × 影调强度比 × AMP × 色彩保护
    float amp = uGrainAmount * strRatio * AMP * uGrainColorPreserve;
    return clamp(c + noise * amp, 0.0, TOP);
}

// ============================================================================
// Main
// ============================================================================
void main() {
#ifdef WIDE
    vec3 src = TEXEL(uImage, floor(FlutterFragCoord().xy), max(uSize, vec2(1.0)));
#else
    vec2 uv = FlutterFragCoord().xy / max(uSize, vec2(1.0));
    vec3 src = texture(uImage, uv).rgb;
#endif

    vec3 c = srgbToLinear(src);
    c = applyWB(c, uTempScale, uTint);
    c = applyExposure(c, uExposure);
    c = applyTone(c);

    vec3 disp = linearToSrgb(c);
#ifdef WIDE
    // 曲线、HSL、饱和度、LUT 都定义在 [0, 1] 上：比白亮的先按最亮的通道缩进来，算完再乘回去
    float over = max(max(max(disp.r, disp.g), disp.b), 1.0);
    disp /= over;
#endif
    if (uHasCurve > 0.5) {
        disp = applyCurve(disp);
    }
    disp = applyHsl8(disp);
    disp = applySaturation(disp, uSaturation);
    disp = applyVibrance(disp, uVibrance);

    // ---- LUT 在 display-referred sRGB 上应用 ----
    if (uHasLut > 0.5 && uLutIntensity > 0.001) {
        vec3 graded = sampleLut3D(disp, uLutSize);
        disp = mix(disp, graded, uLutIntensity);
    }
    if (uHasLutB > 0.5 && uLutIntensityB > 0.001) {
        vec3 gradedB = sampleLut3DB(disp, uLutSizeB);
        disp = mix(disp, gradedB, uLutIntensityB);
    }

#ifdef WIDE
    disp *= over;
#endif

    // 颗粒
    vec2 idx = floor(FlutterFragCoord().xy);
    disp = applyGrain(disp, idx + 0.5);

    // 彩色变成灰的像素三个通道一起量化：按通道看「变了没有」，碰巧和原来一样的那个通道留了原值，就不是灰的了。
    // 参照给 −1：离哪个值都远，没有通道会留原值
    bool turnedGray = disp.r == disp.g && disp.g == disp.b && (src.r != src.g || src.g != src.b);
    fragColor = vec4(quantize8Near(disp, turnedGray ? vec3(-1.0) : src, idx), 1.0);
}
