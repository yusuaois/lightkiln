// clone.frag —— 仿制笔画（§3.1.8：out = mix(out, in(p + offset), cov·opacity)）
//
// 在修饰层的画布上用 srcOver 画「in(p + offset) 预乘 a」，a = cov·opacity，一笔一次 draw。
//
// 画布上的坐标是**规范层的像素坐标**：整层渲染时画布就是整层；按区域渲染时（阶段 6 子步骤 d 的笔画补丁）
// Dart 把画布平移到补丁的左上角，FlutterFragCoord 不变。所以同一个像素无论画在哪张画布上，shader 拿到的
// 浮点输入都相同、结果逐位相同。源在小数位置（偏移是小数），双线性自己做：下标和权重按层的像素坐标算，
// 再按纹素中心取 4 个纹素；输入纹理只是层里的一块（uInRect），换一块纹理不改变下标和权重。
//
// 输入
//   uInput     段输入（sRGB 编码，预乘 alpha = 1）在层里 uInRect 那一块。Dart 侧用 FilterQuality.none 绑定
//   uCoverage  这一笔的覆盖率（预乘白色，读 .a），放在层的 uCovFrame 矩形里（FilterQuality.none）
//   uOffset    x, y = 取样偏移（层的像素：源 = 目标 + 偏移）；z = opacity；w 未用
//   uCovFrame  覆盖率图在层里的位置：left, top, width, height（像素）
//   uSrcLimit  有效源图在层里的范围：left, top, right, bottom（像素）；取样点落在外面时这个像素不改（a = 0），
//              与 v1 的「源在图外就跳过」相同
//   uInRect    uInput 在层里占的像素矩形：x, y = 左上角的下标，z, w = 尺寸（= uInput 的像素尺寸）。要包住
//              这一笔的读取区域（readFootprint）；读到它外面时钳到纹理边上
//   uValidRect 层的范围（像素）：left, top, right, bottom。取样位置钳到它的纹素中心之间（与整层渲染时
//              sampler 的钳边相同）
// 输出      预乘 (rgb·a, a)。宽版（core/wide.frag）：不混，画了的地方是 (rgb, 1)，别处全 0，另一个 pass
//           （core/wide_mix.frag）按 a 混
//
// 坐标约定：像素 (i, j) 覆盖 [i, i+1)，中心 (i+0.5, j+0.5)。FlutterFragCoord 在 Impeller 上是插值出来的，
// 先吸附到 floor(p) + 0.5（§3.5.22）。
// 颜色空间：直接复制 sRGB 编码值（双线性在编码值上，与原来 sampler 的双线性相同），不做颜色运算。
// 保护：尺寸下限 1；取样位置钳到层的纹素中心之间，纹素下标钳到纹理内；覆盖率、opacity 钳到 [0, 1]。

#include <flutter/runtime_effect.glsl>

precision highp float;

uniform vec4 uOffset;
uniform vec4 uCovFrame;
uniform vec4 uSrcLimit;
uniform vec4 uInRect;
uniform vec4 uValidRect;

uniform sampler2D uInput;
uniform sampler2D uCoverage;

out vec4 fragColor;

#ifdef WIDE
#include "../core/wide.frag"
#else
const float TOP = 1.0;
#define TEXEL(tex, t, tsz) texture(tex, ((t) + 0.5) / (tsz)).rgb
#endif

vec3 fetchTexel(vec2 idx) {
    vec2 tsz = max(uInRect.zw, vec2(1.0));
    vec2 t = clamp(idx - uInRect.xy, vec2(0.0), tsz - vec2(1.0));
    return TEXEL(uInput, t, tsz);
}

// 层的像素位置 p 处的双线性插值（位置先钳到层的纹素中心之间）
vec3 sampleLayer(vec2 p) {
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
    return mix(mix(t00, t10, f.x), mix(t01, t11, f.x), f.y);
}

void main() {
    vec2 p = floor(FlutterFragCoord().xy) + 0.5;
    vec2 covUv = (p - uCovFrame.xy) / max(uCovFrame.zw, vec2(1.0));
    float cov = clamp(texture(uCoverage, covUv).a, 0.0, 1.0);
    vec2 s = p + uOffset.xy;
    bool inside = s.x >= uSrcLimit.x && s.y >= uSrcLimit.y && s.x <= uSrcLimit.z && s.y <= uSrcLimit.w;
    float a = inside ? cov * clamp(uOffset.z, 0.0, 1.0) : 0.0;
    if (a <= 0.0) {
        fragColor = vec4(0.0);
        return;
    }
    vec3 src = clamp(sampleLayer(s), 0.0, TOP);
#ifdef WIDE
    fragColor = vec4(quantize8(src, vec2(0.0)), 1.0);
#else
    fragColor = vec4(src * a, a);
#endif
}
