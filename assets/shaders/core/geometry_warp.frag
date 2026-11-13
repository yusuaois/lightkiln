// geometry_warp.frag —— 全项目唯一实现几何逆变换的 shader（§3.1.3）
//
// 一次采样完成 K⁻¹·O⁻¹·H⁻¹·L⁻¹：输出 LOD 像素 → 规范空间 C → 输入纹理。图像（uMode = 0）和
// 覆盖率（uMode = 1）都经过它，镜头和透视不再各自重采样。
//
// 输入
//   uInput        规范空间 C 里的位图（源图金字塔层级 / retouched 截断点 / 覆盖率）。
//                 Dart 侧必须用 FilterQuality.low（双线性，无 mipmap，S1）绑定。
//                 图像模式：sRGB 编码、预乘 alpha = 1 的 RGBA；
//                 覆盖率模式：预乘白色 (c, c, c, c)，只读 .a。
//   uSrcFrame     uInput 在 C 里覆盖的矩形（RasterFrame.extent：left, top, width, height，
//                 C 的 L0 像素）；uSrcTexels = uInput 的像素尺寸。
//   uClampRect    图像模式下 C 坐标先钳到这个矩形（源图 [0, W]×[0, H]）：源图外但有原像的
//                 区域按「钳边、不透明」显示（阶段 1 的决定）。覆盖率模式不钳（覆盖率 frame
//                 可以比源图大，伸出画面的笔画照常生效）。
//   uRowX/Y/W     3×3 齐次矩阵的三行（.xyz）：输出 LOD 像素（绘制坐标，FlutterFragCoord）→
//                 镜头校正后空间的 L0 像素。由 GeometryChain.warpGeometry 生成（含 LOD 缩放、
//                 L0 取整的裁剪框平移、方向 / 拉直 / 翻转的逆、透视的逆）。定义域内 w > 0。
//   uLens         光心 x, y（L0 像素），半对角线 R（L0 像素），镜头开关（> 0.5 为开）。
//   uK1234, uK5   畸变多项式 g(r) = 1 + k1 r² + … + k5 r¹⁰（r 以半对角线归一化，Lensfun poly5，
//                 与 Dart 的 LensPoly 同一个多项式）；uK5.y = rMono（单调区上限），
//                 uK5.z = f(rMono)（输出半径超过它就没有原像）。
//   uColor        TCA 的 R / B 缩放、TCA 开关、暗角开关；uVig = 暗角多项式 k1..k3。
//   uMode         0 图像；1 覆盖率；2 / 3 调试：把算出的 C 坐标 x / y 编码成 16 位输出
//                 （契约测试用，见 uDebug）。
//   uDebug        调试编码：v = (coord + uDebug.x) · uDebug.y，写成 R = 高 8 位、G = 低 8 位。
//   uTaps         每轴的采样数（1 或 2）。执行器读比 canonicalLodFor 细一层的规范图时（几何需要插值的
//                 文档，GeometryChain.warpSourceLodFor）用 2：在输出像素的足迹里取 2×2 个点平均，
//                 相当于先在细一层上做盒式预滤波，避免细一层直接点采样带来的混叠。调试模式总是 1。
//
// 输出（预乘 alpha）
//   图像：(rgb, 1)。没有原像的像素（透视 w ≤ 0、镜头折叠区之外）也输出不透明：
//         镜头折叠区径向钳到 rMono（把「钳边」推广到径向，2026-11-02 的决定），透视 w ≤ 0 按
//         w = 1e-6 求值后钳边。
//   覆盖率：(c, c, c, c)；没有原像的像素 c = 0（落笔点在那里也被丢弃，与 toCanonical == null 一致）。
//   调试：(高 8 位, 低 8 位, 0, 1)；没有原像时 (1, 1, 1, 1)。
//
// 坐标约定：像素 (i, j) 覆盖 [i, i+1)×[j, j+1)，中心 (i+0.5, j+0.5)；FlutterFragCoord 返回绘制
// 坐标系里的像素中心（S1，补偿常量 0）。输出 LOD k 的像素 i 覆盖 L0 的 [i·2^k, (i+1)·2^k)。
//
// 颜色空间：除暗角补偿外不做调色运算。暗角补偿在**线性光**里做（Lensfun 的模型
// Cd = Cs·(1 + k1 r² + k2 r⁴ + k3 r⁶) 描述的是线性光）：取样到的 sRGB 编码值 → 线性 → 除以多项式 →
// 钳到 [0, 1] → 编码。以前（与旧管线的 lens_correct.frag 相同）直接除编码值，线性增益多了约 2.2 次方，
// 边角过度补偿 0.3–1.2 EV（shader 审计 E4）。
//
// 保护：w ≤ 0、R ≤ 0、f'(ρ) → 0、rOut = 0、暗角多项式 → 0 都有下限；pow 的底数钳到 ≥ 0；纹理坐标钳到
// 纹素中心范围内。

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
uniform vec4 uClampRect;
uniform vec4 uColor;
uniform vec4 uVig;
uniform vec2 uSrcTexels;
uniform vec2 uDebug;
uniform float uMode;
uniform float uTaps;

