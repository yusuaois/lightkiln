// local_apply.frag —— 一个局部调整的参数效果（§3.1.6 LocalApply，由 develop_mask.frag 改写）
//
// out = mix(in, adjust(in), c)。蒙版已经由 mask_compose.frag 组合好（含 amount、invert），
// 这里不再有 uMaskType 分支和 1×1 占位纹理。
//
// 输入
//   uInput     上一个节点的图（sRGB 编码，预乘 alpha = 1）
//   uCoverage  这个局部调整的覆盖率（预乘白色，读 .a），与 uInput 同尺寸
//   uSize      画布尺寸
//   uExposure、uTemperatureShift、uTint、uSaturation、uVibrance  局部参数（按名字绑定，名字来自
//              lib/core/registry/local_params.dart 的 LocalParamDef.uniformName；新增参数 = 在那里加一项 +
//              在这里加同名 uniform）
//   uTone[32]、uToneInfo  这个局部调整的影调曲线：对比度、高光、阴影、白色、黑色五个局部参数在 Dart 侧
//              合成（ToneCurve，与全局 develop.frag 同一个函数），格式见 applyTone
// 输出      (rgb, 1)
//
// 颜色空间：调整在**线性**光里做（sRGB → 线性 → 调整 → 钳到 [0, 1] → sRGB），影调曲线在感知亮度上查表、
// 按比例作用于线性 RGB；最后在 **sRGB 编码值**上按覆盖率混合。曝光、白平衡、饱和度、自然饱和度与 v1 的
// develop_mask.frag 相同；影调五项从 shader 审计 E2 / E3 起改用与全局相同的单调曲线。
// 坐标约定：画布像素中心 = FlutterFragCoord（S1），与两个输入的纹素一一对应。
// 保护：pow 的底数先钳到 ≥ 0；影调曲线的 Y 下限 1e-6；饱和度的分母 + 1e-4；覆盖率钳到 [0, 1]；输出钳到 [0, 1]。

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

uniform sampler2D uInput;
uniform sampler2D uCoverage;

out vec4 fragColor;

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
const float TONE_VMAX = 1.5;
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
    lin = mix(gray, lin, 1.0 + uSaturation / 100.0);

    float maxC = max(lin.r, max(lin.g, lin.b));
    float minC = min(lin.r, min(lin.g, lin.b));
    float satNow = (maxC - minC) / (maxC + 1e-4);
    float vibAmt = (1.0 - satNow) * (uVibrance / 100.0);
    lin = mix(gray, lin, 1.0 + vibAmt);

    return lin;
}

void main() {
    vec2 uv = FlutterFragCoord().xy / max(uSize, vec2(1.0));
    vec3 src = texture(uInput, uv).rgb;
    float c = clamp(texture(uCoverage, uv).a, 0.0, 1.0);
    if (c <= 0.0) {
        fragColor = vec4(src, 1.0);
        return;
    }
    vec3 adjusted = linearToSrgb(clamp(applyLocalParams(srgbToLinear(src)), 0.0, 1.0));
    fragColor = vec4(clamp(mix(src, adjusted, c), 0.0, 1.0), 1.0);
}
