// local_apply.frag —— 一个局部调整的参数效果（§3.1.6 LocalApply，由 develop_mask.frag 改写）
//
// out = mix(in, adjust(in), c)，c = 这个局部调整的蒙版：它的组件在这里**当场折叠**（foldMask，与 mask_compose.frag
// 逐字相同的一段，architecture test 核对；折叠的定义、uMask / uCompOp / uCompA / uCompB / uOutput 的格式见那个文件），
// 含 amount、invert。没有「组合好的蒙版」这张中间图：线性 / 径向渐变按位置求值，明亮度范围读调色之后的图，
// 画笔 / 栅格组件读各自 warp 到输出空间的覆盖率（阶段 6 子步骤 i，shader 审计 P2）。一个局部调整因此是一个 pass；
// 组件超过一个 pass 的容量（8 个、其中 3 个带纹理）时，前面几组先由 mask_compose.frag 折叠成一张中间结果，
// 当作第一个带纹理的组件进来。
//
// 输入
//   uInput     上一个节点的图（sRGB 编码，预乘 alpha = 1）
//   uCov0..2   带纹理的组件的覆盖率（预乘白色，读 .a），与 uInput 同尺寸；FilterQuality.none。不用的绑任意图
//   uDeveloped 调色之后的图（Tap.developed）：sRGB 编码，预乘 alpha = 1（不透明），与 uInput 同尺寸；
//              FilterQuality.none。明亮度范围、颜色范围组件读它（见下「颜色空间」）。没有这两种组件时绑任意图（不读）
//   uMask、uCompOp[8]、uCompA[8]、uCompB[8]、uColorX[8]、uColorU[8]、uColorV[8]、uColorR[8]、uOutput
//              蒙版的折叠（见 mask_compose.frag）
//   uDither    量化的抖动：x, y = 这个矩形左上角在输出层（这一 LOD）里的像素下标；z = 开关；w = 盐（每个局部调整
//              不同，见 quantize8）
//   uSize      画布尺寸
//   uExposure、uTemperatureShift、uTint、uSaturation、uVibrance  局部参数（按名字绑定，名字来自
//              lib/core/registry/local_params.dart 的 LocalParamDef.uniformName；新增参数 = 在那里加一项 +
//              在这里加同名 uniform）。uSaturation、uVibrance 是滑块 ÷ 100（−1..1）：商由 Dart 算好
//              （LocalParamDef.uniformDivisor，f32DivByConst），只依赖 uniform 的除法不在这里做——GPU 的除法
//              不是精确舍入的
//   uTone[32]、uToneInfo  这个局部调整的影调曲线：对比度、高光、阴影、白色、黑色五个局部参数在 Dart 侧
//              合成（ToneCurve，与全局 develop.frag 同一个函数），格式见 applyTone
// 输出      (rgb, 1)
//
// 颜色空间：调整在**线性**光里做（sRGB → 线性 → 调整 → 钳到 [0, 1] → sRGB），影调曲线在感知亮度上查表、
// 按比例作用于线性 RGB；最后在 **sRGB 编码值**上按覆盖率混合。曝光、白平衡、饱和度、自然饱和度与 v1 的
// develop_mask.frag 相同；影调五项从 shader 审计 E2 / E3 起改用与全局相同的单调曲线。
// 明亮度范围（rangeMask）的亮度是 uDeveloped 的 **sRGB 编码值**的加权和（Rec. 709 的系数直接乘编码值，
// 不转线性光）：预设的分界（0.25 / 0.5 / 0.75）、自定义范围的 lo / hi / 羽化都是编码值上的数，与界面上的
// 明亮度范围滑块同一个刻度。颜色范围比的也是 uDeveloped 的 sRGB 编码值（见 colorFeature）。
// 坐标约定：画布像素中心 = FlutterFragCoord（S1），与各个输入的纹素一一对应（都按最近邻读）。画布是输出层的整层
// 或其中一个矩形（tile），不缩放；解析蒙版用的 L0 位置 p = 像素中心·2^k + 原点，像素中心先吸附到 floor(p) + 0.5
// （Impeller 上 FlutterFragCoord 差几个浮点末位，§3.5.22），同一个像素在整层和在 tile 里得到同一个 p。
// 保护：pow 的底数先钳到 ≥ 0；影调曲线的 Y 下限 1e-6；饱和度的分母 + 1e-4；覆盖率钳到 [0, 1]；输出钳到 [0, 1]；
// 蒙版折叠的保护见 mask_compose.frag；输出量化到 8 位（带抖动，见 quantize8Near），覆盖率为 0 的像素原样输出输入。

#include <flutter/runtime_effect.glsl>

precision highp float;

uniform vec2 uSize;
uniform float uExposure;
uniform float uTemperatureShift;
uniform float uTint;
uniform float uSaturation;
uniform float uVibrance;
uniform vec4 uTone[32];
uniform vec2 uToneInfo;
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
uniform sampler2D uCov0;
uniform sampler2D uCov1;
uniform sampler2D uCov2;
uniform sampler2D uDeveloped;

out vec4 fragColor;

#ifdef WIDE
#include "wide.frag"
#define STORE(v) quantize8(v, vec2(0.0))
#else
#define LINEAR_TOP 1.0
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

vec3 srgbToLinear(vec3 c) {
    return mix(c / 12.92,
               pow(max((c + 0.055) / 1.055, vec3(0.0)), vec3(2.4)),
               step(0.04045, c));
}

vec3 linearToSrgb(vec3 c) {
    return mix(c * 12.92,
               1.055 * pow(max(c, vec3(0.0)), vec3(1.0 / 2.4)) - 0.055,
               step(0.0031308, c));
}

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

// 线性光：曝光 → 白平衡 → 影调曲线 → 饱和度 → 自然饱和度
vec3 applyLocalParams(vec3 lin) {
    lin *= pow(2.0, uExposure);

    float tx = uTemperatureShift * 0.0001;
    lin.r *= 1.0 + tx;
    lin.b *= 1.0 - tx;
    lin.g *= 1.0 + uTint * 0.005;

    lin = applyTone(lin);

    float lum2 = dot(lin, vec3(0.2126, 0.7152, 0.0722));
    vec3 gray = vec3(lum2);
    lin = mix(gray, lin, 1.0 + uSaturation);

    float maxC = max(lin.r, max(lin.g, lin.b));
    float minC = min(lin.r, min(lin.g, lin.b));
    float satNow = (maxC - minC) / (maxC + 1e-4);
    float vibAmt = (1.0 - satNow) * uVibrance;
    lin = mix(gray, lin, 1.0 + vibAmt);

    return lin;
}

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
    vec3 adjusted = linearToSrgb(clamp(applyLocalParams(srgbToLinear(src)), 0.0, LINEAR_TOP));
    // 量化到 8 位（带抖动；变化不到 1/8 级的通道原样输出输入）。fc − 0.5 = 画布里的像素下标
    fragColor = vec4(quantize8Near(mix(src, adjusted, c), src, fc - 0.5), 1.0);
}