uniform sampler2D uInput;

out vec4 fragColor;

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

// C 坐标 → uInput 的纹理坐标，钳到纹素中心范围内（双线性采样不读到纹理外）
vec2 toUv(vec2 c) {
    vec2 texels = max(uSrcTexels, vec2(1.0));
    vec2 size = max(uSrcFrame.zw, vec2(1e-6));
    vec2 px = (c - uSrcFrame.xy) * (texels / size);
    px = clamp(px, vec2(0.5), texels - vec2(0.5));
    return px / texels;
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
vec3 sampleImage(vec2 c, float rOut) {
    vec2 o = uLens.xy;
    vec2 lo = uClampRect.xy;
    vec2 hi = uClampRect.xy + uClampRect.zw;
    vec2 cg = clamp(c, lo, hi);
    vec3 color;
    if (uColor.z > 0.5) {
        vec2 cr = clamp(o + (c - o) * uColor.x, lo, hi);
        vec2 cb = clamp(o + (c - o) * uColor.y, lo, hi);
        color = vec3(texture(uInput, toUv(cr)).r,
                     texture(uInput, toUv(cg)).g,
                     texture(uInput, toUv(cb)).b);
    } else {
        color = texture(uInput, toUv(cg)).rgb;
    }
    // Lensfun 存自然暗角量，在线性光里取倒数补偿（E4）
    if (uColor.w > 0.5) {
        float r2 = rOut * rOut;
        float poly = 1.0 + r2 * (uVig.x + r2 * (uVig.y + r2 * uVig.z));
        vec3 lin = srgbToLinear(clamp(color, 0.0, 1.0)) / max(poly, 0.01);
        color = linearToSrgb(clamp(lin, 0.0, 1.0));
    }
    return clamp(color, 0.0, 1.0);
}

void main() {
    vec2 fc = FlutterFragCoord().xy;
    bool valid;
    float rOut;

    if (uMode > 1.5) {
        vec2 c = toCanonical(fc, valid, rOut);
        fragColor = encodeDebug(uMode < 2.5 ? c.x : c.y, valid);
        return;
    }

    // 每轴 1 或 2 个点（循环上限必须是常量）
    int taps = uTaps > 1.5 ? 2 : 1;
    float n = float(taps);
    vec3 color = vec3(0.0);
    float cov = 0.0;
    for (int a = 0; a < 2; a++) {
        if (a >= taps) break;
        for (int b = 0; b < 2; b++) {
            if (b >= taps) break;
            vec2 p = fc + (vec2(float(a), float(b)) + 0.5) / n - 0.5;
            vec2 c = toCanonical(p, valid, rOut);
            if (uMode > 0.5) {
                // 覆盖率：C 里的预乘白色，读 alpha；没有原像的点为 0
                cov += valid ? clamp(texture(uInput, toUv(c)).a, 0.0, 1.0) : 0.0;
            } else {
                color += sampleImage(c, rOut);
            }
        }
    }
    float inv = 1.0 / (n * n);
    if (uMode > 0.5) {
        fragColor = vec4(clamp(cov * inv, 0.0, 1.0));
    } else {
        fragColor = vec4(clamp(color * inv, 0.0, 1.0), 1.0);
    }
}
