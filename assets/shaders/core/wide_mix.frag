// wide_mix.frag —— 两张宽图按覆盖率混：out = mix(under, over, cov·opacity)
//
// 宽图的两个半边不能交给画布混（srcOver 会各混各的），修饰工具的一笔、修饰层的不透明度都在这里混。
//
// 输入      四张图画的是层里同一个矩形，uSize 是它的像素尺寸；FilterQuality.none
//   uUnder     下面的内容，宽图，不透明
//   uOver      上面的内容，宽图；A 是 0 的地方没有内容
//   uCoverage  覆盖率（预乘白色，读 .a），不是宽图；处处一样时可以只有一个纹素
//   uOpacity   不透明度
// 输出      宽图，不透明。覆盖率是 0 的像素原样是 uUnder
//
// 颜色空间：在 sRGB 编码值上混（与普通照片画布上的 srcOver 相同）。
// 坐标约定：见 wide.frag。保护：尺寸下限 1；覆盖率、不透明度钳到 [0, 1]。

#define WIDE
#include "wide.frag"

uniform vec2 uSize;
uniform float uOpacity;

uniform sampler2D uUnder;
uniform sampler2D uOver;
uniform sampler2D uCoverage;

out vec4 fragColor;

void main() {
    vec2 idx = floor(FlutterFragCoord().xy);
    vec2 size = max(uSize, vec2(1.0));
    vec2 uv = (idx + 0.5) / size;
    float a = clamp(texture(uCoverage, uv).a, 0.0, 1.0) * clamp(uOpacity, 0.0, 1.0) * texture(uOver, uv).a;
    vec3 c = TEXEL(uUnder, idx, size);
    if (a > 0.0) c = mix(c, TEXEL(uOver, idx, size), a);
    fragColor = vec4(quantize8(c, vec2(0.0)), 1.0);
}
