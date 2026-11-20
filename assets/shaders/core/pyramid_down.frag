// pyramid_down.frag —— 把一层 2×2 缩小成下一层（源图金字塔；规范空间 C）
//
// 源图的金字塔层级、「降噪之后再缩小」的预览底图都用它逐级减半（阶段 6 子步骤 g）。
// 输出层的像素 (I, J) ↔ 输入层的像素 [2I, 2I + 2) × [2J, 2J + 2)：**网格锚在层的原点**，与画的是哪一块无关，
// 所以整层和一块区域画出来的同一个像素逐位相同。输入层的宽 / 高是奇数时，输出层是 ceil(W / 2) × ceil(H / 2)，
// 最后一列 / 一行只平均落在输入层之内的纹素（1 个或 2 个），不把边上的纹素重复算进去。
//
// 输入（按名字绑定）
//   uImage      输入层的图（sRGB 编码，预乘 alpha = 1），是层里 uInRect 那一块。Dart 侧用 FilterQuality.none 绑定
//   uInRect     uImage 在输入层里占的像素矩形：x, y = 左上角的下标，z, w = 尺寸
//   uValidRect  输入层的有效范围（像素）：left, top, right, bottom（层的边，不是这一块的边）
//   uLinear     0 = 直接平均 sRGB 编码值（平时，`kPyramidLinearLight` = false）；1 = 在线性光里平均（留着的另一种
//               做法，见下面「颜色空间」）
// 画布：输出层的像素坐标（画一块区域时 Dart 把画布平移到区域的左上角，FlutterFragCoord 不变）
// 输出      2×2（边上 1×2 / 2×1 / 1×1）个纹素的平均，sRGB 编码，A = 1
//
// 坐标约定：像素 (i, j) 覆盖 [i, i+1)；FlutterFragCoord 在 Impeller 上是插值出来的，先取 floor 得到下标（§3.5.22）。
// 颜色空间：平时在 **sRGB 编码值**上平均——界面把画面缩放到屏幕（Flutter 的图像缩放）和多数看图软件都在编码值上
// 做，层级也这样，放大倍率跨过一层时画面的亮度才不跳。代价是高反差的细节（星点、发丝、黑白相间的纹理）缩小后比
// 「按光的强度平均」偏暗：黑白各半在线性光里是 50% 的光（编码值约 188），在编码值上平均是 128（shader 审计 Q11）。
// uLinear = 1 是线性光的做法（每个纹素先解码，平均之后再编码）：等显示的缩放也改成线性光时再打开（§3.5.27）。
// 保护：尺寸下限 1；有效纹素数下限 1；下标钳到纹理内；pow 的底钳到 ≥ 0；循环上限是常量 2；输出钳到 [0, 1]。

#include <flutter/runtime_effect.glsl>
precision highp float;

uniform vec4 uInRect;
uniform vec4 uValidRect;
uniform float uLinear;

uniform sampler2D uImage;

out vec4 fragColor;

vec3 toLinear(vec3 c) {
    c = clamp(c, 0.0, 1.0);
    vec3 lo = c / 12.92;
    vec3 hi = pow((c + 0.055) / 1.055, vec3(2.4));
    return mix(hi, lo, vec3(lessThanEqual(c, vec3(0.04045))));
}

vec3 toSrgb(vec3 l) {
    l = clamp(l, 0.0, 1.0);
    vec3 lo = l * 12.92;
    vec3 hi = 1.055 * pow(l, vec3(1.0 / 2.4)) - 0.055;
    return mix(hi, lo, vec3(lessThanEqual(l, vec3(0.0031308))));
}

void main() {
    vec2 base = floor(FlutterFragCoord().xy) * 2.0;
    vec2 tsz = max(uInRect.zw, vec2(1.0));
    bool linear = uLinear > 0.5;
    vec3 acc = vec3(0.0);
    float n = 0.0;
    for (int dy = 0; dy < 2; dy++) {
        for (int dx = 0; dx < 2; dx++) {
            vec2 q = base + vec2(float(dx), float(dy));
            if (q.x < uValidRect.x || q.y < uValidRect.y || q.x >= uValidRect.z || q.y >= uValidRect.w) continue;
            vec2 tq = clamp(q - uInRect.xy, vec2(0.0), tsz - vec2(1.0));
            vec3 c = texture(uImage, (tq + 0.5) / tsz).rgb;
            acc += linear ? toLinear(c) : c;
            n += 1.0;
        }
    }
    vec3 m = acc / max(n, 1.0);
    fragColor = vec4(clamp(linear ? toSrgb(m) : m, 0.0, 1.0), 1.0);
}
