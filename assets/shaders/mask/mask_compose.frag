// mask_compose.frag —— 一个局部调整的蒙版：组件按顺序折叠成覆盖率（§3.1.4 MaskOp、§3.1.6 MaskCompose）
//
// 一个 pass 折叠最多 8 个组件（其中最多 3 个带纹理的）：c 从 0 开始，逐个组件 c ← op(c, o·x)，
// o = 组件的不透明度，x = 组件的覆盖率：
//   add       c = c + (1 − c)·o·x
//   subtract  c = c·(1 − o·x)
//   intersect c = c·(1 − o + o·x)        （o = 0 时不改变 c）
// 最后 c ← (invert ? 1 − c : c)·amount。折叠全程是浮点，只有带纹理的组件的 x 是 8 位的。
//
// 这个 shader 把折叠的结果画成蒙版（蒙版显示 `Tap.mask`；组件超过一个 pass 的容量时前面几组的中间结果）。
// 出效果时不经过它：`local_apply.frag` 里是**同一段折叠代码**（下面两行标记之间，architecture test 核对逐字相同），
// 直接拿折叠的结果去混合，没有「组合好的蒙版」这张 8 位的图（阶段 6 子步骤 i，shader 审计 P2）。
//
// 输入
//   uMask     x = 组件个数（0..8）；y = amount；z = invert（> 0.5）。中间结果的 pass 传 amount = 1、invert = 0
//   uCompOp[i]  x = op（0 add / 1 subtract / 2 intersect）；y = 不透明度；z = x 的来源：0 / 1 / 2 = uCov0 / uCov1 /
//             uCov2 的 alpha（画笔、栅格组件 warp 到输出空间的覆盖率，或前一组折叠的中间结果：它按 add、不透明度 1
//             进来，c = 0 + (1 − 0)·P = P）；3 = 线性渐变；4 = 径向渐变；5 = 明亮度范围；6 = 颜色范围
//   uCompA[i] / uCompB[i]  解析形状，都在 L0 输出像素里（锚点已由 GeometryChain 前向映射）：
//             线性：A = (s'.x, s'.y, e'.x, e'.y)，t = dot(p − s', e' − s') / ‖e' − s'‖²，x = smoothstep(0, 1, t)
//             径向：A = (c'.x, c'.y, rx', ry')，B = (cos(−θ'), sin(−θ'), feather, inverted)——旋转的 cos / sin 在 Dart 里
//                   算好（出效果时每个 pass 的每个像素都要求一次值，不在这里算三角函数）；
//                   d = (lx/rx')² + (ly/ry')²（椭圆局部坐标），x = 1 − smoothstep(1 − feather, 1, d)，inverted 时取补
//             明亮度范围：A = (曲线：0 shadows / 1 midtones / 2 highlights / 3 自定义；lo；hi；feather)，
//                   曲线与 v1 `dodge_burn.frag` 的范围蒙版逐项相同（迁移来的减淡 / 加深按它求交）：
//                   shadows 1 − smoothstep(0, 0.75, lum)；midtones smoothstep(0, 0.5, lum)·(1 − smoothstep(0.5, 1, lum))；
//                   highlights smoothstep(0.25, 1, lum)；
//                   自定义 smoothstep(lo − feather, lo, lum)·(1 − smoothstep(hi, hi + feather, lum))
//             颜色范围：A = (阈值 t；1 / 羽化 f；明暗的权重 w；跟着明暗缩放多少 λ)，B.x = 哪一种距离（0 srgb / 1 ycc），
//                   d = 到最近一个颜色的距离（见 colorDistance），k = clamp((d − t)·(1/f), 0, 1)，x = 1 − k²(3 − 2k)
//   uColorX[i] / uColorU[i] / uColorV[i] / uColorR[i]  第 i 项是颜色范围时：它的四个颜色的 X、u、v 和 1 / max(X, 0.02)，
//             一个 vec4 放四个颜色的同一个分量；不够四个时用第一个补满。别的项是 0
//   uOutput   x, y = 这次绘制区域左上角在 L0 输出空间的位置；z = 1 个 LOD 像素 = 几个 L0 像素（2^k）
//   uSize     输出画布尺寸（像素）
//   uCov0..2  预乘白色的覆盖率（读 .a），与输出同尺寸；FilterQuality.none。不用的也必须绑定（绑任意图）
//   uDeveloped  调色之后的图（Tap.developed：sRGB 编码，预乘 alpha = 1），与输出同尺寸；明亮度范围、颜色范围读它。
//             没有这两种组件时绑任意图
// 输出      预乘白色 (c, c, c, c)
//
// 坐标约定：输出像素中心 = FlutterFragCoord（S1）；L0 位置 p = 像素中心·2^k + 原点。画布是输出层的整层
// 或其中一个矩形（tile），不缩放；像素中心先吸附到 floor(p) + 0.5（Impeller 上 FlutterFragCoord 差几个
// 浮点末位，§3.5.22），之后的乘加都是精确的，同一个像素在整层和在 tile 里得到同一个 p。纹理按最近邻读，
// 不受那几个末位影响。
// 颜色空间：覆盖率是线性的 0..1；明亮度范围的 lum = **sRGB 编码值**的 BT.709 加权和（与 v1 相同，不先转线性）。
// 保护：‖e' − s'‖² → 0 时 x = 0（与 v1 相同）；rx'、ry' 下限 1e-3 px；feather → 0 时硬边，不调用两端相等的
//       smoothstep；颜色范围的 1/f、1 / max(X, 0.02) 都由 Dart 算好，这里没有两个 uniform 之间的除法，d² 先钳到 ≥ 0
//       再开方；所有覆盖率钳到 [0, 1]；循环上限是常量 8。

