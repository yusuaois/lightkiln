// wide.frag —— 宽图：一个像素占左右两个纹素，存 16 位（左边是高 8 位，右边是低 8 位），A = 1
//
// 值是 sRGB 编码函数按同一个幂函数延伸出去的编码值：1 = 白，最高 TOP = 线性光里的 LINEAR_TOP（白的 16 倍）。
// 单独编译时是「宽图 → 8 位图」的 pass：uImage 是宽图，uSize 是它的像素尺寸（纹理的宽是两倍），画布和它一样大；
// 超过 1 的钳到 1，四舍五入，不抖动。别的 shader 先 #define WIDE 再包含它时，只给下面的常量和函数，顶替普通版里
// 同名的：读一个像素用 TEXEL，写用 quantize8 / quantize8Near（16 位够细，不抖动，也不用留原值）。
//
// 坐标约定：宽的输出，画布是逻辑坐标（一个像素一个单位），Dart 侧横向放大 2 倍画进两倍宽的目标，所以
// floor(FlutterFragCoord().xy) 仍是像素下标，x 的小数部分不到一半的是左边那个纹素。
// 保护：写之前钳到 [0, TOP]；尺寸下限 1；两个字节各自先取整再拼。

#include <flutter/runtime_effect.glsl>
precision highp float;

const float TOP = 3.2944157;
const float LINEAR_TOP = 16.0;

vec3 joinHalves(vec3 high, vec3 low) {
    return (floor(high * 255.0 + 0.5) * 256.0 + floor(low * 255.0 + 0.5)) * (TOP / 65535.0);
}

// 第 t 个像素（下标）；tsz 是图的像素尺寸
#define TEXEL(tex, t, tsz) joinHalves( \
    texture(tex, vec2((t).x + 0.25, (t).y + 0.5) / (tsz)).rgb, \
    texture(tex, vec2((t).x + 0.75, (t).y + 0.5) / (tsz)).rgb)

vec3 quantize8(vec3 v, vec2 pixel) {
    vec3 q = floor(clamp(v, 0.0, TOP) * (65535.0 / TOP) + 0.5);
    vec3 high = floor(q / 256.0);
    return (fract(FlutterFragCoord().x) < 0.5 ? high : q - high * 256.0) / 255.0;
}

vec3 quantize8Near(vec3 v, vec3 ref, vec2 pixel) {
    return quantize8(v, pixel);
}

// 降噪的中间图里亮度、色度（0.5 是灰）存在 [0, 1]：按 TOP 缩进去
#define STORE_LUMA(y) ((y) / TOP)
#define LOAD_LUMA(y) ((y) * TOP)
#define STORE_CHROMA(c) (((c) - 0.5) / TOP + 0.5)
#define LOAD_CHROMA(c) (((c) - 0.5) * TOP + 0.5)

#ifndef WIDE
uniform vec2 uSize;

uniform sampler2D uImage;

out vec4 fragColor;

void main() {
    vec3 c = TEXEL(uImage, floor(FlutterFragCoord().xy), max(uSize, vec2(1.0)));
    fragColor = vec4(floor(clamp(c, 0.0, 1.0) * 255.0 + 0.5) / 255.0, 1.0);
}
#endif
