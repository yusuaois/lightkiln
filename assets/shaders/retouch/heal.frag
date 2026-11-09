// heal.frag —— 修复 / 污点修复笔画（§3.1.8）
//
//   out = mix(T, M + detail, cov·opacity)
//   T(p)    目标 = in(p)；S(p) = 源 = in(p + offset)
//   M       目标外一圈（覆盖率 = 0、在 halo 内）的颜色向笔画内部的平滑插值（膜插值）。Dart 侧用
//           推拉金字塔求，推的每一步把权重饱和到 min(1, 4a)（模式 3），见 lib/retouch/heal_tool.dart
//   detail  源的**亮度**细节：lum(S) − lum(S_low)，S_low 是源窗口的低通（盒式金字塔 + 双线性），
//           三个通道加同一个值
//
// 颜色只来自目标周围（M），源只贡献亮度纹理，所以源跨过另一种颜色的物体时不会把颜色带进来。
// v1 的 healing.frag 逐 dab 采 12 个边界点做逐通道的颜色平移，源落在青色圆盘边上时，修复区域里
// 出现大片红 / 青伪色（S8 G1）；污点修复的射线填充在网格交叉处留下放射状条纹（S8 G2）。
// 在笔画边缘 cov → 0，结果 → T，没有接缝。
//
// 四种模式（uOffset.w）：
//   0 边界：画布 = 修复 frame（覆盖率图自己的像素）。输出预乘 (T·w, w)，w = 1（笔画外）或 0。
//     推拉金字塔对预乘值做盒式平均，正好是按 w 加权的 T 平均。
//   1 归一化：画布 = 金字塔某一层（uMembrane，尺寸 uAux）。输出 (rgb / a, 1)；a = 0 时取 0.5 灰。
//   2 应用：画布 = 修饰段画布。输出预乘 (clamp(M + detail)·a, a)，a = cov·opacity。
//     源落在源图外时 detail = 0（只用膜填）。
//   3 饱和：画布 = 金字塔某一层（uMembrane，尺寸 uAux），刚由下一层 2×2 盒式缩小得到。输出预乘
//     (c·a', a')，c = rgb / a，a' = min(1, 4a)：块里有一个已知像素就算已知，颜色 = 已知像素的平均。
//     不饱和时权重随层级被平均稀释，长笔画内部的颜色几乎全来自很粗的层（大范围的平均），跨过不同
//     颜色的区域时发灰（5c 手测 C4）。
//
// 输入
//   uInput      段输入（sRGB 编码，预乘 alpha = 1）。Dart 侧用 FilterQuality.low 绑定
//   uCoverage   这一笔的覆盖率（预乘白色，读 .a），在段画布的 uCovFrame 矩形里
//   uMembrane   模式 1：金字塔层；模式 2：拉回到修复 frame 的膜（不透明）
//   uSourceLow  模式 2：源窗口（uCovFrame 平移 offset）的低通，覆盖与 uCovFrame 相同的局部 uv
//   uOffset     x, y = 取样偏移（段画布像素，源 = 目标 + 偏移）；z = opacity；w = 模式
//   uCovFrame   覆盖率 / 膜在段画布上的位置：left, top, width, height
//   uSrcLimit   有效源图在段画布上的范围：left, top, right, bottom
//   uInSize     uInput 的像素尺寸；uAux 模式 1 的画布尺寸
//
// 坐标约定：画布像素中心 = FlutterFragCoord（S1）。
// 颜色空间：膜插值在 **sRGB 编码值**上做；亮度 = sRGB 编码值的 BT.709 加权和（与 v1 修复画笔、
//   范围蒙版的约定相同）；结果钳到 [0, 1]。
// 保护：尺寸下限 1；纹理坐标钳到纹素中心范围内；归一化时 a 下限 1/255；所有输出钳到 [0, 1]。

#include <flutter/runtime_effect.glsl>

precision highp float;

uniform vec4 uOffset;
uniform vec4 uCovFrame;
uniform vec4 uSrcLimit;
uniform vec2 uInSize;
uniform vec2 uAux;

uniform sampler2D uInput;
uniform sampler2D uCoverage;
uniform sampler2D uMembrane;
uniform sampler2D uSourceLow;

out vec4 fragColor;

vec3 sampleInput(vec2 px) {
    vec2 size = max(uInSize, vec2(1.0));
    vec2 uv = clamp(px, vec2(0.5), size - vec2(0.5)) / size;
    return clamp(texture(uInput, uv).rgb, 0.0, 1.0);
}

float luma(vec3 c) {
    return dot(c, vec3(0.2126, 0.7152, 0.0722));
}

bool sourceValid(vec2 s) {
    return s.x >= uSrcLimit.x && s.y >= uSrcLimit.y && s.x <= uSrcLimit.z && s.y <= uSrcLimit.w;
}

void main() {
    vec2 fc = FlutterFragCoord().xy;
    float mode = uOffset.w;

    if (mode < 0.5) {
        // 边界：fc 是修复 frame 里的像素
        vec2 frameSize = max(uCovFrame.zw, vec2(1.0));
        float cov = texture(uCoverage, fc / frameSize).a;
        float w = cov < 0.5 / 255.0 ? 1.0 : 0.0;
        vec3 t = sampleInput(fc + uCovFrame.xy);
        fragColor = vec4(t * w, w);
        return;
    }

    if (mode > 2.5) {
        // 饱和：a' = min(1, 4a)
        vec4 m = texture(uMembrane, fc / max(uAux, vec2(1.0)));
        if (m.a < 0.5 / 255.0) {
            fragColor = vec4(0.0);
            return;
        }
        vec3 c = clamp(m.rgb / max(m.a, 1.0 / 255.0), 0.0, 1.0);
        float a2 = min(1.0, 4.0 * m.a);
        fragColor = vec4(c * a2, a2);
        return;
    }

    if (mode < 1.5) {
        vec4 m = texture(uMembrane, fc / max(uAux, vec2(1.0)));
        vec3 c = m.a > 0.5 / 255.0 ? clamp(m.rgb / max(m.a, 1.0 / 255.0), 0.0, 1.0) : vec3(0.5);
        fragColor = vec4(c, 1.0);
        return;
    }

    // 应用：fc 是段画布像素
    vec2 frameSize = max(uCovFrame.zw, vec2(1.0));
    vec2 local = (fc - uCovFrame.xy) / frameSize;
    float a = clamp(texture(uCoverage, local).a, 0.0, 1.0) * clamp(uOffset.z, 0.0, 1.0);
    if (a <= 0.0) {
        fragColor = vec4(0.0);
        return;
    }
    vec2 s = fc + uOffset.xy;
    float detail = 0.0;
    if (sourceValid(s)) {
        detail = luma(sampleInput(s)) - luma(clamp(texture(uSourceLow, local).rgb, 0.0, 1.0));
    }
    vec3 m = clamp(texture(uMembrane, local).rgb, 0.0, 1.0);
    vec3 healed = clamp(m + vec3(detail), 0.0, 1.0);
    fragColor = vec4(healed * a, a);
}
