// sharpen.frag —— USM 锐化的第二个 pass（§3.1.6 的 Sharpen 节点；输出空间 O，渲染图的最后一步）
//
// 按 shader 审计 Q7 改写（阶段 6 子步骤 e）：模糊是 σ = 半径的离散高斯（可分离：`sharpen_blur.frag` 做 x 方向，
// 这里做 y 方向），只锐化亮度，过冲按 3×3 邻域的亮度范围软限制（晕边限制）。
//
// 整层和 tile 画出来的同一个像素逐位相同（阶段 6 子步骤 d 起）：坐标是**输出层的像素坐标**（画 tile 时
// Dart 把画布平移到 tile 的左上角，FlutterFragCoord 不变），先吸附到像素中心；整数偏移的取样按层的像素
// 下标取最近的纹素，蒙版的小数位置取样自己做双线性（下标和权重按层的像素坐标算，按纹素中心取 4 个纹素）。
// 都钳到层的有效范围，与输入纹理是哪一块无关。
//
// 输入（按名字绑定）
//   uImage      上一步的图（局部调整之后；sRGB 编码、预乘 alpha = 1），是层里 uInRect 那一块。
//               Dart 侧用 FilterQuality.none 绑定（这里只按纹素中心取样）
//   uBlur       `sharpen_blur.frag` 的结果（亮度的水平模糊，16 位拆成 R = 高字节、G = 低字节），是层里 uBlurRect
//               那一块；FilterQuality.none
//   uInRect     uImage 在层里占的像素矩形：x, y = 左上角的下标，z, w = 尺寸。画 tile 时是「tile ⊕ halo」
//               （裁到层内），halo = max(uTaps, ceil(uRadius) + 1)（`sharpenHalo`）
//   uBlurRect   uBlur 在层里占的像素矩形（同上的含义）：至少是画的矩形上下各扩 uTaps（裁到层内）
//   uValidRect  层的有效范围（像素）：left, top, right, bottom。取样钳到它里面——图像边上钳到图像边，
//               tile 边上读 halo 里的邻居
//   uKernel     离散高斯的一半（同 `sharpen_blur.frag`：uKernel[i / 4][i % 4] = 偏移 ±i 的权重）
//   uTaps       核的半宽 R（整数，1..9）
//   uAmount     细节的增益（Dart 侧由「数量」滑块换算，`sharpenGain`）
//   uRadius     半径（渲染像素 = L0 半径 / 2^k，§3.5.10）：蒙版的梯度在 ±uRadius 处取
//   uMasking    边缘掩蔽 0..1：0 = 全图锐化，越大越只锐化强边缘
//   uHalo       晕边限制：亮度超出 3×3 邻域的 [min, max] 的量 e 压缩成 e·L / (e + L)，L = uHalo.x + uHalo.y·(max − min)
// 输出      (rgb + ΔY, 1)，sRGB 编码
//
// 坐标约定：像素 (i, j) 覆盖 [i, i+1)，中心 (i+0.5, j+0.5)；FlutterFragCoord 在 Impeller 上是插值出来的，
// 先吸附到 floor(p) + 0.5（§3.5.22）。
// 颜色空间：全部在 **sRGB 编码值**上做（感知均匀，与旧的锐化相同）。亮度 Y = BT.709 加权和；细节 = Y − 模糊(Y)；
// 结果 rgb += ΔY（= YCbCr 里只改 Y，色度不变，彩色边缘不出彩色晕边）。
// 保护：尺寸下限 1；半径下限 0；下标钳到有效范围和纹理内；掩蔽阈值（smoothstep 的上沿）下限 1e-3，两沿不会相等；
// 晕边限制的 L 下限 1e-4（e + L > 0）；循环上限是常量 9；输出钳到 [0, 1]。

#include <flutter/runtime_effect.glsl>
precision highp float;

uniform vec4  uInRect;
uniform vec4  uBlurRect;
uniform vec4  uValidRect;
uniform vec4  uKernel[3];
uniform float uTaps;
uniform float uAmount;
uniform float uRadius;      // 像素
uniform float uMasking;     // 0-1
uniform vec2  uHalo;

uniform sampler2D uImage;
uniform sampler2D uBlur;

