// dab_coverage.frag —— 统一光栅化器的一块笔画（§3.1.7、§3.5.11 第 1 条）
//
// 一笔是一条折线（输入点直接作为顶点，不按间距重采样）。每次 draw 最多 32 个点（31 段），
// 相邻两块共用一个端点，所以每段只属于一块。一笔的覆盖率
//
//     c = min(fMax, 1 − (1 − flow)^F)
//
//   fMax = 笔尖衰减曲线在「到折线的距离」处的值（mode 0，块之间用 lighten = max 合成）。
//          flow = 1 时 c = fMax，直线笔画的横截面就是笔尖曲线，与点的疏密、LOD 无关。
//   F    = 沿折线对笔尖曲线做弧长积分 / L_ref（L_ref = 0.25·直径 = 0.5·R），两端各加半个
//          L_ref 的端帽（单击时 F = f(d)）。mode 1 输出 1 − (1 − flow)^F_块，块之间用
//          screen（1 − ∏(1 − a)）合成，等价于把各块的 F 相加。积分是解析的：硬核部分是弦长，
//          软边部分用 4 点 Gauss–Legendre，所以 F 与点的疏密无关；同一笔里来回涂抹 F 变大，
//          c 逐渐加深，但不超过 fMax。
//   两者在 Dart 侧用 darken（min）合成，再把灰度换成预乘白色的 alpha（见 stroke_rasterizer.dart）。
//
// 输入
//   uPts[i]    第 i 个点：x, y（画布像素 = 覆盖率 frame 的 LOD 像素，原点在 frame 左上角），
//              R（这一点的半径，LOD 像素，已含压力映射），ln(1 − flow_i)（≤ 0；flow = 1 时 Dart
//              传 −30）
//   uGroups[g] 第 g 组线段（点 4g … 4g + 4，即线段 4g … 4g + 3）的外包：minX, minY, maxX, maxY
//              （画布像素，已按组里每个点的 R + 抗锯齿宽度外扩）。像素在外包之外时这一组的线段对
//              fMax 和 F 都没有贡献（笔尖在 R + 抗锯齿宽度 / 2 之外为 0），整组跳过
//   uTip       x = 硬度 0..1；y = 抗锯齿宽度（LOD 像素，软边宽度不足它时按它展开，0.5 等值线不动）；
//              z = 模式（0 = fMax，1 = 1 − (1 − flow)^F）
//   uInfo      x = 点数（1..32）；y = 第一个点是这一笔的起点（1）或块之间的接缝（0）；
//              z = 最后一个点是这一笔的终点（1）或接缝（0）；w = 这一块所有点的 R 相同（1）时，
//              fMax 模式只求到折线的最短距离、最后算一次笔尖曲线（笔尖曲线随距离单调，结果相同）
// 输出      不透明灰度 (v, v, v, 1)：v = fMax 或 1 − (1 − flow)^F_块
//
// 坐标约定：FlutterFragCoord 是画布像素中心（S1）。
// 颜色空间：不涉及颜色，只有覆盖率（线性 0..1）。
// 保护：段长 → 0 时退化成点；R、L_ref 有下限；smoothstep 两端相等时走分支，不调用；
//       sqrt 的参数先钳到 ≥ 0；点数钳到 [0, 32]。

#include <flutter/runtime_effect.glsl>

precision highp float;

uniform vec4 uPts[32];
uniform vec4 uGroups[8];
uniform vec4 uTip;
uniform vec4 uInfo;

out vec4 fragColor;

const int MAX_PTS = 32;
const int MAX_GROUPS = 8;   // 每组 4 段：8 组覆盖 31 段
const int GROUP_SEGS = 4;

// 笔尖衰减的内外边：(inner, outer)。全系统唯一的衰减曲线：d ≤ inner 为 1，到 outer 之间 smoothstep
vec2 tipEdges(float radius) {
    float r = max(radius, 1e-4);
    float h = clamp(uTip.x, 0.0, 1.0);
    float w = (1.0 - h) * r;
    float e = max(0.0, uTip.y - w) * 0.5;
    return vec2(max(r - w - e, 0.0), r + e);
}

float tipF(float d, vec2 io) {
    if (d <= io.x) return 1.0;
    if (d >= io.y) return 0.0;
    return 1.0 - smoothstep(io.x, io.y, d);
}

// ∫ f(√(h² + u²)) du，u ∈ [lo, hi]（区间内只有软边，被积函数光滑）
float ringIntegral(float lo, float hi, float h, vec2 io) {
    if (hi <= lo) return 0.0;
    float mid = 0.5 * (lo + hi);
    float hw = 0.5 * (hi - lo);
    float h2 = h * h;
    float u;
    float s = 0.0;
    u = mid - hw * 0.8611363116; s += 0.3478548451 * tipF(sqrt(h2 + u * u), io);
    u = mid - hw * 0.3399810436; s += 0.6521451549 * tipF(sqrt(h2 + u * u), io);
    u = mid + hw * 0.3399810436; s += 0.6521451549 * tipF(sqrt(h2 + u * u), io);
    u = mid + hw * 0.8611363116; s += 0.3478548451 * tipF(sqrt(h2 + u * u), io);
    return s * hw;
}

