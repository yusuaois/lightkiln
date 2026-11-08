// range_mask.frag —— 明亮度范围组件（§3.1.6 RangeMask，读 Tap.developed）
//
// 输入
//   uImage   developed 截断点的图（sRGB 编码，预乘 alpha = 1）
//   uRange   x = 曲线（0 shadows / 1 midtones / 2 highlights / 3 自定义）；
//            自定义时 y = lo，z = hi，w = feather
//   uSize    画布尺寸（= uImage 尺寸）
// 输出      预乘白色 (c, c, c, c)
//
// 曲线与 v1 `dodge_burn.frag` 的范围蒙版逐项相同（迁移来的减淡 / 加深按它求交）：
//   shadows    1 − smoothstep(0, 0.75, lum)
//   midtones   smoothstep(0, 0.5, lum) · (1 − smoothstep(0.5, 1, lum))
//   highlights smoothstep(0.25, 1, lum)
//   自定义     smoothstep(lo − feather, lo, lum) · (1 − smoothstep(hi, hi + feather, lum))
//
// 坐标约定：画布像素中心 = FlutterFragCoord（S1），与 uImage 的纹素一一对应。
// 颜色空间：lum = **sRGB 编码值**的 BT.709 加权和（与 v1 相同，不先转线性）。
// 保护：feather → 0 时自定义曲线是硬边（不调用两端相等的 smoothstep）；结果钳到 [0, 1]。

#include <flutter/runtime_effect.glsl>

precision highp float;

uniform vec4 uRange;
uniform vec2 uSize;

uniform sampler2D uImage;

out vec4 fragColor;

float edgeUp(float lo, float hi, float x) {
    return hi - lo < 1e-6 ? step(hi, x) : smoothstep(lo, hi, x);
}

void main() {
    vec2 uv = FlutterFragCoord().xy / max(uSize, vec2(1.0));
    vec3 rgb = clamp(texture(uImage, uv).rgb, 0.0, 1.0);
    float lum = dot(rgb, vec3(0.2126, 0.7152, 0.0722));
    float c;
    if (uRange.x < 0.5) {
        c = 1.0 - smoothstep(0.0, 0.75, lum);
    } else if (uRange.x < 1.5) {
        c = smoothstep(0.0, 0.5, lum) * (1.0 - smoothstep(0.5, 1.0, lum));
    } else if (uRange.x < 2.5) {
        c = smoothstep(0.25, 1.0, lum);
    } else {
        float f = max(uRange.w, 0.0);
        c = edgeUp(uRange.y - f, uRange.y, lum) * (1.0 - edgeUp(uRange.z, uRange.z + f, lum));
    }
    c = clamp(c, 0.0, 1.0);
    fragColor = vec4(c);
}
