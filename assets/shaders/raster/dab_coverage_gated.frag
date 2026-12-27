// dab_coverage_gated.frag —— 带颜色门的笔画覆盖率（自动蒙版）：dab_coverage.frag 加上「每一段乘这一段的颜色门」
//
// 分块、块之间的合成、细线、模式 0 / 1、坐标约定都与 dab_coverage.frag 相同（说明在下面原样保留的那一段）。门：
//
//     gate(段) = 1 − t²(3 − 2t)，t = clamp(距离 / 容差, 0, 1)
//     距离 = |像素的颜色 − 这一段的参照色|（RGB，0..255）/ (255·√3)
//
//   像素的颜色 = uGuide 里这个像素自己的那个纹素（规范层，与覆盖率同一个像素网格，1:1）；画布上落在规范层之外的
//   像素取层边上的纹素。
//   一段的参照色 = 两个端点的参照色的平均；单击的那一个点、两个端帽用那个点自己的参照色。
//   每一段对 fMax 的贡献（笔尖值）和对 F 的贡献（沉积）都先乘这一段的门，再进 max / 求和：
//     fMax = max_段(笔尖值 · gate)，F = Σ_段(沉积 · gate)
//   门恒为 1 时每一步的算式与 dab_coverage.frag 相同（半径不变的块这里也逐段求笔尖值：笔尖曲线随距离单调，
//   与先求最短距离再算一次是同一个值）。
//
// 多出来的输入
//   uGuideRect   x, y = uGuide 左上角在画布上的位置（画布像素，整数）；z, w = 1 / 宽、1 / 高（Dart 里算好）
//   uGuideValid  规范层在画布上的范围：左、上、右、下（画布像素，整数）
//   uLastRef     这一笔终点的参照色 R, G, B（0..255）；只有 uChunk[k].z = 1 的那一块用它
//   uGuide       规范层的一块：sRGB 编码值，RGBA8，不透明（alpha = 1，预乘与否相同）。FilterQuality.none，与画布 1:1
//   uGate        x = 1 / 容差（Dart 里算好）
//   uRefs[i]     参照色：第 k 块的第 n 个点在第 k·8 + n / 4 个 vec4 的第 n mod 4 个分量，值 = R·65536 + G·256 + B
//                （0..255 的整数，float32 里是精确的）。比块数多一个元素（不读，只是让下标不越界）
//   一次 draw 最多 7 块（多出来的 uniform 放不下 8 块）
// 颜色空间：门在 sRGB 编码值上算；覆盖率是线性 0..1。
// 多出来的保护：读 uGuide 的坐标落在纹素中心（按最近邻读）、钳在图内；sqrt 的参数先钳到 ≥ 0；t 在 (0, 1) 之外走分支。
//
// ── 以下是 dab_coverage.frag 的说明 ──
// dab_coverage.frag —— 统一光栅化器：一次 draw 画一笔的若干块（§3.1.7、§3.5.11 第 1 条、§3.5.22）
//
// 一笔是一条折线（输入点直接作为顶点，不按间距重采样），按 32 个点（31 段）分块，相邻两块的首尾是
// 同一个点，所以每段只属于一块。一笔的覆盖率
//
//     c = min(fMax, 1 − (1 − flow)^F)
//
//   fMax = 笔尖衰减曲线在「到折线的距离」处的值。flow = 1 时 c = fMax，直线笔画的横截面就是笔尖
//          曲线，与点的疏密、LOD 无关。
//   F    = 沿折线对笔尖曲线做弧长积分 / L_ref（L_ref = 0.25·直径 = 0.5·R），两端各加半个 L_ref 的
//          端帽（单击时 F = f(d)）。积分是解析的：硬核部分是弦长，软边部分用 4 点 Gauss–Legendre，
//          所以 F 与点的疏密无关；同一笔里来回涂抹 F 变大，c 逐渐加深，但不超过 fMax。
//
// 细线：笔尖曲线横截面的面积是 A = R·(1 + 硬度)；A 不足抗锯齿宽度 aa（R < r* = aa / (1 + 硬度)）时，笔尖用 r* 处
// 的形状（内边 0、外边 aa），值乘 A / aa，面积仍是 A（按面积变淡，沿线均匀）。每一处按半径求笔尖的地方都按求值处
// 的半径判（单点、fMax、累积的每一段、端帽），A ≥ aa 的求值与没有这一条时逐位相同。累积里细的段 / 端帽按 r* 的
// 形状、L_ref = 0.5·r* 沉积，单独记（thinT、按 A / aa 加权的 thinK），每块先往加权的 k 插值、再与粗的 screen：
//   prev = aRun + (1 − e^thinT)·max(thinK / thinT − aRun, 0)；aRun ← q8(a + prev − a·prev)
// 半径不变的一笔因此 aRun = k × 同一笔在 r* 上的累积（多块、接力、来回涂都一样）。
//
// 块之间的合成在这个 shader 里做，不用混合模式（Impeller 上 lighten / screen / darken 每次 draw
// 0.9–3.9 ms，每个 saveLayer 约 6 ms，S10）：
//   fRun ← q8(max(fRun, fMax_块))                 （原来是块之间 lighten）
//   aRun ← q8(a + aRun − a·aRun)，a = 1 − (1 − flow)^F_块   （原来是块之间 screen；有细线的沉积时先插值，见上）
//   c    = min(fRun, aRun)                        （原来是 darken；全部点 flow = 1 时 c = fRun）
// q8 = 量化到 8 位。每块之后量化一次，是为了让结果与「一次 draw 画哪几块」无关（也与 6b 之前
// 逐块画进 8 位图层的结果相同）。一笔的块数超过 MAX_CHUNKS 时，Dart 把这一笔的外包分成互不重叠的
// 区域，每个区域一次 draw（模式 1），只带与它相交的块：别的块在那里的贡献恰好是 0，对 fRun / aRun
// 的那一步是恒等的。分到很小还超过 MAX_CHUNKS 的区域按组接力：前面的组把 (fRun, aRun) 写进一张
// 8 位的中间图（模式 0），后面的组从 uPrev 读回来接着算，最后一组用模式 1 画进覆盖率画布。
//
// 输入
//   uPts[i]      折线的点，第 k 块的第 n 个点在 k·32 + n（每块自己存 32 个点；一次 draw 里的块按笔画
//                里的顺序排，但不必相邻）：x, y（画布像素 = 覆盖率 frame 的 LOD 像素，原点在 frame
//                左上角），R（这一点的半径，LOD 像素，已含压力映射），ln(1 − flow_i)（≤ 0；flow = 1 时
//                Dart 传 −30）
//   uGroups[i]   第 k 块第 g 组线段（块内的点 4g … 4g + 4）的外包，在 k·8 + g：minX, minY, maxX, maxY
//                （画布像素，已按组里每个点的 R + 抗锯齿宽度外扩）。像素在外包之外时这一组的线段对
//                fMax 和 F 都没有贡献（笔尖在 max(R + 抗锯齿宽度 / 2, 抗锯齿宽度) 之外为 0，细线的形状宽到
//                抗锯齿宽度），整组跳过
//   uChunkBox[k] 第 k 块全部点的外包（同样的外扩）；像素在它之外时整块跳过（贡献恰好是 0）
//   uChunk[k]    x = 这一块的点数（1..32）；y = 第一个点是这一笔的起点（1）或块之间的接缝（0）；
//                z = 最后一个点是这一笔的终点（1）或接缝（0）；w = 这一块所有点的 R 相同（1）时，
//                fMax 只求到折线的最短距离、最后算一次笔尖曲线（笔尖曲线随距离单调，结果相同）
//   uLast        这一笔的终点（与 uPts 的元素同样的四个分量）；只有 uChunk[k].z = 1 的那一块用它
//   uTip         x = 硬度 0..1；y = 抗锯齿宽度 aa（LOD 像素，> 0；软边宽度不足它时按它展开，0.5 等值线不动；
//                笔尖面积不足它的是细线）；
//                z = 这一笔要不要算累积（1 = 有 flow < 1 的点；0 = 全部 flow = 1，c = fMax）；
//                w = 这一笔的不透明度 0..1（只在模式 1 用）
//   uOut         x = 这次 draw 里的块数（1..MAX_CHUNKS）；y = 模式（0 = 写中间图；1 = 写覆盖率）；
//                z = 有没有 uPrev（1 = 这个区域前面几组的块已经画进 uPrev）
//   uPrevRect    uPrev 在画布上的位置（接力的那个区域）：x, y = 左上角，z, w = 尺寸（画布像素，
//                整数）。像素在它之外时不读 uPrev（fRun = aRun = 0）
//   uPrev        这个区域前面几组的 (fRun, aRun)：R = fRun，G = aRun，8 位，线性数值（不是颜色，
//                不预乘）。FilterQuality.none，与画布像素 1:1。没有时也必须绑定（绑任意图）
// 输出
//   模式 0：(fRun, aRun, 0, 1)，调用方用 BlendMode.src 写进中间图。
//   模式 1：预乘白色 (a, a, a, a)，a = 不透明度 · c；调用方用 srcOver（paint）或 dstOut（erase）
//           合成进覆盖率画布（覆盖率只读 alpha）。
//
// 坐标约定：像素 (i, j) 覆盖 [i, i+1)；FlutterFragCoord 是画布像素中心（S1），画布平移过时是平移前
//           的坐标（中间图的画布平移到它那个区域的左上角，shader 里的坐标仍是覆盖率画布的像素）。
//           画布只做整数平移、不缩放，所以像素中心总是 (i + 0.5, j + 0.5)；main 里先把坐标吸附到
//           这个值：Impeller 上 FlutterFragCoord 是按三角形插值出来的，同一个像素在不同的 draw
//           （不同的三角形）里差几个浮点末位，不吸附的话结果会随「这次 draw 画的是哪个矩形」差 1 级
//           （2304FPN6DC：12 万像素里 1–3 个）。Skia 上本来就是精确的。
// 颜色空间：不涉及颜色，只有覆盖率（线性 0..1）。
// 保护：段长 → 0 时退化成点；R、L_ref 有下限；smoothstep 两端相等时走分支，不调用；sqrt 的参数先钳
//       到 ≥ 0；点数、块数钳到上限；读 uPrev 的坐标钳到纹素中心；输出钳到 [0, 1]。细线的除以 aa 只作为逐像素
//       量的因子（aa = 1 时是精确的）；thinK / thinT 只在 thinT < 0 时算，结果钳到 [0, 1]。