out vec4 fragColor;

float luma(vec3 c) { return dot(c, vec3(0.2126, 0.7152, 0.0722)); }

vec2 clampValid(vec2 idx) {
    return clamp(idx, uValidRect.xy, max(uValidRect.zw - 1.0, uValidRect.xy));
}

// 层里下标为 idx 的纹素（下标先钳到有效范围）
vec3 fetchTexel(vec2 idx) {
    vec2 tsz = max(uInRect.zw, vec2(1.0));
    vec2 t = clamp(clampValid(idx) - uInRect.xy, vec2(0.0), tsz - vec2(1.0));
    return texture(uImage, (t + 0.5) / tsz).rgb;
}

// 水平模糊后的亮度（层的下标 idx，钳到有效范围）
float fetchBlur(vec2 idx) {
    vec2 tsz = max(uBlurRect.zw, vec2(1.0));
    vec2 t = clamp(clampValid(idx) - uBlurRect.xy, vec2(0.0), tsz - vec2(1.0));
    vec2 hl = floor(texture(uBlur, (t + 0.5) / tsz).rg * 255.0 + 0.5);
    return (hl.x * 256.0 + hl.y) / 65535.0;
}

// 层的像素位置 p 处亮度的双线性插值（位置先钳到有效范围的纹素中心之间）
float sampleLuma(vec2 p) {
    vec2 lo = uValidRect.xy + 0.5;
    vec2 hi = max(uValidRect.zw - 0.5, lo);
    vec2 u = clamp(p, lo, hi) - 0.5;
    vec2 i0 = floor(u);
    vec2 f = u - i0;
    vec2 i1 = min(i0 + 1.0, max(uValidRect.zw - 1.0, uValidRect.xy));
    float t00 = luma(fetchTexel(i0));
    float t10 = luma(fetchTexel(vec2(i1.x, i0.y)));
    float t01 = luma(fetchTexel(vec2(i0.x, i1.y)));
    float t11 = luma(fetchTexel(i1));
    return mix(mix(t00, t10, f.x), mix(t01, t11, f.x), f.y);
}

void main() {
    vec2 p = floor(FlutterFragCoord().xy) + 0.5;
    vec2 idx = floor(p);
    vec3 orig = fetchTexel(idx);
    float y = luma(orig);

    // —— 竖直方向的模糊（水平方向在 sharpen_blur.frag）——
    float blur = uKernel[0].x * fetchBlur(idx);
    for (int i = 1; i <= 9; i++) {
        if (float(i) > uTaps) break;
        float w = uKernel[i / 4][i - (i / 4) * 4];
        blur += w * (fetchBlur(idx - vec2(0.0, float(i))) + fetchBlur(idx + vec2(0.0, float(i))));
    }
    float detail = y - blur;

    // —— 边缘掩蔽：亮度在 ±r 处的梯度 ——
    float r = max(uRadius, 0.0);
    float gx = sampleLuma(p + vec2(r, 0.0)) - sampleLuma(p - vec2(r, 0.0));
    float gy = sampleLuma(p + vec2(0.0, r)) - sampleLuma(p - vec2(0.0, r));
    float grad = length(vec2(gx, gy));
    // masking=0 → 全图锐化(mask=1)；masking 越大 → 只在强边缘锐化
    float edge = smoothstep(0.0, max(mix(1.0, 0.15, uMasking), 1e-3), grad);
    float mask = mix(1.0, edge, uMasking);

    float ys = y + uAmount * detail * mask;

    // —— 晕边限制：超出 3×3 邻域亮度范围的部分软压缩 ——
    float mn = y;
    float mx = y;
    for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
            float v = luma(fetchTexel(idx + vec2(float(dx), float(dy))));
            mn = min(mn, v);
            mx = max(mx, v);
        }
    }
    float lim = max(uHalo.x + uHalo.y * (mx - mn), 1e-4);
    if (ys > mx) {
        float e = ys - mx;
        ys = mx + e * lim / (e + lim);
    } else if (ys < mn) {
        float e = mn - ys;
        ys = mn - e * lim / (e + lim);
    }

    fragColor = vec4(clamp(orig + (ys - y), 0.0, 1.0), 1.0);
}
