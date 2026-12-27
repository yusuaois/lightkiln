// denoise_chroma.frag —— 颜色降噪的第二步：低分辨率色度上按亮度引导的双边滤波（DocDenoiseNode；规范空间 C）
//
// 颜色降噪在低分辨率上求（shader 审计 Q8，阶段 6 子步骤 e）。输入是 `denoise_chroma_down.frag` 缩小过的色度和亮度
// （f = 2 / 4），或者 f = 1 时直接是规范层的 RGB（uDirect = 1）。核是稠密的离散高斯（空间权重由 Dart 算好传入，
// 审计 P4），去掉旧算法 7×7 稀疏取样留下的网格；值域权重 = 色度差 × 亮度差（交叉双边：彩色边缘几乎都和亮度边缘
// 重合，只按色度差的话，强度高时值域 σ 比边缘两边的色度差还大，颜色会渗过边缘）。整层和一块区域画出来的同一个像素
// 逐位相同：坐标是低分辨率层的像素坐标（画一块区域时画布平移到区域的左上角），取样按层的下标取最近的纹素、钳到有效范围。
//
// 输入（按名字绑定）
//   uImage      上一步的结果；FilterQuality.none。uDirect = 0 时是 `denoise_chroma_down.frag` 的两倍宽的纹理（低分辨率像素
//               (I, J) 的色度在纹素 (2I, J)、亮度在 (2I + 1, J)，编码见那里）；uDirect = 1 时是规范层的 sRGB 编码值
//               （f = 1，低分辨率层 = 规范层）
//   uInRect     uImage 覆盖的低分辨率像素矩形：x, y = 左上角的下标，z, w = 尺寸（uDirect = 0 时纹理宽 2·z）
//   uValidRect  低分辨率层的有效范围（像素）：left, top, right, bottom。下标钳到它里面
//   uKernel     一维空间权重（离散高斯，Dart 侧归一化）：uKernel[j / 4][j % 4] = 偏移 j − uTaps 的权重，j = 0..2·uTaps；
//               二维权重是两个方向的乘积
//   uTaps       核的半宽 R（整数，1..7）
//   uInv2s2     值域权重 exp(−d²·k) 里的 k = 1 / (2σ²)：x 对色度差（Cb / Cr 的单位），y 对亮度差（编码值）；σ 的
//               下限 1e-4。由 Dart 算好（f32Inv2Sigma2）：只依赖 uniform 的除法不在这里做——GPU 的除法不是精确舍入的
//   uDirect     1 = 输入是 RGB，0 = 输入是缩小过的色度 + 亮度
// 输出      滤波后的 (Cb, Cr)，12 位（编码见 `denoise_chroma_down.frag` 的偶数列），A = 1
//
// 坐标约定：像素 (i, j) 覆盖 [i, i+1)；FlutterFragCoord 在 Impeller 上是插值出来的，先取 floor 得到下标（§3.5.22）。
// 颜色空间：**sRGB 编码值**的 YCbCr（BT.709 系数），与旧的降噪相同。
// 保护：尺寸下限 1；值域 σ 的下限在 Dart 侧；权重和为 0 时保留中心；下标钳到有效范围和纹理内；循环上限是常量 15；输出钳到 [0, 1]。

#include <flutter/runtime_effect.glsl>
precision highp float;

uniform vec4  uInRect;
uniform vec4  uValidRect;
uniform vec4  uKernel[4];
uniform float uTaps;
uniform vec2  uInv2s2;
uniform float uDirect;

uniform sampler2D uImage;

out vec4 fragColor;

#ifdef WIDE
#include "core/wide.frag"
#else
#define TEXEL(tex, t, tsz) texture(tex, ((t) + 0.5) / (tsz)).rgb
#define STORE_CHROMA(c) (c)
#define LOAD_LUMA(y) (y)
#define LOAD_CHROMA(c) (c)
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

vec2 unpackChroma(vec3 t) {
    vec3 b = floor(t * 255.0 + 0.5);
    float loX = floor(b.z / 16.0);
    float loY = b.z - loX * 16.0;
    return vec2(b.x * 16.0 + loX, b.y * 16.0 + loY) / 4095.0;
}

float unpackLuma(vec3 t) {
    vec2 b = floor(t.rg * 255.0 + 0.5);
    return (b.x * 256.0 + b.y) / 65535.0;
}

// 低分辨率层里下标为 idx 的 (Y, Cb, Cr)（下标先钳到有效范围）
vec3 fetchCell(vec2 idx) {
    vec2 i = clamp(idx, uValidRect.xy, max(uValidRect.zw - 1.0, uValidRect.xy));
    vec2 csz = max(uInRect.zw, vec2(1.0));
    vec2 c = clamp(i - uInRect.xy, vec2(0.0), csz - vec2(1.0));
    if (uDirect > 0.5) return rgb2ycbcr(TEXEL(uImage, c, csz));
    vec2 tsz = vec2(2.0 * csz.x, csz.y);
    vec2 tc = vec2(2.0 * c.x, c.y);
    vec2 ch = LOAD_CHROMA(unpackChroma(texture(uImage, (tc + 0.5) / tsz).rgb));
    float y = LOAD_LUMA(unpackLuma(texture(uImage, (tc + vec2(1.5, 0.5)) / tsz).rgb));
    return vec3(y, ch);
}

void main() {
    vec2 idx = floor(FlutterFragCoord().xy);
    vec3 c0 = fetchCell(idx);
    vec2 acc = vec2(0.0);
    float sumW = 0.0;
    // 下标只用循环变量和常量组成（SkSL 的 ES2 规则不允许运行时下标）
    for (int j = 0; j < 15; j++) {
        if (float(j) > 2.0 * uTaps) break;
        float wy = uKernel[j / 4][j - (j / 4) * 4];
        for (int i = 0; i < 15; i++) {
            if (float(i) > 2.0 * uTaps) break;
            float wx = uKernel[i / 4][i - (i / 4) * 4];
            vec3 c = fetchCell(idx + vec2(float(i), float(j)) - uTaps);
            vec2 dc = c.yz - c0.yz;
            float dyl = c.x - c0.x;
            float w = wx * wy * exp(-dot(dc, dc) * uInv2s2.x - dyl * dyl * uInv2s2.y);
            acc += c.yz * w;
            sumW += w;
        }
    }
    vec2 outC = sumW > 0.0 ? acc / sumW : c0.yz;
    fragColor = vec4(packChroma(STORE_CHROMA(outC)), 1.0);
}
