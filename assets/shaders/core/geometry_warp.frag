// geometry_warp.frag —— 全项目唯一实现几何逆变换的 shader（§3.1.3）
//
// 一次采样完成 K⁻¹·O⁻¹·H⁻¹·L⁻¹：输出 LOD 像素 → 规范空间 C → 输入层。图像（uMode = 0）和
// 覆盖率（uMode = 1）都经过它，镜头和透视不再各自重采样。
//
// 整层和 tile 画出来的同一个像素逐位相同（阶段 6 子步骤 c）：
//   - 坐标是**输出层的像素坐标**，与画的是哪个矩形无关。画一个 tile 时 Dart 把画布平移到 tile 的
//     左上角、矩形仍画在层的坐标上，所以 FlutterFragCoord 不变，下面的矩阵也不变（不把 tile 原点
//     乘进矩阵：那样 float32 的舍入不同，C 坐标差在末位）。
//   - 双线性插值在这里做，不用 sampler 的：下标和权重按**层**的像素坐标算，再按纹素中心取 4 个纹素
//     （最近邻）。输入纹理可以只是层的一部分（uTexRect），换一块纹理不改变下标和权重。sampler 的
//     双线性由 uv·纹理尺寸算权重，纹理的原点和尺寸一变权重就差在末位（GPU 上权重只有 8 位）。
//
// 输入
//   uInput        规范空间 C 里的位图（源图金字塔层级 / retouched 截断点 / 覆盖率），或其中的一块。
//                 Dart 侧必须用 FilterQuality.none 绑定（这里只按纹素中心取样）。
//                 图像模式：sRGB 编码、预乘 alpha = 1 的 RGBA；
//                 覆盖率模式：预乘白色 (c, c, c, c)，只读 .a。
//   uSrcFrame     输入**层**在 C 里覆盖的矩形（RasterFrame.extent：left, top, width, height，C 的 L0
//                 像素）；uSrcTexels = 层的像素尺寸。层就是有效范围：取样位置钳到层的纹素中心之间
//                 （覆盖率 frame 之外按边上的纹素延伸，与整层渲染相同）。
//   uSrcScale     层的像素尺寸 ÷ 层在 C 里的边长（每轴一个）：C 坐标 → 层的像素坐标的比例。**由 Dart 算好
//                 （warpSourceScale：float32 的精确舍入的商），不在这里除**：GPU 的 a / b 不一定是精确舍入的
//                 （手机的 Adreno、开发机的 Windows GPU 上都像 a·rcp(b)），层宽让 b·(1 / b) ≠ 1 时（约 15%
//                 的宽度，例如 6048、4024、7952）比例差一个末位，取样位置在 x ≈ 1000 之后偏离纹素中心的量
//                 超过量化抖动留的 1/64 级，没编辑过的照片就不再逐位等于源图（阶段 6 审查的收尾，第 13 项）。
//   uTexRect      uInput 在层里占的像素矩形：x, y = 左上角的像素下标，z, w = 尺寸（= uInput 的像素
//                 尺寸）。整层时是 (0, 0, uSrcTexels)。只用来把层的纹素下标换成纹理坐标；需要的纹素
//                 落在它之外说明 Dart 侧给的区域不够（见 uDebug.z），平时钳到纹理边上。
//   uClampRect    图像模式下 C 坐标先钳到这个矩形（源图 [0, W]×[0, H]）：源图外但有原像的
//                 区域按「钳边、不透明」显示（阶段 1 的决定）。覆盖率模式不钳（覆盖率 frame
//                 可以比源图大，伸出画面的笔画照常生效）。
//   uRowX/Y/W     3×3 齐次矩阵的三行（.xyz）：输出层的 LOD 像素（FlutterFragCoord）→ 镜头校正后
//                 空间的 L0 像素。由 GeometryChain.warpGeometry 生成（含 LOD 缩放、L0 取整的裁剪框
//                 平移、方向 / 拉直 / 翻转的逆、透视的逆）。定义域内 w > 0。
//   uLens         光心 x, y（L0 像素），半对角线 R（L0 像素），镜头开关（> 0.5 为开）。
//   uK1234, uK5   畸变多项式 g(r) = 1 + k1 r² + … + k5 r¹⁰（r 以半对角线归一化，Lensfun poly5，
//                 与 Dart 的 LensPoly 同一个多项式）；uK5.y = rMono（单调区上限），
//                 uK5.z = f(rMono)（输出半径超过它就没有原像）。
//   uColor        TCA 的 R / B 缩放、TCA 开关、暗角开关；uVig = 暗角多项式 k1..k3。
//   uMode         0 图像；1 覆盖率；2 / 3 调试：把算出的 C 坐标 x / y 编码成 16 位输出
//                 （契约测试用，见 uDebug）。
//   uDebug        x, y：调试编码 v = (coord + x) · y，写成 R = 高 8 位、G = 低 8 位。
//                 z > 0.5：越界检查——这个像素需要的纹素有落在 uTexRect 之外的，就输出品红
//                 (1, 0, 1, 1)（tile 接缝测试用它确认 Dart 侧给的输入区域是保守的）。
//   uTaps         每轴的采样数（1 或 2）。执行器读比 canonicalLodFor 细一层的规范图时（几何需要插值的
//                 文档，GeometryChain.warpSourceLodFor）用 2：在输出像素的足迹里取 2×2 个点平均，
//                 相当于先在细一层上做盒式预滤波，避免细一层直接点采样带来的混叠。调试模式总是 1。
//   uDither       图像模式的量化抖动：x, y = 0（画布已经平移，FlutterFragCoord 就是层的像素坐标）；z = 开关；
//                 w = 盐（见 quantize8）。覆盖率和调试模式不用
//
// 输出（预乘 alpha）
//   图像：(rgb, 1)，量化到 8 位（带抖动，见 quantize8；取样点正好落在纹素中心时结果就是那个纹素，不变）。
//         没有原像的像素（透视 w ≤ 0、镜头折叠区之外）也输出不透明：
//         镜头折叠区径向钳到 rMono（把「钳边」推广到径向，2026-11-02 的决定），透视 w ≤ 0 按
//         w = 1e-6 求值后钳边。
//   覆盖率：(c, c, c, c)；没有原像的像素 c = 0（落笔点在那里也被丢弃，与 toCanonical == null 一致），
//         不取样。
//   调试：(高 8 位, 低 8 位, 0, 1)；没有原像时 (1, 1, 1, 1)。
//
// 坐标约定：像素 (i, j) 覆盖 [i, i+1)×[j, j+1)，中心 (i+0.5, j+0.5)。画布不缩放（LOD 的缩放在矩阵
// 里），只做整数平移，所以 FlutterFragCoord 就是输出层的像素中心；main 里先吸附到 floor(p) + 0.5：
// Impeller 上它是按三角形插值出来的，同一个像素在不同的 draw 里差几个浮点末位（§3.5.22）。
// 输出 LOD k 的像素 i 覆盖 L0 的 [i·2^k, (i+1)·2^k)。
//
// 颜色空间：除暗角补偿外不做调色运算；双线性插值在输入的编码值上做（与 sampler 的双线性相同）。
// 暗角补偿在**线性光**里做（Lensfun 的模型 Cd = Cs·(1 + k1 r² + k2 r⁴ + k3 r⁶) 描述的是线性光）：
// 取样到的 sRGB 编码值 → 线性 → 除以多项式 → 钳到 [0, 1] → 编码。以前（与旧管线的 lens_correct.frag
// 相同）直接除编码值，线性增益多了约 2.2 次方，边角过度补偿 0.3–1.2 EV（shader 审计 E4）。
//
// 保护：w ≤ 0、R ≤ 0、f'(ρ) → 0、rOut = 0、暗角多项式 → 0 都有下限；pow 的底数钳到 ≥ 0；取样位置钳到
// 层的纹素中心之间，纹素下标钳到纹理内；层和纹理的尺寸下限 1。
// 只依赖 uniform 的商不在这里除（uSrcScale 由 Dart 算好；每轴的点距写成常数）：GPU 的除法不是精确舍入的。

