// mask_compose.frag —— 局部调整的蒙版组件按顺序组合（§3.1.4 MaskOp、§3.1.6 MaskCompose / AnalyticMask）
//
// 每个组件一次 pass：c ← op(cPrev, o·x)，o = 组件 opacity，x = 组件覆盖率：
//   add       c = cPrev + (1 − cPrev)·o·x
//   subtract  c = cPrev·(1 − o·x)
//   intersect c = cPrev·(1 − o + o·x)        （o = 0 时不改变 cPrev）
// 最后一个组件的 pass 再做反相和数量：c ← (invert ? 1 − c : c)·amount。
//
// 输入
//   uOp       x = op（0 add / 1 subtract / 2 intersect）；y = opacity；z = 有没有 cPrev（第一个组件
//             为 0，cPrev = 0）；w = x 的来源（0 = uComp 纹理；1 = 线性渐变；2 = 径向渐变）
//   uFinal    x = 是否最后一个组件；y = amount；z = invert（> 0.5）
//   uOutput   x, y = 这次绘制区域左上角在 L0 输出空间的位置；z = 1 个 LOD 像素 = 几个 L0 像素（2^k）
//   uAnalyticA / uAnalyticB  解析形状，都在 L0 输出像素里（锚点已由 GeometryChain 前向映射）：
//             线性：A = (s'.x, s'.y, e'.x, e'.y)，t = dot(p − s', e' − s') / ‖e' − s'‖²，x = smoothstep(0, 1, t)
//             径向：A = (c'.x, c'.y, rx', ry')，B = (θ', feather, inverted, 0)；
//                   d = (lx/rx')² + (ly/ry')²（椭圆局部坐标），x = 1 − smoothstep(1 − feather, 1, d)，
//                   inverted 时取补
//   uSize     输出画布尺寸（像素）
//   uPrev / uComp  预乘白色的覆盖率（读 .a），与输出同尺寸。不用的那个也必须绑定（绑任意图）
// 输出      预乘白色 (c, c, c, c)
//
// 坐标约定：输出像素中心 = FlutterFragCoord（S1）；L0 位置 p = 像素中心·2^k + 原点。画布是输出层的整层
// 或其中一个矩形（tile），不缩放；像素中心先吸附到 floor(p) + 0.5（Impeller 上 FlutterFragCoord 差几个
// 浮点末位，§3.5.22），之后的乘加都是精确的，同一个像素在整层和在 tile 里得到同一个 p。
// uPrev / uComp 按最近邻读，不受那几个末位影响。
// 颜色空间：只有覆盖率（线性 0..1），不涉及颜色。
// 保护：‖e' − s'‖² → 0 时 x = 0（与 v1 相同）；rx'、ry' 下限 1e-3 px；feather → 0 时硬边，
//       不调用两端相等的 smoothstep；所有覆盖率钳到 [0, 1]。

#include <flutter/runtime_effect.glsl>

precision highp float;

uniform vec4 uAnalyticA;
uniform vec4 uAnalyticB;
uniform vec4 uOutput;
uniform vec4 uOp;
uniform vec4 uFinal;
uniform vec2 uSize;

uniform sampler2D uPrev;
uniform sampler2D uComp;

out vec4 fragColor;

float linearMask(vec2 p) {
    vec2 s = uAnalyticA.xy;
    vec2 dir = uAnalyticA.zw - s;
    float lenSq = dot(dir, dir);
    if (lenSq < 1e-12) return 0.0;
    return smoothstep(0.0, 1.0, dot(p - s, dir) / lenSq);
}

float radialMask(vec2 p) {
    vec2 local = p - uAnalyticA.xy;
    float cs = cos(-uAnalyticB.x);
    float sn = sin(-uAnalyticB.x);
    local = vec2(cs * local.x - sn * local.y, sn * local.x + cs * local.y);
    float rx = max(uAnalyticA.z, 1e-3);
    float ry = max(uAnalyticA.w, 1e-3);
    float d = (local.x * local.x) / (rx * rx) + (local.y * local.y) / (ry * ry);
    float feather = clamp(uAnalyticB.y, 0.0, 1.0);
    float inside = feather < 1e-6 ? step(d, 1.0) : 1.0 - smoothstep(1.0 - feather, 1.0, d);
    return uAnalyticB.z > 0.5 ? 1.0 - inside : inside;
}

void main() {
    vec2 fc = floor(FlutterFragCoord().xy) + 0.5;
    vec2 uv = fc / max(uSize, vec2(1.0));
    vec2 p = fc * uOutput.z + uOutput.xy;

    float x;
    if (uOp.w < 0.5) {
        x = texture(uComp, uv).a;
    } else if (uOp.w < 1.5) {
        x = linearMask(p);
    } else {
        x = radialMask(p);
    }
    x = clamp(x, 0.0, 1.0) * clamp(uOp.y, 0.0, 1.0);

    float prev = uOp.z > 0.5 ? clamp(texture(uPrev, uv).a, 0.0, 1.0) : 0.0;
    float c;
    if (uOp.x < 0.5) {
        c = prev + (1.0 - prev) * x;
    } else if (uOp.x < 1.5) {
        c = prev * (1.0 - x);
    } else {
        c = prev * (1.0 - clamp(uOp.y, 0.0, 1.0) + x);
    }

    if (uFinal.x > 0.5) {
        if (uFinal.z > 0.5) c = 1.0 - c;
        c *= clamp(uFinal.y, 0.0, 1.0);
    }
    c = clamp(c, 0.0, 1.0);
    fragColor = vec4(c);
}
