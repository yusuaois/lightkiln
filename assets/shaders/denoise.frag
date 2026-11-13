// denoise.frag —— 明度 + 颜色双边降噪（旧管线的 denoise 节点；新管线的 DocDenoiseNode 在规范空间 C 上用它）
//
// 输入
//   uImage     上一步的图（sRGB 编码，预乘 alpha = 1），与画布同尺寸；uSize = 画布尺寸（像素）
//   uLuma      明度降噪强度 0..1（5×5 双边，值域 σ 随强度增大）
//   uColor     颜色降噪强度 0..1（7×7 稀疏双边，半径 4..12 L0 像素）
//   uLodScale  1 个渲染像素 = 几个 L0 像素（2^k）；旧管线传 1
// 输出      (rgb, 1)
//
// 坐标约定：画布像素中心 = FlutterFragCoord（S1），与 uImage 的纹素一一对应。
// 颜色空间：在 **sRGB 编码值**的 YCbCr（BT.709 系数）上做，不先转线性（与改动前相同）。
// 保护：uSize 下限 1；权重和为 0 时保留中心像素；颜色半径下限 1 个渲染像素；uLodScale 下限 1；
// 值域 σ 下限 0.004 / 2^k > 0（除数不为 0）；输出钳到 [0, 1]。邻域取样靠 sampler 钳边（S5，阶段 6 改）。

#include <flutter/runtime_effect.glsl>
precision highp float;

uniform vec2  uSize;
uniform float uLuma;
uniform float uColor;
// 新管线（阶段 5b）：1 个渲染像素 = 几个 L0 像素（2^k）。粗 LOD 上的噪声已经被盒式平均降到 1/2^k，
// 值域 σ 和颜色降噪的半径同样除以 2^k，噪声与 σ 的比例在各 LOD 相同（§3.5.10 的跨 LOD 一致）。
// 旧管线传 1，与改动前逐位相同
uniform float uLodScale;

uniform sampler2D uImage;

out vec4 fragColor;

vec3 rgb2ycbcr(vec3 c) {
    float y  = dot(c, vec3(0.2126, 0.7152, 0.0722));
    float cb = (c.b - y) * 0.5389 + 0.5;
    float cr = (c.r - y) * 0.6350 + 0.5;
    return vec3(y, cb, cr);
}
vec3 ycbcr2rgb(vec3 ycc) {
    float y = ycc.x;
    float cb = ycc.y - 0.5;
    float cr = ycc.z - 0.5;
    float r = y + cr * 1.5748;
    float b = y + cb * 1.8556;
    float g = (y - 0.2126 * r - 0.0722 * b) / 0.7152;
    return vec3(r, g, b);
}

void main() {
    vec2 size = max(uSize, vec2(1.0));
    vec2 texel = 1.0 / size;
    vec2 uv = FlutterFragCoord().xy / size;

    vec3 centerRgb = texture(uImage, uv).rgb;
    vec3 centerYcc = rgb2ycbcr(centerRgb);

    if (uLuma < 0.001 && uColor < 0.001) {
        fragColor = vec4(centerRgb, 1.0);
        return;
    }

    // 明度降噪 5x5
    float outY = centerYcc.x;
    if (uLuma > 0.001) {
        float sigmaY = mix(0.004, 0.08, uLuma) / max(uLodScale, 1.0);
        const float spatialSigma2 = 4.0;
        float accY = 0.0;
        float sumWY = 0.0;
        const int R = 2; // 5x5
        for (int dy = -R; dy <= R; dy++) {
            for (int dx = -R; dx <= R; dx++) {
                vec2 off = vec2(float(dx), float(dy));
                vec3 sYcc = rgb2ycbcr(texture(uImage, uv + off * texel).rgb);
                float spatial = exp(-dot(off, off) / (2.0 * spatialSigma2));
                float dY = sYcc.x - centerYcc.x;
                float rangeY = exp(-(dY * dY) / (2.0 * sigmaY * sigmaY));
                float w = spatial * rangeY;
                accY += sYcc.x * w;
                sumWY += w;
            }
        }
        if (sumWY > 0.0) outY = mix(centerYcc.x, accY / sumWY, uLuma);
    }

    // 颜色降噪
    vec2 outC = centerYcc.yz;
    if (uColor > 0.001) {
        float sigmaC = mix(0.015, 0.30, uColor) / max(uLodScale, 1.0);
        // 半径随强度增大 强度满时 ±12 像素（L0）
        float radius = max(mix(4.0, 12.0, uColor) / max(uLodScale, 1.0), 1.0);
        float spatialSigma2 = radius * radius * 0.35;
        vec2 accC = vec2(0.0);
        float sumWC = 0.0;
        // 步长随半径增大 7x7 个采样点
        const int STEPS = 3; // -3..3 = 7 个点每轴
        float step = radius / float(STEPS);
        for (int dy = -STEPS; dy <= STEPS; dy++) {
            for (int dx = -STEPS; dx <= STEPS; dx++) {
                vec2 off = vec2(float(dx), float(dy)) * step;
                vec3 sYcc = rgb2ycbcr(texture(uImage, uv + off * texel).rgb);
                float spatial = exp(-dot(off, off) / (2.0 * spatialSigma2));
                vec2 dC = sYcc.yz - centerYcc.yz;
                float rangeC = exp(-dot(dC, dC) / (2.0 * sigmaC * sigmaC));
                float w = spatial * rangeC;
                accC += sYcc.yz * w;
                sumWC += w;
            }
        }
        if (sumWC > 0.0) outC = mix(centerYcc.yz, accC / sumWC, uColor);
    }

    vec3 outRgb = ycbcr2rgb(vec3(outY, outC));
    fragColor = vec4(clamp(outRgb, 0.0, 1.0), 1.0);
}