#include <flutter/runtime_effect.glsl>

precision highp float;

uniform vec4 uOutput;
uniform vec4 uMask;
uniform vec4 uCompOp[8];
uniform vec4 uCompA[8];
uniform vec4 uCompB[8];
uniform vec4 uColorX[8];
uniform vec4 uColorU[8];
uniform vec4 uColorV[8];
uniform vec4 uColorR[8];
uniform vec2 uSize;

uniform sampler2D uCov0;
uniform sampler2D uCov1;
uniform sampler2D uCov2;
uniform sampler2D uDeveloped;

out vec4 fragColor;

// ---- 颜色的距离：mask_compose.frag、local_apply.frag 与 history_apply.frag 逐字相同（architecture test 核对），
// Dart 侧是 lib/core/color/color_distance.dart ----
// 颜色范围：像素和取的颜色都换成明暗 X 和颜色 (u, v)，再比。metric < 0.5（srgb）：X、u、v = R、G、B 各除以 √3；
// 否则（ycc）：X = BT.709 的亮度，u = (B − X) / 1.8556，v = (R − X) / 1.5748，都在 sRGB 编码值上算。
// 一次比四个颜色（一个 vec4 是四个颜色的同一个分量），取最近的；r = 1 / max(X, 0.02)，在 Dart 里算好：
//   g = 1 + λ·(Xp·r − 1)，d² = w·(Xp − X)² + (up − g·u)² + (vp − g·v)²
vec3 colorFeature(vec3 srgb, float metric) {
    vec3 c = clamp(srgb, 0.0, 1.0);
    if (metric < 0.5) return c * 0.57735026918962576;
    float x = dot(c, vec3(0.2126, 0.7152, 0.0722));
    return vec3(x, (c.b - x) * 0.53890925, (c.r - x) * 0.63500127);
}

float colorDistance(vec3 p, vec4 x, vec4 u, vec4 v, vec4 r, float w, float lambda) {
    vec4 g = vec4(1.0) + lambda * (p.x * r - vec4(1.0));
    vec4 dx = vec4(p.x) - x;
    vec4 du = vec4(p.y) - g * u;
    vec4 dv = vec4(p.z) - g * v;
    vec4 d2 = w * dx * dx + du * du + dv * dv;
    return sqrt(max(min(min(d2.x, d2.y), min(d2.z, d2.w)), 0.0));
}
// ---- 颜色的距离（结束） ----

// ---- 蒙版折叠：mask_compose.frag、local_apply.frag 与 history_apply.frag 逐字相同（architecture test 核对），
// Dart 侧是 lib/render/graph/v2/mask_fold.dart ----
const int MASK_COMPONENTS = 8;

float linearMask(vec2 p, vec4 a) {
    vec2 s = a.xy;
    vec2 dir = a.zw - s;
    float lenSq = dot(dir, dir);
    if (lenSq < 1e-12) return 0.0;
    return smoothstep(0.0, 1.0, dot(p - s, dir) / lenSq);
}

