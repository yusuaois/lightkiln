// clone.frag —— 仿制笔画（§3.1.8：out = mix(out, in(p + offset), cov·opacity)）
//
// 在修饰段的画布上用 srcOver 画「in(p + offset) 预乘 a」，a = cov·opacity，一笔一次 draw。
// 画布 = 段输入在规范空间 C 的 LOD 像素（画布像素与 uInput 的纹素一一对应）。
//
// 输入
//   uInput     段输入（sRGB 编码，预乘 alpha = 1）。Dart 侧用 FilterQuality.low 绑定（偏移可以是小数）
//   uCoverage  这一笔的覆盖率（预乘白色，读 .a），放在画布的 uCovFrame 矩形里
//   uOffset    x, y = 取样偏移（画布像素：源 = 目标 + 偏移）；z = opacity；w 未用
//   uCovFrame  覆盖率图在画布上的位置：left, top, width, height（画布像素）
//   uSrcLimit  有效源图在画布上的范围：left, top, right, bottom（画布像素）；取样点落在外面时这个
//              像素不改（a = 0），与 v1 的「源在图外就跳过」相同
//   uInSize    uInput 的像素尺寸
// 输出      预乘 (rgb·a, a)
//
// 坐标约定：画布像素中心 = FlutterFragCoord（S1）。
// 颜色空间：直接复制 sRGB 编码值，不做颜色运算。
// 保护：尺寸下限 1；纹理坐标钳到纹素中心范围内；覆盖率、opacity 钳到 [0, 1]。

#include <flutter/runtime_effect.glsl>

precision highp float;

uniform vec4 uOffset;
uniform vec4 uCovFrame;
uniform vec4 uSrcLimit;
uniform vec2 uInSize;

uniform sampler2D uInput;
uniform sampler2D uCoverage;

out vec4 fragColor;

void main() {
    vec2 p = FlutterFragCoord().xy;
    vec2 covUv = (p - uCovFrame.xy) / max(uCovFrame.zw, vec2(1.0));
    float cov = clamp(texture(uCoverage, covUv).a, 0.0, 1.0);
    vec2 s = p + uOffset.xy;
    bool inside = s.x >= uSrcLimit.x && s.y >= uSrcLimit.y && s.x <= uSrcLimit.z && s.y <= uSrcLimit.w;
    float a = inside ? cov * clamp(uOffset.z, 0.0, 1.0) : 0.0;
    if (a <= 0.0) {
        fragColor = vec4(0.0);
        return;
    }
    vec2 size = max(uInSize, vec2(1.0));
    vec2 uv = clamp(s, vec2(0.5), size - vec2(0.5)) / size;
    vec3 src = clamp(texture(uInput, uv).rgb, 0.0, 1.0);
    fragColor = vec4(src * a, a);
}