#include <flutter/runtime_effect.glsl>

precision highp float;

// vec4 在前、vec2 其次、float 最后：按名字绑定，顺序只为避免对齐填充
uniform vec4 uRowX;
uniform vec4 uRowY;
uniform vec4 uRowW;
uniform vec4 uLens;
uniform vec4 uK1234;
uniform vec4 uK5;
uniform vec4 uSrcFrame;
uniform vec4 uTexRect;
uniform vec4 uClampRect;
uniform vec4 uColor;
uniform vec4 uVig;
uniform vec4 uDebug;
uniform vec4 uDither;
uniform vec2 uSrcTexels;
uniform vec2 uSrcScale;
uniform float uMode;
uniform float uTaps;

uniform sampler2D uInput;

out vec4 fragColor;

#ifdef WIDE
#include "wide.frag"
#define TEXEL4(tex, t, tsz) vec4(TEXEL(tex, t, tsz), 1.0)
#else
#define TOP 1.0
#define LINEAR_TOP 1.0
#define TEXEL4(tex, t, tsz) texture(tex, ((t) + 0.5) / (tsz))
// ---- 8 位量化的抖动：denoise / pyramid_down / geometry_warp / develop / local_apply / history_apply 逐字相同（architecture test 核对），
// Dart 侧是 lib/render/dither.dart ----
// 图像写进 8 位的渲染目标之前在这里量化：q = floor(v·255 + 0.5 + d) / 255。d 是 ±(0.5 − 1/64) 级里均匀分布的抖动
// （随机取整）：v 落在两级之间时取上面一级的概率 ≈ 它离下面一级的距离，所以一片像素的均值不随量化变（降噪之后的平滑
// 渐变被后面的曝光放大时不出台阶），每个像素与四舍五入最多差 1 级；正好在某一级上的值（±1/64 级之内）不动。
// 三个通道用同一个 d：灰的像素量化之后仍然是灰的（黑白照片的 R = G = B 不被破坏，色度上不多出噪声）。
// d 只由「层里的像素下标 + 这个 pass 的盐」决定：uDither = (这次绘制的画布原点在层里的像素下标 x, y；开关；盐)，
// pixel 是画布里的像素下标（floor(FlutterFragCoord)，整数）。下标 + 原点是整数，float32 里精确：同一个像素画整层
// 还是画一块得到同一个 d。哈希是 Hoskins 的 hash13（只有乘、加、fract，不用 sin）。uDither.z < 0.5 时 d = 0。
// quantize8Near：这个像素有同一位置的 8 位输入 ref（调色、局部调整、降噪）时用它——变化不到 1/8 级的通道原样输出
// ref。「这个 pass 没有改动的像素一位都不变」因此不依赖浮点的精度（sRGB → 线性 → sRGB 往返的误差在软件光栅化器上
// 有 0.03 级，超过抖动留的 1/64 级）。
// 保护：v 先钳到 [0, 1]；|d| < 0.5，结果在 [0, 255] 级之内。
float ditherNoise(vec2 pixel) {
    vec3 p = fract(vec3(pixel + uDither.xy, uDither.w) * 0.1031);
    p += dot(p, p.zyx + 31.32);
    return fract((p.x + p.y) * p.z);
}

