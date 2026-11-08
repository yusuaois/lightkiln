// local_apply.frag —— 一个局部调整的参数效果（§3.1.6 LocalApply，由 develop_mask.frag 改写）
//
// out = mix(in, adjust(in), c)。蒙版已经由 mask_compose.frag 组合好（含 amount、invert），
// 这里不再有 uMaskType 分支和 1×1 占位纹理。
//
// 输入
//   uInput     上一个节点的图（sRGB 编码，预乘 alpha = 1）
//   uCoverage  这个局部调整的覆盖率（预乘白色，读 .a），与 uInput 同尺寸
//   uSize      画布尺寸
//   uExposure … uVibrance  局部参数（按名字绑定，名字来自 lib/core/registry/local_params.dart 的
//              LocalParamDef.uniformName；新增参数 = 在那里加一项 + 在这里加同名 uniform）
// 输出      (rgb, 1)
//
// 颜色空间：调整在**线性**光里做（sRGB → 线性 → 调整 → 钳到 [0, 1] → sRGB），最后在 **sRGB 编码值**
// 上按覆盖率混合。算法与 v1 的 develop_mask.frag 的 applyLocalParams 逐行相同（迁移后观感不变）。
// 坐标约定：画布像素中心 = FlutterFragCoord（S1），与两个输入的纹素一一对应。
// 保护：pow 的底数先钳到 ≥ 0；饱和度的分母 + 1e-4；覆盖率钳到 [0, 1]；输出钳到 [0, 1]。

#include <flutter/runtime_effect.glsl>

precision highp float;

uniform vec2 uSize;
uniform float uExposure;
uniform float uContrast;
uniform float uHighlights;
uniform float uShadows;
uniform float uWhites;
uniform float uBlacks;
uniform float uTemperatureShift;
uniform float uTint;
uniform float uSaturation;
uniform float uVibrance;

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

// 与 develop_mask.frag 的 applyLocalParams 相同（线性光）
vec3 applyLocalParams(vec3 lin) {
    lin *= pow(2.0, uExposure);

    float tx = uTemperatureShift * 0.0001;
    lin.r *= 1.0 + tx;
    lin.b *= 1.0 - tx;
    lin.g *= 1.0 + uTint * 0.005;

    float lum = dot(lin, vec3(0.2126, 0.7152, 0.0722));
    float hi = smoothstep(0.5, 1.0, lum) * (uHighlights / 100.0);
    float sh = (1.0 - smoothstep(0.0, 0.5, lum)) * (uShadows / 100.0);
    float wh = smoothstep(0.85, 1.0, lum) * (uWhites / 100.0);
    float bl = (1.0 - smoothstep(0.0, 0.15, lum)) * (uBlacks / 100.0);
    lin *= 1.0 + (hi + sh + wh + bl) * 0.4;

    lin = (lin - 0.5) * (1.0 + uContrast / 100.0) + 0.5;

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
