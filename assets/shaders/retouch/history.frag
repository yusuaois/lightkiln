// history.frag —— H1 历史修饰画笔（§3.1.8、§3.5.2）：out = mix(out, snapshot(p), cov·opacity)
//
// 读快照文档的 Tap.retouched 在同一位置（没有偏移），在修饰段画布上用 srcOver 画预乘结果。
//
// 画布上的坐标是**规范层的像素坐标**（按区域渲染的笔画补丁把画布平移到补丁的左上角，FlutterFragCoord
// 不变）；快照按层的像素下标取最近的纹素，与快照纹理是层里的哪一块无关（阶段 6 子步骤 d）。
//
// 输入
//   uSnapshot  快照文档在同一个 frame 下的 retouched 图（sRGB 编码，预乘 alpha = 1）在层里 uInRect 那一块；
//              Dart 侧用 FilterQuality.none 绑定
//   uCoverage  这一笔的覆盖率（预乘白色，读 .a），在画布的 uCovFrame 矩形里
//   uCovFrame  覆盖率图在画布上的位置：left, top, width, height（画布像素）
//   uInRect    uSnapshot 在层里占的像素矩形：x, y = 左上角的下标，z, w = 尺寸。要包住覆盖率矩形
//   uOpacity   这一笔的不透明度
// 输出      预乘 (rgb·a, a)，a = cov·opacity
//
// 坐标约定：像素 (i, j) 覆盖 [i, i+1)，中心 (i+0.5, j+0.5)。FlutterFragCoord 在 Impeller 上是插值出来的，
// 先吸附到 floor(p) + 0.5（§3.5.22）。
// 颜色空间：直接复制 sRGB 编码值，不做颜色运算。
// 保护：尺寸下限 1；纹素下标钳到纹理内；覆盖率、opacity 钳到 [0, 1]。

#include <flutter/runtime_effect.glsl>

precision highp float;

uniform vec4 uCovFrame;
uniform vec4 uInRect;
uniform float uOpacity;

uniform sampler2D uSnapshot;
uniform sampler2D uCoverage;

out vec4 fragColor;

void main() {
    vec2 p = floor(FlutterFragCoord().xy) + 0.5;
    float cov = clamp(texture(uCoverage, (p - uCovFrame.xy) / max(uCovFrame.zw, vec2(1.0))).a, 0.0, 1.0);
    float a = cov * clamp(uOpacity, 0.0, 1.0);
    if (a <= 0.0) {
        fragColor = vec4(0.0);
        return;
    }
    vec2 tsz = max(uInRect.zw, vec2(1.0));
    vec2 t = clamp(floor(p) - uInRect.xy, vec2(0.0), tsz - vec2(1.0));
    vec3 snap = clamp(texture(uSnapshot, (t + 0.5) / tsz).rgb, 0.0, 1.0);
    fragColor = vec4(snap * a, a);
}