vec3 quantize8(vec3 v, vec2 pixel) {
    float d = uDither.z > 0.5 ? (ditherNoise(pixel) - 0.5) * (1.0 - 1.0 / 32.0) : 0.0;
    return floor(clamp(v, 0.0, 1.0) * 255.0 + 0.5 + d) / 255.0;
}

vec3 quantize8Near(vec3 v, vec3 ref, vec2 pixel) {
    vec3 keep = step(abs(clamp(v, 0.0, 1.0) - ref) * 255.0, vec3(0.125));
    return mix(quantize8(v, pixel), ref, keep);
}
// ---- 8 位量化的抖动（结束） ----
#endif

// 牛顿迭代次数：必须与 Dart 的 kWarpNewtonIterations 相同（architecture test 核对）
const int NEWTON_ITERATIONS = 8;

float lensG(float r) {
    float r2 = r * r;
    return 1.0 + r2 * (uK1234.x + r2 * (uK1234.y + r2 * (uK1234.z + r2 * (uK1234.w + r2 * uK5.x))));
}

// f'(ρ) = d/dρ [ρ·g(ρ)]
float lensDf(float r) {
    float r2 = r * r;
    return 1.0 + r2 * (3.0 * uK1234.x + r2 * (5.0 * uK1234.y + r2 * (7.0 * uK1234.z
        + r2 * (9.0 * uK1234.w + r2 * 11.0 * uK5.x))));
}