// 线段 a→b 上 ∫ f(d(p, ·)) ds
float segmentIntegral(vec2 p, vec2 a, vec2 b, vec2 io) {
    vec2 ab = b - a;
    float len = length(ab);
    if (len < 1e-6) return 0.0;
    vec2 dir = ab / len;
    vec2 ap = p - a;
    float s0 = dot(ap, dir);
    float h = abs(ap.x * dir.y - ap.y * dir.x);
    if (h >= io.y) return 0.0;
    float u0 = -s0;
    float u1 = len - s0;
    float aOut = sqrt(max(io.y * io.y - h * h, 0.0));
    if (h < io.x) {
        float aIn = sqrt(max(io.x * io.x - h * h, 0.0));
        float core = max(0.0, min(u1, aIn) - max(u0, -aIn));
        return core
            + ringIntegral(max(u0, -aOut), min(u1, -aIn), h, io)
            + ringIntegral(max(u0, aIn), min(u1, aOut), h, io);
    }
    return ringIntegral(max(u0, -aOut), min(u1, aOut), h, io);
}

bool inGroup(vec2 p, vec4 b) {
    return p.x >= b.x && p.y >= b.y && p.x <= b.z && p.y <= b.w;
}

void main() {
    vec2 p = FlutterFragCoord().xy;
    int count = int(clamp(uInfo.x, 0.0, float(MAX_PTS)) + 0.5);
    bool accum = uTip.z > 0.5;
    bool sameRadius = uInfo.w > 0.5;

    float fMax = 0.0;
    float logT = 0.0; // Σ ln(1 − flow)·F，≤ 0

    if (count == 1) {
        vec4 a = uPts[0];
        vec2 io = tipEdges(a.z);
        float f = tipF(length(p - a.xy), io);
        fMax = f;
        // 单点：两个端帽各半个 L_ref → F = f
        logT = a.w * f * (uInfo.y + uInfo.z) * 0.5;
    } else {
        float minD2 = 1e30;
        for (int g = 0; g < MAX_GROUPS; g++) {
            if (g * GROUP_SEGS + 1 >= count) break;
            if (!inGroup(p, uGroups[g])) continue;
            for (int j = 0; j < GROUP_SEGS; j++) {
                // SkSL 只允许循环下标（及其与常量的组合）做数组下标
                if (g * GROUP_SEGS + j + 1 >= count) break;
                vec4 a = uPts[g * GROUP_SEGS + j];
                vec4 b = uPts[g * GROUP_SEGS + j + 1];
                vec2 ab = b.xy - a.xy;
                float l2 = dot(ab, ab);
                if (accum) {
                    float r = 0.5 * (a.z + b.z);
                    float lref = max(0.5 * r, 1e-3);
                    logT += 0.5 * (a.w + b.w) * segmentIntegral(p, a.xy, b.xy, tipEdges(r)) / lref;
                } else {
                    float t = l2 > 1e-12 ? clamp(dot(p - a.xy, ab) / l2, 0.0, 1.0) : 0.0;
                    vec2 d = p - (a.xy + ab * t);
                    if (sameRadius) {
                        minD2 = min(minD2, dot(d, d));
                    } else {
                        fMax = max(fMax, tipF(length(d), tipEdges(mix(a.z, b.z, t))));
                    }
                }
            }
        }
        if (!accum && sameRadius) {
            fMax = minD2 < 1e29 ? tipF(sqrt(max(minD2, 0.0)), tipEdges(uPts[0].z)) : 0.0;
        }
        if (accum) {
            // 端帽：每个真正的端点加半个 L_ref 的沉积（F += 0.5·f(d)）。SkSL 不能用 count − 1 做下标，
            // 最后一个点用一个只取值的短循环拿到
            vec4 first = uPts[0];
            logT += uInfo.y * first.w * 0.5 * tipF(length(p - first.xy), tipEdges(first.z));
            vec4 last = uPts[0];
            for (int i = 1; i < MAX_PTS; i++) {
                if (i >= count) break;
                last = uPts[i];
            }
            logT += uInfo.z * last.w * 0.5 * tipF(length(p - last.xy), tipEdges(last.z));
        }
    }

    float v = accum ? 1.0 - exp(min(logT, 0.0)) : fMax;
    v = clamp(v, 0.0, 1.0);
    fragColor = vec4(v, v, v, 1.0);
}
