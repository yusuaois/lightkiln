// denoise_chroma_down.frag —— 颜色降噪的第一步：把色度和亮度缩小到低分辨率（DocDenoiseNode；规范空间 C）
//
// 颜色降噪在低分辨率上求（shader 审计 Q8，阶段 6 子步骤 e）：这一 pass 把规范层每 f×f 一块的色度、亮度平均成
// 低分辨率层的一个像素；`denoise_chroma.frag` 在低分辨率上做按亮度引导的双边；`denoise.frag` 按亮度引导上采样回来。
// 低分辨率像素 (I, J) ↔ 规范层的像素 [f·I, f·I + f) × [f·J, f·J + f)：**网格锚在层的原点**，与画的是哪一块
// 无关，所以整层和一块区域画出来的同一个像素逐位相同。f = 1 时不跑这一 pass（Dart 侧让下一步直接读 RGB）。
//
// 输出的纹理是低分辨率层的**两倍宽**：低分辨率像素 (I, J) 占两个纹素，(2I, J) 存色度、(2I + 1, J) 存亮度
// （一个 pass 写两样东西，又不动 alpha）。
//
// 输入（按名字绑定）
//   uImage      规范层的图（sRGB 编码，预乘 alpha = 1），是层里 uInRect 那一块。Dart 侧用 FilterQuality.none 绑定
//   uInRect     uImage 在规范层里占的像素矩形：x, y = 左上角的下标，z, w = 尺寸
//   uValidRect  规范层的有效范围（像素）：left, top, right, bottom。块里落在它外面的像素不算（层的边长不是
//               f 的倍数时，最后一块只平均有效的像素）
//   uFactor     f（2 或 4）
// 画布：低分辨率层的纹素坐标（x 是两倍；画一块区域时 Dart 把画布平移到区域的左上角，FlutterFragCoord 不变）
// 输出      偶数列：块内平均的 (Cb, Cr) 各 12 位：n = round(c·4095)，R = ⌊n_Cb / 16⌋ / 255，G = ⌊n_Cr / 16⌋ / 255，
//           B = ((n_Cb mod 16)·16 + n_Cr mod 16) / 255。8 位的 Cb 一级约等于 B 通道的 1.86 级，平滑的天空上会出台阶。
//           奇数列：块内平均的亮度 16 位：R = 高字节、G = 低字节，B = 0。A 都是 1
//
// 坐标约定：像素 (i, j) 覆盖 [i, i+1)；FlutterFragCoord 在 Impeller 上是插值出来的，先取 floor 得到下标（§3.5.22）。
// 颜色空间：**sRGB 编码值**的 YCbCr（BT.709 系数，Cb / Cr 偏移 0.5，范围 [0, 1]），与旧的降噪相同。
// 保护：尺寸下限 1；有效像素数下限 1；下标钳到纹理内；循环上限是常量 4；输出钳到 [0, 1]。

#include <flutter/runtime_effect.glsl>
precision highp float;

uniform vec4  uInRect;
uniform vec4  uValidRect;
uniform float uFactor;

uniform sampler2D uImage;

out vec4 fragColor;

#ifdef WIDE
#include "core/wide.frag"
#else
#define TEXEL(tex, t, tsz) texture(tex, ((t) + 0.5) / (tsz)).rgb
#define STORE_LUMA(y) (y)
#define STORE_CHROMA(c) (c)
#endif

vec3 rgb2ycbcr(vec3 c) {
    float y = dot(c, vec3(0.2126, 0.7152, 0.0722));
    return vec3(y, (c.b - y) * 0.5389 + 0.5, (c.r - y) * 0.6350 + 0.5);
}

vec3 packChroma(vec2 c) {
    vec2 n = floor(clamp(c, 0.0, 1.0) * 4095.0 + 0.5);
    vec2 hi = floor(n / 16.0);
    vec2 lo = n - hi * 16.0;
    return vec3(hi.x, hi.y, lo.x * 16.0 + lo.y) / 255.0;
}

vec3 packLuma(float y) {
    float n = floor(clamp(y, 0.0, 1.0) * 65535.0 + 0.5);
    float hi = floor(n / 256.0);
    return vec3(hi, n - hi * 256.0, 0.0) / 255.0;
}

void main() {
    vec2 t = floor(FlutterFragCoord().xy);
    float cx = floor(t.x * 0.5);
    bool isLuma = t.x - 2.0 * cx > 0.5;
    vec2 cell = vec2(cx, t.y);
    float f = max(uFactor, 1.0);
    vec2 base = cell * f;
    vec2 tsz = max(uInRect.zw, vec2(1.0));
    vec3 acc = vec3(0.0);
    float n = 0.0;
    for (int dy = 0; dy < 4; dy++) {
        if (float(dy) >= f) break;
        for (int dx = 0; dx < 4; dx++) {
            if (float(dx) >= f) break;
            vec2 q = base + vec2(float(dx), float(dy));
            if (q.x < uValidRect.x || q.y < uValidRect.y || q.x >= uValidRect.z || q.y >= uValidRect.w) continue;
            vec2 tq = clamp(q - uInRect.xy, vec2(0.0), tsz - vec2(1.0));
            acc += rgb2ycbcr(TEXEL(uImage, tq, tsz));
            n += 1.0;
        }
    }
    vec3 m = acc / max(n, 1.0);
    fragColor = vec4(isLuma ? packLuma(STORE_LUMA(m.x)) : packChroma(STORE_CHROMA(m.yz)), 1.0);
}
