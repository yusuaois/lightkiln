// sharpen.frag —— USM 锐化（§3.1.6 的 Sharpen 节点；输出空间 O，渲染图的最后一步）
//
// 整层和 tile 画出来的同一个像素逐位相同（阶段 6 子步骤 d）：坐标是**输出层的像素坐标**（画 tile 时
// Dart 把画布平移到 tile 的左上角，FlutterFragCoord 不变），先吸附到像素中心；小数位置的取样自己做
// 双线性：下标和权重按层的像素坐标算，再按纹素中心取 4 个纹素（最近邻）。sampler 的双线性权重由
// uv·纹理尺寸算，tile 的输入纹理（tile ⊕ halo）与整层的尺寸不同，权重就差在末位（GPU 上只有 8 位）。
//
// 输入（按名字绑定）
//   uImage      上一步的图（局部调整之后；sRGB 编码、预乘 alpha = 1），是层里 uInRect 那一块。
//               Dart 侧必须用 FilterQuality.none 绑定（这里只按纹素中心取样）
//   uInRect     uImage 在层里占的像素矩形：x, y = 左上角的下标，z, w = 尺寸（= uImage 的像素尺寸）。
//               画 tile 时它是「tile ⊕ halo」（裁到层内），halo = ceil(uRadius) + 1
//   uValidRect  层的有效范围（像素）：left, top, right, bottom。取样位置钳到它的纹素中心之间——图像边上
//               钳到图像边（与整层渲染时 sampler 的钳边相同），tile 边上读 halo 里的邻居
//   uAmount     强度 0..1
//   uRadius     半径（渲染像素 = L0 半径 / 2^k，§3.5.10）；3×3 核按它拉开取样间距
//   uMasking    边缘掩蔽 0..1：0 = 全图锐化，越大越只锐化强边缘
// 输出      (rgb, 1)，sRGB 编码
//
// 坐标约定：像素 (i, j) 覆盖 [i, i+1)，中心 (i+0.5, j+0.5)；FlutterFragCoord 是输出层的像素中心，
// Impeller 上它是插值出来的，先吸附到 floor(p) + 0.5（§3.5.22）。
// 颜色空间：全部在 **sRGB 编码值**上做（细节 = 原图 − 模糊，三个通道分别锐化；梯度用编码值的
// BT.709 亮度）。双线性插值也在编码值上（与原来 sampler 的双线性相同）。
// 保护：尺寸下限 1；半径下限 0；取样位置钳到有效范围的纹素中心之间，纹素下标钳到纹理内；
// 掩蔽阈值（smoothstep 的上沿）下限 1e-3，两沿不会相等；输出钳到 [0, 1]。

#include <flutter/runtime_effect.glsl>
precision highp float;

uniform vec4  uInRect;
uniform vec4  uValidRect;
uniform float uAmount;      // 0-1
uniform float uRadius;      // 像素
uniform float uMasking;     // 0-1

uniform sampler2D uImage;

out vec4 fragColor;

float luma(vec3 c) { return dot(c, vec3(0.2126, 0.7152, 0.0722)); }

// 层里下标为 idx（整数）的纹素
vec3 fetchTexel(vec2 idx) {
    vec2 tsz = max(uInRect.zw, vec2(1.0));
    vec2 t = clamp(idx - uInRect.xy, vec2(0.0), tsz - vec2(1.0));
    return texture(uImage, (t + 0.5) / tsz).rgb;
}

// 层的像素位置 p 处的双线性插值（位置先钳到有效范围的纹素中心之间）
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
    vec3 orig = fetchTexel(floor(p));

    // —— 3×3 模糊（按 radius 拉开取样间距）——
    float r = max(uRadius, 0.0);
    vec3 xm = sampleLayer(p + vec2(-r, 0.0));
    vec3 xp = sampleLayer(p + vec2( r, 0.0));
    vec3 ym = sampleLayer(p + vec2(0.0, -r));
    vec3 yp = sampleLayer(p + vec2(0.0,  r));
    // 累加顺序与改动前相同（行优先）
    vec3 blur = vec3(0.0);
    blur += sampleLayer(p + vec2(-r, -r)) * 0.0625;
    blur += ym * 0.125;
    blur += sampleLayer(p + vec2( r, -r)) * 0.0625;
    blur += xm * 0.125;
    blur += orig * 0.25;
    blur += xp * 0.125;
    blur += sampleLayer(p + vec2(-r,  r)) * 0.0625;
    blur += yp * 0.125;
    blur += sampleLayer(p + vec2( r,  r)) * 0.0625;

    vec3 detail = orig - blur;

    // —— 边缘掩蔽：用亮度梯度（Sobel 简化）——
    float grad = length(vec2(luma(xp) - luma(xm), luma(yp) - luma(ym)));

    // masking=0 → 全图锐化(mask=1)；masking 越大 → 只在强边缘锐化
    float edge = smoothstep(0.0, max(mix(1.0, 0.15, uMasking), 1e-3), grad);
    float mask = mix(1.0, edge, uMasking);

    vec3 sharp = orig + uAmount * detail * mask;
    fragColor = vec4(clamp(sharp, 0.0, 1.0), 1.0);
}
