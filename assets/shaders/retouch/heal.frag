// heal.frag —— 修复 / 污点修复笔画（§3.1.8，颜色模型见 §3.5.16）
//
//   out = mix(T, M_T + D′, cov·opacity)
//   T(p)    目标 = in(p)；S(p) = 源 = in(p + offset)
//   M_T     目标外一圈（覆盖率 = 0、在 halo 内）的颜色向笔画内部的平滑插值（膜插值）；
//   M_S     源外一圈（同样的形状平移 offset）的膜。两张膜都由 Dart 侧用推拉金字塔求，推的每一步把
//           权重饱和到 min(1, 4a)（模式 3），见 lib/retouch/heal_tool.dart
//   D       源相对它自己外一圈的偏差 S − M_S；D′ = 亮度(D) + 限幅(色度(D), k)
//
// M_T + D 就是 PS 修复画笔 / 泊松融合的做法：源的纹理（含颜色）原样带过来，边界颜色和目标对齐
// （笔画外一圈上 M_T = T、M_S = S，所以 M_T + D = T，边缘无缝）。纯泊松在源跨过另一种颜色的物体时
// 会把那种颜色整块带进来（S8 G1 的红 / 青伪色同一类）；所以 D 的色度部分（D 减去它的亮度，三个
// 通道的向量）长度限制在 k（uAux.x，默认 0.03 ≈ 7.6 / 255）以内：树叶、布料这类细的颜色纹理基本
// 都在 k 以内，大块的异色只剩亮度。亮度部分不限。
// 5b / 5c 只带源的亮度细节（颜色全来自 M_T），彩色纹理被压平（§3.5.13 第 1 条、5c 手测 C4）。
//
// 四种模式（uOffset.w）：
//   0 / 4 边界：画布 = 修复 frame（覆盖率图自己的像素）。输出预乘 (X·w, w)，w = 1（笔画外）或 0；
//     X = T（模式 0），或 X = S（模式 4，同一个位置平移 offset）。推拉金字塔对预乘值做盒式平均，
//     正好是按 w 加权的 X 平均。
//   1 归一化：画布 = 金字塔某一层（uMembrane，尺寸 uAux）。输出 (rgb / a, 1)；a = 0 时取 0.5 灰。
//   2 应用：画布 = 修饰段画布。输出预乘 (clamp(M_T + D′)·a, a)，a = cov·opacity。
//     源落在源图外时 D = 0（只用 M_T 填）。
//   3 推（缩小 + 饱和）：画布 = 金字塔下一层（尺寸 uAux），uMembrane = 上一层（尺寸 uSrcLimit.xy）。
//     每个像素读上一层对应的 2×2 纹素（奇数边时最后一列 / 行钳到边上，重复读一次），预乘值求平均
//     得 (rgb, a)，输出预乘 (c·a', a')，c = rgb / a，a' = min(1, 4a)：块里有一个已知像素就算已知，
//     颜色 = 已知像素的平均。
//     不饱和时权重随层级被平均稀释，长笔画内部的颜色几乎全来自很粗的层（大范围的平均），跨过不同
//     颜色的区域时发灰（5c 手测 C4）。
// 宽版（core/wide.frag）的画布不能混：权重只有 0 和 1，推照旧；应用输出 (clamp(M_T + D′), 1)，另一个 pass
// （core/wide_mix.frag）按 a 混；拉是模式 5：画布 = 本层（uMembrane，尺寸 uAux），权重是 1 的地方是它自己，别处是上一层
// （uSourceMembrane，尺寸 uSrcLimit.xy）放大 2 倍的双线性。
//
// 坐标（阶段 6 子步骤 d）：模式 2 的画布坐标是**规范层的像素坐标**（整层渲染时画布就是整层；按区域渲染
// 的笔画补丁把画布平移到补丁的左上角，FlutterFragCoord 不变）；模式 0 / 1 / 3 / 4 的画布是修复 frame /
// 金字塔层，与画在哪里无关。所以同一个像素无论画在哪张画布上，shader 拿到的浮点输入都相同、结果逐位
// 相同。段输入在小数位置（偏移是小数），双线性自己做：下标和权重按层的像素坐标算，再按纹素中心取 4 个
// 纹素；输入纹理只是层里的一块（uInRect），换一块纹理不改变下标和权重。
//
// 输入
//   uInput          段输入（sRGB 编码，预乘 alpha = 1）在层里 uInRect 那一块。Dart 侧用 FilterQuality.none
//                   绑定
//   uCoverage       这一笔的覆盖率（预乘白色，读 .a），在段画布的 uCovFrame 矩形里
//   uMembrane       模式 1 / 3：金字塔层；模式 2：拉回到修复 frame 的 M_T（不透明）
//   uSourceMembrane 模式 2：M_S（不透明），覆盖与 uCovFrame 相同的局部 uv
//   uOffset         x, y = 取样偏移（段画布像素，源 = 目标 + 偏移）；z = opacity；w = 模式
//   uCovFrame       覆盖率 / 膜在段画布上的位置：left, top, width, height
//   uSrcLimit       模式 2：有效源图在段画布上的范围：left, top, right, bottom；模式 3：xy = 上一层尺寸
//   uInRect         uInput 在层里占的像素矩形：x, y = 左上角的下标，z, w = 尺寸。要包住这一笔的读取区域
//                   （readFootprint）；读到它外面时钳到纹理边上
//   uValidRect      层的范围（像素）：left, top, right, bottom。段输入的取样位置钳到它的纹素中心之间（与整层
//                   渲染时 sampler 的钳边相同）
//   uAux            模式 1 / 3：画布尺寸；模式 2：x = 色度限幅 k（sRGB 编码值的单位）
//
// 坐标约定：像素 (i, j) 覆盖 [i, i+1)，中心 (i+0.5, j+0.5)。FlutterFragCoord 在 Impeller 上是插值出来的，
// 先吸附到 floor(p) + 0.5（§3.5.22）。
// 颜色空间：膜插值、D、限幅都在 **sRGB 编码值**上做；亮度 = sRGB 编码值的 BT.709 加权和（与 v1
//   修复画笔、范围蒙版的约定相同），色度 = 三个通道各减去亮度；结果钳到 [0, 1]。
// 保护：尺寸下限 1；段输入的取样位置钳到层的纹素中心之间、纹素下标钳到纹理内；其余纹理坐标钳到纹素中心
//   范围内；归一化 / 饱和时 a 下限 1/255；色度长度下限
//   1e-6 再除；k 钳到 ≥ 0；所有输出钳到 [0, 1]。