// 层里下标为 idx（整数）的纹素。下标不在 uTexRect 里时 oob 置 1，并钳到纹理边上
vec4 fetchTexel(vec2 idx, inout float oob) {
    vec2 tsz = max(uTexRect.zw, vec2(1.0));
    vec2 t = idx - uTexRect.xy;
    if (t.x < 0.0 || t.y < 0.0 || t.x > tsz.x - 1.0 || t.y > tsz.y - 1.0) oob = 1.0;
    t = clamp(t, vec2(0.0), tsz - vec2(1.0));
    return TEXEL4(uInput, t, tsz);
}

// 在 C 坐标 c 处对输入层做双线性插值。下标和权重只由层的像素坐标决定（与 uTexRect 无关）
vec4 sampleLayer(vec2 c, inout float oob) {
    vec2 texels = max(uSrcTexels, vec2(1.0));
    // 层的像素坐标，钳到纹素中心之间（层外按边上的纹素延伸）。比例是 Dart 算好的（见文件头的 uSrcScale）：
    // 层是源图的某一级时它正好是 2^-m，输出像素的中心落在纹素中心上，取到的就是那个纹素
    vec2 px = clamp((c - uSrcFrame.xy) * uSrcScale, vec2(0.5), texels - vec2(0.5));
    vec2 u = px - 0.5;
    vec2 i0 = floor(u);
    vec2 f = u - i0;
    vec2 i1 = min(i0 + 1.0, texels - 1.0);
    vec4 t00 = fetchTexel(i0, oob);
    vec4 t10 = fetchTexel(vec2(i1.x, i0.y), oob);
    vec4 t01 = fetchTexel(vec2(i0.x, i1.y), oob);
    vec4 t11 = fetchTexel(i1, oob);
    return mix(mix(t00, t10, f.x), mix(t01, t11, f.x), f.y);
}

vec4 encodeDebug(float v, bool valid) {
    if (!valid) return vec4(1.0);
    float e = clamp(floor((v + uDebug.x) * uDebug.y + 0.5), 0.0, 65534.0);
    float hi = floor(e / 256.0);
    float lo = e - hi * 256.0;
    return vec4(hi / 255.0, lo / 255.0, 0.0, 1.0);
}

// 输出 LOD 像素位置 [p]（绘制坐标）→ C 的 L0 像素。valid：有原像；rOut：镜头校正后空间的半径
// （半对角线归一化，暗角用）
vec2 toCanonical(vec2 p, out bool valid, out float rOut) {
    vec3 q = vec3(p, 1.0);
    float w = dot(uRowW.xyz, q);
    valid = w > 0.0;
    float ws = max(w, 1e-6);
    vec2 xl = vec2(dot(uRowX.xyz, q), dot(uRowY.xyz, q)) / ws;

    // ── 镜头逆：解 ρ·g(ρ) = rOut（Dart LensPoly.invertRadial 的同一个多项式）──
    vec2 o = uLens.xy;
    float radius = max(uLens.z, 1e-6);
    vec2 d = xl - o;
    float len = length(d);
    rOut = len / radius;
    vec2 c = xl;
    if (uLens.w > 0.5 && len > 1e-9) {
        float rMono = uK5.y;
        float rho;
        if (rOut > uK5.z) {
            // 折叠区之外：没有原像。图像径向钳到折叠边，覆盖率为 0
            valid = false;
            rho = rMono;
        } else {
            rho = clamp(rOut / max(lensG(rOut), 1e-3), 0.0, rMono);
            for (int i = 0; i < NEWTON_ITERATIONS; i++) {
                float f = rho * lensG(rho) - rOut;
                rho = clamp(rho - f / max(lensDf(rho), 1e-6), 0.0, rMono);
            }
        }
        c = o + d * (rho / rOut);
    }
    return c;
}

