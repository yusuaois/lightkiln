// scale_level.frag —— 把一层双线性缩放到任意尺寸，可以只画其中一块（规范空间 C）
//
// 规范层不是源图金字塔的某一层时（污点修复的搜索、主体 / 智能选区的引导图），先逐级减半到不小于它的最粗一层，
// 最后一步用它。位置按输出层的像素下标算、四个邻居按输入层的下标取，与画的、给的是哪一块无关：整层和一块区域
// 画出来的同一个像素逐位相同（`drawImageRect` 的双线性做不到）。
//
// 输入（按名字绑定）
//   uImage   输入层的图（sRGB 编码，A = 1），是层里 uInRect 那一块。Dart 侧用 FilterQuality.none 绑定
//   uInRect  uImage 在输入层里占的像素矩形：x, y = 左上角的下标，z, w = 尺寸
//   uSizes   x, y = 输入层的宽高；z, w = 输出层的宽高
// 画布：输出层的像素坐标（画一块区域时 Dart 把画布平移到区域的左上角，FlutterFragCoord 不变）
// 输出      四个邻居（出了层的取边上的）按距离加权，sRGB 编码值，A = 1，四舍五入到 8 位
//
// 坐标约定：像素 (i, j) 覆盖 [i, i+1)；FlutterFragCoord 在 Impeller 上是插值出来的，先取 floor 得到下标（§3.5.22）。
// 保护：尺寸下限 1；下标钳到纹理内（纹理包住要读的每一个像素，出了纹理就是出了层）；输出钳到 [0, 1] 再量化。

#include <flutter/runtime_effect.glsl>
precision highp float;

uniform vec4 uInRect;
uniform vec4 uSizes;

uniform sampler2D uImage;

out vec4 fragColor;

#ifdef WIDE
#include "wide.frag"
#else
#define TEXEL(tex, t, tsz) texture(tex, ((t) + 0.5) / (tsz)).rgb
#define quantize8(v, pixel) (floor(clamp(v, 0.0, 1.0) * 255.0 + 0.5) / 255.0)
#endif

vec3 texel(vec2 q) {
    vec2 tsz = max(uInRect.zw, vec2(1.0));
    return TEXEL(uImage, clamp(q - uInRect.xy, vec2(0.0), tsz - 1.0), tsz);
}

void main() {
    vec2 idx = floor(FlutterFragCoord().xy);
    vec2 p = (idx + 0.5) * uSizes.xy / max(uSizes.zw, vec2(1.0)) - 0.5;
    vec2 q = floor(p);
    vec2 f = p - q;
    vec3 top = mix(texel(q), texel(q + vec2(1.0, 0.0)), f.x);
    vec3 bottom = mix(texel(q + vec2(0.0, 1.0)), texel(q + vec2(1.0, 1.0)), f.x);
    fragColor = vec4(quantize8(mix(top, bottom, f.y), idx), 1.0);
}