#include <flutter/runtime_effect.glsl>

precision highp float;

uniform vec4 uOffset;
uniform vec4 uCovFrame;
uniform vec4 uSrcLimit;
uniform vec4 uInRect;
uniform vec4 uValidRect;
uniform vec2 uAux;

uniform sampler2D uInput;
uniform sampler2D uCoverage;
uniform sampler2D uMembrane;
uniform sampler2D uSourceMembrane;

out vec4 fragColor;

#ifdef WIDE
#include "../core/wide.frag"
#define MEMBRANE(tex) TEXEL(tex, fc - 0.5 - uCovFrame.xy, frameSize)
#else
const float TOP = 1.0;
#define TEXEL(tex, t, tsz) texture(tex, ((t) + 0.5) / (tsz)).rgb
#define MEMBRANE(tex) texture(tex, local).rgb
#endif

vec3 fetchTexel(vec2 idx) {
    vec2 tsz = max(uInRect.zw, vec2(1.0));
    vec2 t = clamp(idx - uInRect.xy, vec2(0.0), tsz - vec2(1.0));
    return TEXEL(uInput, t, tsz);
}

// 段输入在层的像素位置 p 处的双线性插值（位置先钳到层的纹素中心之间）
vec3 sampleInput(vec2 p) {
    vec2 lo = uValidRect.xy + 0.5;
    vec2 hi = max(uValidRect.zw - 0.5, lo);
    vec2 u = clamp(p, lo, hi) - 0.5;
    vec2 i0 = floor(u);
    vec2 f = u - i0;
    vec2 i1 = min(i0 + 1.0, max(uValidRect.zw - 1.0, uValidRect.xy));
    vec3 t00 = fetchTexel(i0);
    vec3 t10 = fetchTexel(vec2(i1.x, i0.y));
    vec3 t01 = fetchTexel(vec2(i0.x, i1.y));
    vec3 t11 = fetchTexel(i1);
    return clamp(mix(mix(t00, t10, f.x), mix(t01, t11, f.x), f.y), 0.0, TOP);
}

float luma(vec3 c) {
    return dot(c, vec3(0.2126, 0.7152, 0.0722));
}

bool sourceValid(vec2 s) {
    return s.x >= uSrcLimit.x && s.y >= uSrcLimit.y && s.x <= uSrcLimit.z && s.y <= uSrcLimit.w;
}

