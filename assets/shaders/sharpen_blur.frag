// sharpen_blur.frag —— 锐化的第一个 pass：亮度的水平高斯模糊（§3.1.6 的 Sharpen 节点；输出空间 O）
//
// 锐化是可分离的高斯（shader 审计 Q7，阶段 6 子步骤 e）：这一 pass 对每个像素沿 x 方向做模糊，
// `sharpen.frag` 读它沿 y 方向做完、算细节。整层和 tile 画出来的同一个像素逐位相同：坐标是**输出层的
// 像素坐标**（画 tile 时 Dart 把画布平移到矩形的左上角，FlutterFragCoord 不变），先吸附到像素中心；
// 取样是整数偏移，按层的像素下标取最近的纹素（钳到有效范围），与输入纹理是哪一块无关。
//
// 输入（按名字绑定）
//   uImage      上一步的图（局部调整之后；sRGB 编码、预乘 alpha = 1），是层里 uInRect 那一块。
//               Dart 侧用 FilterQuality.none 绑定（这里只按纹素中心取样）
//   uInRect     uImage 在层里占的像素矩形：x, y = 左上角的下标，z, w = 尺寸（= uImage 的像素尺寸）。
//               要包住画的矩形在 x 方向 ± uTaps（裁到层内）
//   uValidRect  层的有效范围（像素）：left, top, right, bottom。下标钳到它里面——图像边上钳到图像边，
//               tile 边上读 halo 里的邻居
//   uKernel     离散高斯的一半：uKernel[i / 4][i % 4] = 偏移 ±i 的权重（i = 0..uTaps），Dart 侧归一化过
//               （整个核的和为 1，`sharpenKernel`）
//   uTaps       核的半宽 R（整数，1..9）
// 输出      (hi, lo, 0, 1)：模糊后的亮度 v ∈ [0, 1] 按 16 位存，n = round(v·65535)，hi = ⌊n / 256⌋ / 255，
//           lo = (n mod 256) / 255。8 位中间图的量化误差会被锐化的「数量」放大（平滑渐变上出台阶），所以拆成两个字节
//
// 坐标约定：像素 (i, j) 覆盖 [i, i+1)，中心 (i+0.5, j+0.5)；FlutterFragCoord 在 Impeller 上是插值出来的，
// 先吸附到 floor(p) + 0.5（§3.5.22）。
// 颜色空间：亮度是 **sRGB 编码值**的 BT.709 加权和（感知均匀，与旧的锐化相同）。
// 保护：尺寸下限 1；下标钳到有效范围和纹理内；循环上限是常量 9（R 更小时提前退出）；输出钳到 [0, 1]。

#include <flutter/runtime_effect.glsl>
precision highp float;

uniform vec4  uInRect;
uniform vec4  uValidRect;
uniform vec4  uKernel[3];
uniform float uTaps;

uniform sampler2D uImage;

out vec4 fragColor;

float luma(vec3 c) { return dot(c, vec3(0.2126, 0.7152, 0.0722)); }

// 层里下标为 idx 的纹素（下标先钳到有效范围）
vec3 fetchTexel(vec2 idx) {
    vec2 i = clamp(idx, uValidRect.xy, max(uValidRect.zw - 1.0, uValidRect.xy));
    vec2 tsz = max(uInRect.zw, vec2(1.0));
    vec2 t = clamp(i - uInRect.xy, vec2(0.0), tsz - vec2(1.0));
    return texture(uImage, (t + 0.5) / tsz).rgb;
}

void main() {
    vec2 idx = floor(FlutterFragCoord().xy);
    float acc = uKernel[0].x * luma(fetchTexel(idx));
    // 下标只用循环变量和常量组成（SkSL 的 ES2 规则不允许运行时下标）
    for (int i = 1; i <= 9; i++) {
        if (float(i) > uTaps) break;
        float w = uKernel[i / 4][i - (i / 4) * 4];
        acc += w * (luma(fetchTexel(idx - vec2(float(i), 0.0))) + luma(fetchTexel(idx + vec2(float(i), 0.0))));
    }
    float n = floor(clamp(acc, 0.0, 1.0) * 65535.0 + 0.5);
    float hi = floor(n / 256.0);
    float lo = n - hi * 256.0;
    fragColor = vec4(hi / 255.0, lo / 255.0, 0.0, 1.0);
}