#include <flutter/runtime_effect.glsl>

precision highp float;

uniform vec4 uPts[224];
uniform vec4 uGroups[56];
uniform vec4 uChunkBox[7];
uniform vec4 uChunk[7];
uniform vec4 uLast;
uniform vec4 uTip;
uniform vec4 uOut;
uniform vec4 uPrevRect;
uniform vec4 uGate;
uniform vec4 uGuideRect;
uniform vec4 uGuideValid;
uniform vec4 uLastRef;
uniform vec4 uRefs[57];
uniform sampler2D uPrev;
uniform sampler2D uGuide;

out vec4 fragColor;

const int MAX_CHUNKS = 7;      // 一次 draw 最多的块数（Dart：kStrokeGatedChunksPerDraw）
const int CHUNK_PTS = 32;      // 一块的点数（Dart：kStrokeChunkPoints）；第 k 块的点从 k·32 开始
const int CHUNK_GROUPS = 8;    // 每组 4 段：8 组覆盖 31 段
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

// 笔尖曲线横截面的面积 R·(1 + 硬度)（LOD 像素）；不足 uTip.y 的是细线
float tipArea(float radius) {
    return max(radius, 0.0) * (1.0 + clamp(uTip.x, 0.0, 1.0));
}

// fMax 用的笔尖值：细线用 r* 处的形状 (0, aa)、乘 A / aa；否则就是笔尖曲线
float tipValue(float d, float radius) {
    float area = tipArea(radius);
    if (area < uTip.y) return tipF(d, vec2(0.0, uTip.y)) * area / uTip.y;
    return tipF(d, tipEdges(radius));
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

bool inBox(vec2 p, vec4 b) {
    return p.x >= b.x && p.y >= b.y && p.x <= b.z && p.y <= b.w;
}

// 量化到 8 位（与写进 8 位纹理时的取整相同：四舍五入）
float q8(float v) {
    return floor(clamp(v, 0.0, 1.0) * 255.0 + 0.5) / 255.0;
}

// 打包的参照色（R·65536 + G·256 + B）→ 0..255 的 RGB
vec3 unpackRef(float v) {
    float r = floor(v * 0.0000152587890625);
    float rest = v - r * 65536.0;
    float g = floor(rest * 0.00390625);
    return vec3(r, g, rest - g * 256.0);
}

// 颜色门：pc、ref 是 0..255 的 RGB
float gateOf(vec3 pc, vec3 ref) {
    vec3 d = pc - ref;
    // 距离 / (255·√3) / 容差
    float t = sqrt(max(dot(d, d), 0.0)) * 0.0022641187 * uGate.x;
    if (t <= 0.0) return 1.0;
    if (t >= 1.0) return 0.0;
    return 1.0 - t * t * (3.0 - 2.0 * t);
}

void main() {
    // 吸附到像素中心（见文件头的坐标约定）
    vec2 p = floor(FlutterFragCoord().xy) + 0.5;
    int chunks = int(clamp(uOut.x, 0.0, float(MAX_CHUNKS)) + 0.5);
    bool accum = uTip.z > 0.5;
    // 这个像素在规范层里的颜色（0..255 的整数值）；层外的像素取边上的纹素
    vec2 gq = clamp(p, uGuideValid.xy + 0.5, uGuideValid.zw - 0.5);
    vec2 guv = clamp((gq - uGuideRect.xy) * uGuideRect.zw, 0.5 * uGuideRect.zw, 1.0 - 0.5 * uGuideRect.zw);
    vec3 pc = floor(texture(uGuide, guv).rgb * 255.0 + 0.5);

    float fRun = 0.0; // 到目前为止各块 fMax 的最大值（8 位）
    float aRun = 0.0; // 到目前为止 1 − ∏(1 − a_块)（8 位）
    if (uOut.z > 0.5 && inBox(p, vec4(uPrevRect.xy, uPrevRect.xy + uPrevRect.zw))) {
        vec2 size = max(uPrevRect.zw, vec2(1.0));
        vec2 uv = clamp((p - uPrevRect.xy) / size, 0.5 / size, 1.0 - 0.5 / size);
        vec4 prev = texture(uPrev, uv);
        // 读回的 k / 255 再过一次 q8：与 shader 里量化出来的同一个 k 是同一个浮点数（纹理归一化和
        // 这里的除法可能差一个末位，乘上不透明度后正好落在取整边界上时会取到不同的一边）
        fRun = q8(prev.r);
        aRun = q8(prev.g);
    }

    for (int k = 0; k < MAX_CHUNKS; k++) {
        if (k >= chunks) break;
        if (!inBox(p, uChunkBox[k])) continue;
        vec4 info = uChunk[k];
        int count = int(clamp(info.x, 0.0, float(CHUNK_PTS)) + 0.5);
        bool sameRadius = info.w > 0.5;

        float fMax = 0.0;
        float logT = 0.0; // Σ ln(1 − flow)·F，≤ 0
        float thinT = 0.0; // 细线的那一份 Σ ln(1 − flow)·F（r* 的形状、L_ref = 0.5·r*），≤ 0
        float thinK = 0.0; // 同上、每一项乘 A / aa

        // SkSL 只允许循环下标（及其与常量的组合）做数组下标，所以下标都写成 k、g、j 的算式
        if (count == 1) {
            vec4 a = uPts[k * CHUNK_PTS];
            float area = tipArea(a.z);
            if (area < uTip.y) {
                float f = tipF(length(p - a.xy), vec2(0.0, uTip.y));
                fMax = f * area / uTip.y;
                float x = a.w * f * (info.y + info.z) * 0.5;
                thinT = x;
                thinK = x * area / uTip.y;
            } else {
                vec2 io = tipEdges(a.z);
                float f = tipF(length(p - a.xy), io);
                fMax = f;
                // 单点：两个端帽各半个 L_ref → F = f
                logT = a.w * f * (info.y + info.z) * 0.5;
            }
            float g0 = gateOf(pc, unpackRef(uRefs[k * CHUNK_GROUPS].x));
            fMax *= g0;
            logT *= g0;
            thinT *= g0;
            thinK *= g0;
        } else {
            for (int g = 0; g < CHUNK_GROUPS; g++) {
                if (g * GROUP_SEGS + 1 >= count) break;
                if (!inBox(p, uGroups[k * CHUNK_GROUPS + g])) continue;
                for (int j = 0; j < GROUP_SEGS; j++) {
                    if (g * GROUP_SEGS + j + 1 >= count) break;
                    vec4 a = uPts[k * CHUNK_PTS + g * GROUP_SEGS + j];
                    vec4 b = uPts[k * CHUNK_PTS + g * GROUP_SEGS + j + 1];
                    vec2 ab = b.xy - a.xy;
                    float l2 = dot(ab, ab);
                    vec4 rq = uRefs[k * CHUNK_GROUPS + g];
                    vec4 rn = uRefs[k * CHUNK_GROUPS + g + 1];
                    float va = j == 0 ? rq.x : (j == 1 ? rq.y : (j == 2 ? rq.z : rq.w));
                    float vb = j == 0 ? rq.y : (j == 1 ? rq.z : (j == 2 ? rq.w : rn.x));
                    float gs = gateOf(pc, 0.5 * (unpackRef(va) + unpackRef(vb)));
                    if (accum) {
                        float r = 0.5 * (a.z + b.z);
                        float area = tipArea(r);
                        if (area < uTip.y) {
                            // 细线：r* 处的形状，L_ref = 0.5·r*，即 F = ∫f ds · 2(1 + 硬度) / aa
                            float x = 0.5 * (a.w + b.w) * segmentIntegral(p, a.xy, b.xy, vec2(0.0, uTip.y))
                                * (2.0 * (1.0 + clamp(uTip.x, 0.0, 1.0))) / uTip.y * gs;
                            thinT += x;
                            thinK += x * area / uTip.y;
                        } else {
                            float lref = max(0.5 * r, 1e-3);
                            logT += 0.5 * (a.w + b.w) * segmentIntegral(p, a.xy, b.xy, tipEdges(r)) / lref * gs;
                        }
                    }
                    float t = l2 > 1e-12 ? clamp(dot(p - a.xy, ab) / l2, 0.0, 1.0) : 0.0;
                    vec2 d = p - (a.xy + ab * t);
                    if (sameRadius) {
                        fMax = max(fMax, tipValue(sqrt(max(dot(d, d), 0.0)), uPts[k * CHUNK_PTS].z) * gs);
                    } else {
                        fMax = max(fMax, tipValue(length(d), mix(a.z, b.z, t)) * gs);
                    }
                }
            }
            if (accum) {
                // 端帽：每个真正的端点加半个 L_ref 的沉积（F += 0.5·f(d)）
                vec4 first = uPts[k * CHUNK_PTS];
                float gF = gateOf(pc, unpackRef(uRefs[k * CHUNK_GROUPS].x));
                float gL = gateOf(pc, uLastRef.rgb);
                float areaF = tipArea(first.z);
                if (areaF < uTip.y) {
                    float x = info.y * first.w * 0.5 * tipF(length(p - first.xy), vec2(0.0, uTip.y)) * gF;
                    thinT += x;
                    thinK += x * areaF / uTip.y;
                } else {
                    logT += info.y * first.w * 0.5 * tipF(length(p - first.xy), tipEdges(first.z)) * gF;
                }
                float areaL = tipArea(uLast.z);
                if (areaL < uTip.y) {
                    float x = info.z * uLast.w * 0.5 * tipF(length(p - uLast.xy), vec2(0.0, uTip.y)) * gL;
                    thinT += x;
                    thinK += x * areaL / uTip.y;
                } else {
                    logT += info.z * uLast.w * 0.5 * tipF(length(p - uLast.xy), tipEdges(uLast.z)) * gL;
                }
            }
        }

        fRun = q8(max(fRun, clamp(fMax, 0.0, 1.0)));
        if (accum) {
            float a = clamp(1.0 - exp(min(logT, 0.0)), 0.0, 1.0);
            float prev = aRun;
            if (thinT < 0.0) {
                // 细线的沉积：往按沉积加权的 k 插值（只加深、不变淡），再与粗的 screen
                float a2 = clamp(1.0 - exp(thinT), 0.0, 1.0);
                float k2 = clamp(thinK / thinT, 0.0, 1.0);
                prev = prev + a2 * max(k2 - prev, 0.0);
            }
            aRun = q8(a + prev - a * prev);
        }
    }

    if (uOut.y < 0.5) {
        fragColor = vec4(fRun, aRun, 0.0, 1.0);
        return;
    }
    float c = accum ? min(fRun, aRun) : fRun;
    float alpha = clamp(clamp(uTip.w, 0.0, 1.0) * c, 0.0, 1.0);
    fragColor = vec4(alpha);
}