#ifdef WIDE
vec3 membraneTexel(vec2 t, vec2 size) {
    return TEXEL(uSourceMembrane, clamp(t, vec2(0.0), size - vec2(1.0)), size);
}
#endif

void main() {
    vec2 fc = floor(FlutterFragCoord().xy) + 0.5;
    float mode = uOffset.w;

#ifdef WIDE
    if (mode > 4.5) {
        vec2 size = max(uAux, vec2(1.0));
        if (texture(uMembrane, fc / size).a > 0.5) {
            fragColor = vec4(quantize8(TEXEL(uMembrane, fc - 0.5, size), vec2(0.0)), 1.0);
            return;
        }
        vec2 coarse = max(uSrcLimit.xy, vec2(1.0));
        vec2 u = fc * 0.5 - 0.5;
        vec2 i = floor(u);
        vec2 f = u - i;
        vec3 above = mix(membraneTexel(i, coarse), membraneTexel(i + vec2(1.0, 0.0), coarse), f.x);
        vec3 below = mix(membraneTexel(i + vec2(0.0, 1.0), coarse), membraneTexel(i + 1.0, coarse), f.x);
        fragColor = vec4(quantize8(mix(above, below, f.y), vec2(0.0)), 1.0);
        return;
    }
#endif
    if (mode < 0.5 || mode > 3.5) {
        // 边界：fc 是修复 frame 里的像素；模式 4 取源（平移 offset）
        vec2 frameSize = max(uCovFrame.zw, vec2(1.0));
        float cov = texture(uCoverage, fc / frameSize).a;
        float w = cov < 0.5 / 255.0 ? 1.0 : 0.0;
        vec2 at = fc + uCovFrame.xy;
        if (mode > 3.5) at += uOffset.xy;
        vec3 x = sampleInput(at);
#ifdef WIDE
        x = quantize8(x, vec2(0.0));
#endif
        fragColor = vec4(x * w, w);
        return;
    }

    if (mode > 2.5) {
        // 推：上一层 2×2 纹素的预乘平均，再饱和 a' = min(1, 4a)
        vec2 fine = max(uSrcLimit.xy, vec2(1.0));
        vec2 base = floor(fc) * 2.0 + vec2(0.5);
        vec4 m = vec4(0.0);
        for (int dy = 0; dy < 2; dy++) {
            for (int dx = 0; dx < 2; dx++) {
                vec2 t = min(base + vec2(float(dx), float(dy)), fine - vec2(0.5));
#ifdef WIDE
                float known = texture(uMembrane, t / fine).a;
                m += vec4(TEXEL(uMembrane, t - 0.5, fine) * known, known);
#else
                m += texture(uMembrane, t / fine);
#endif
            }
        }
        m *= 0.25;
        if (m.a < 0.5 / 255.0) {
            fragColor = vec4(0.0);
            return;
        }
        vec3 c = clamp(m.rgb / max(m.a, 1.0 / 255.0), 0.0, TOP);
        float a2 = min(1.0, 4.0 * m.a);
#ifdef WIDE
        c = quantize8(c, vec2(0.0));
#endif
        fragColor = vec4(c * a2, a2);
        return;
    }

    if (mode < 1.5) {
        vec4 m = texture(uMembrane, fc / max(uAux, vec2(1.0)));
#ifdef WIDE
        vec2 size = max(uAux, vec2(1.0));
        vec3 c = quantize8(m.a > 0.5 ? TEXEL(uMembrane, fc - 0.5, size) : vec3(0.5), vec2(0.0));
#else
        vec3 c = m.a > 0.5 / 255.0 ? clamp(m.rgb / max(m.a, 1.0 / 255.0), 0.0, 1.0) : vec3(0.5);
#endif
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
    vec3 d = vec3(0.0);
    if (sourceValid(s)) {
        d = sampleInput(s) - clamp(MEMBRANE(uSourceMembrane), 0.0, TOP);
        float dl = luma(d);
        vec3 dc = d - vec3(dl);
        float len = length(dc);
        float k = max(uAux.x, 0.0);
        if (len > k) dc *= k / max(len, 1e-6);
        d = vec3(dl) + dc;
    }
    vec3 mt = clamp(MEMBRANE(uMembrane), 0.0, TOP);
    vec3 healed = clamp(mt + d, 0.0, TOP);
#ifdef WIDE
    fragColor = vec4(quantize8(healed, vec2(0.0)), 1.0);
#else
    fragColor = vec4(healed * a, a);
#endif
}
