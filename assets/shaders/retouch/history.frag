// history.frag —— H1 历史修饰画笔（§3.1.8、§3.5.2）：out = mix(out, snapshot(p), cov·opacity)
//
// 读快照文档的 Tap.retouched 在同一位置（没有偏移），在修饰段画布上用 srcOver 画预乘结果。
//
// 输入
//   uSnapshot  快照文档在同一个规范 LOD、同一个 frame 下的 retouched 图（sRGB 编码，预乘 alpha = 1），
//              与段画布逐像素对齐
//   uCoverage  这一笔的覆盖率（预乘白色，读 .a），在画布的 uCovFrame 矩形里
//   uCovFrame  覆盖率图在画布上的位置：left, top, width, height（画布像素）
//   uSize      画布 / uSnapshot 的像素尺寸
//   uOpacity   这一笔的不透明度
// 输出      预乘 (rgb·a, a)，a = cov·opacity
//
// 坐标约定：画布像素中心 = FlutterFragCoord（S1）。
// 颜色空间：直接复制 sRGB 编码值，不做颜色运算。
// 保护：尺寸下限 1；覆盖率、opacity 钳到 [0, 1]。

#include <flutter/runtime_effect.glsl>

precision highp float;

uniform vec4 uCovFrame;
uniform vec2 uSize;
uniform float uOpacity;

uniform sampler2D uSnapshot;
uniform sampler2D uCoverage;

out vec4 fragColor;

void main() {
    vec2 p = FlutterFragCoord().xy;
    float cov = clamp(texture(uCoverage, (p - uCovFrame.xy) / max(uCovFrame.zw, vec2(1.0))).a, 0.0, 1.0);
    float a = cov * clamp(uOpacity, 0.0, 1.0);
    if (a <= 0.0) {
        fragColor = vec4(0.0);
        return;
    }
    vec3 snap = clamp(texture(uSnapshot, p / max(uSize, vec2(1.0))).rgb, 0.0, 1.0);
    fragColor = vec4(snap * a, a);
}