float radialMask(vec2 p, vec4 a, vec4 b) {
    vec2 local = p - a.xy;
    local = vec2(b.x * local.x - b.y * local.y, b.y * local.x + b.x * local.y);
    float rx = max(a.z, 1e-3);
    float ry = max(a.w, 1e-3);
    float d = (local.x * local.x) / (rx * rx) + (local.y * local.y) / (ry * ry);
    float feather = clamp(b.z, 0.0, 1.0);
    float inside = feather < 1e-6 ? step(d, 1.0) : 1.0 - smoothstep(1.0 - feather, 1.0, d);
    return b.w > 0.5 ? 1.0 - inside : inside;
}

float rangeEdgeUp(float lo, float hi, float x) {
    return hi - lo < 1e-6 ? step(hi, x) : smoothstep(lo, hi, x);
}

float rangeMask(vec3 developed, vec4 r) {
    float lum = dot(clamp(developed, 0.0, 1.0), vec3(0.2126, 0.7152, 0.0722));
    if (r.x < 0.5) return 1.0 - smoothstep(0.0, 0.75, lum);
    if (r.x < 1.5) return smoothstep(0.0, 0.5, lum) * (1.0 - smoothstep(0.5, 1.0, lum));
    if (r.x < 2.5) return smoothstep(0.25, 1.0, lum);
    float f = max(r.w, 0.0);
    return rangeEdgeUp(r.y - f, r.y, lum) * (1.0 - rangeEdgeUp(r.z, r.z + f, lum));
}

// p：这个像素的 L0 输出位置；uv：这个像素在各张输入纹理里的坐标（都与画布同尺寸）。
// 纹理只在用到的那一项里读：一个画笔组件的局部调整每个像素只读一张覆盖率（它的大部分像素覆盖率是 0，
// local_apply 在那里提前返回——三张覆盖率和调色之后的图都先读出来的话，这条最常走的路要多读三四次纹理，
// 手机上 1:1 改一次曝光 115 → 160 ms）。都按最近邻读、只有一级 mip，在分支里读没有导数的问题
float foldMask(vec2 p, vec2 uv) {
    float c = 0.0;
    for (int i = 0; i < MASK_COMPONENTS; i++) {
        if (float(i) >= uMask.x) break;
        vec4 op = uCompOp[i];
        float x;
        if (op.z < 0.5) {
            x = texture(uCov0, uv).a;
        } else if (op.z < 1.5) {
            x = texture(uCov1, uv).a;
        } else if (op.z < 2.5) {
            x = texture(uCov2, uv).a;
        } else if (op.z < 3.5) {
            x = linearMask(p, uCompA[i]);
        } else if (op.z < 4.5) {
            x = radialMask(p, uCompA[i], uCompB[i]);
        } else if (op.z < 5.5) {
            x = rangeMask(texture(uDeveloped, uv).rgb, uCompA[i]);
        } else {
            vec4 band = uCompA[i];
            vec3 f = colorFeature(texture(uDeveloped, uv).rgb, uCompB[i].x);
            float d = colorDistance(f, uColorX[i], uColorU[i], uColorV[i], uColorR[i], band.z, band.w);
            float k = clamp((d - band.x) * band.y, 0.0, 1.0);
            x = 1.0 - k * k * (3.0 - 2.0 * k);
        }
        float o = clamp(op.y, 0.0, 1.0);
        x = clamp(x, 0.0, 1.0) * o;
        if (op.x < 0.5) {
            c = c + (1.0 - c) * x;
        } else if (op.x < 1.5) {
            c = c * (1.0 - x);
        } else {
            c = c * (1.0 - o + x);
        }
        c = clamp(c, 0.0, 1.0);
    }
    if (uMask.z > 0.5) c = 1.0 - c;
    return clamp(c * clamp(uMask.y, 0.0, 1.0), 0.0, 1.0);
}
// ---- 蒙版折叠（结束） ----

void main() {
    vec2 fc = floor(FlutterFragCoord().xy) + 0.5;
    vec2 uv = fc / max(uSize, vec2(1.0));
    vec2 p = fc * uOutput.z + uOutput.xy;
    float c = foldMask(p, uv);
    fragColor = vec4(c);
}