vec3 srgbToLinear(vec3 c) {
    return mix(c / 12.92,
               pow(max((c + 0.055) / 1.055, vec3(0.0)), vec3(2.4)),
               step(0.04045, c));
}

vec3 linearToSrgb(vec3 c) {
    return mix(c * 12.92,
               1.055 * pow(max(c, vec3(0.0)), vec3(1.0 / 2.4)) - 0.055,
               step(0.0031308, c));
}

// 图像：源图外钳边；TCA 只改 R / B 通道的取样位置；G 通道就是几何；暗角按镜头校正后空间的半径
vec3 sampleImage(vec2 c, float rOut, inout float oob) {
    vec2 o = uLens.xy;
    vec2 lo = uClampRect.xy;
    vec2 hi = uClampRect.xy + uClampRect.zw;
    vec2 cg = clamp(c, lo, hi);
    vec3 color;
    if (uColor.z > 0.5) {
        vec2 cr = clamp(o + (c - o) * uColor.x, lo, hi);
        vec2 cb = clamp(o + (c - o) * uColor.y, lo, hi);
        color = vec3(sampleLayer(cr, oob).r,
                     sampleLayer(cg, oob).g,
                     sampleLayer(cb, oob).b);
    } else {
        color = sampleLayer(cg, oob).rgb;
    }
    // Lensfun 存自然暗角量，在线性光里取倒数补偿（E4）
    if (uColor.w > 0.5) {
        float r2 = rOut * rOut;
        float poly = 1.0 + r2 * (uVig.x + r2 * (uVig.y + r2 * uVig.z));
        vec3 lin = srgbToLinear(clamp(color, 0.0, TOP)) / max(poly, 0.01);
        color = linearToSrgb(clamp(lin, 0.0, LINEAR_TOP));
    }
    return clamp(color, 0.0, TOP);
}

void main() {
    // 吸附到像素中心（见文件头的坐标约定）
    vec2 fc = floor(FlutterFragCoord().xy) + 0.5;
    bool valid;
    float rOut;

    if (uMode > 1.5) {
        vec2 c = toCanonical(fc, valid, rOut);
        fragColor = encodeDebug(uMode < 2.5 ? c.x : c.y, valid);
        return;
    }

    // 每轴 1 或 2 个点（循环上限必须是常量）。点距 1 / n 只有 1、0.5 两个值，直接写出来，不在这里除：
    // GPU 的除法不一定是精确舍入的（见文件头的 uSrcScale），而 n = 1 时子像素偏移必须正好是 0、
    // 平均的权重必须正好是 1（取样点落在纹素中心，结果就是那个纹素）
    int taps = uTaps > 1.5 ? 2 : 1;
    float invN = uTaps > 1.5 ? 0.5 : 1.0;
    vec3 color = vec3(0.0);
    float cov = 0.0;
    float oob = 0.0;
    for (int a = 0; a < 2; a++) {
        if (a >= taps) break;
        for (int b = 0; b < 2; b++) {
            if (b >= taps) break;
            vec2 p = fc + (vec2(float(a), float(b)) + 0.5) * invN - 0.5;
            vec2 c = toCanonical(p, valid, rOut);
            if (uMode > 0.5) {
                // 覆盖率：C 里的预乘白色，读 alpha；没有原像的点为 0（不取样）
                if (valid) cov += clamp(sampleLayer(c, oob).a, 0.0, 1.0);
            } else {
                color += sampleImage(c, rOut, oob);
            }
        }
    }
    if (uDebug.z > 0.5 && oob > 0.5) {
        fragColor = vec4(1.0, 0.0, 1.0, 1.0);
        return;
    }
    float inv = invN * invN;
    if (uMode > 0.5) {
        fragColor = vec4(clamp(cov * inv, 0.0, 1.0));
    } else {
        // 图像：量化到 8 位（带抖动）。覆盖率不抖动（后面没有放大它的运算）
        fragColor = vec4(quantize8(color * inv, fc - 0.5), 1.0);
    }
}
