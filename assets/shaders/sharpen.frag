// sharpen.frag —— USM 锐化（§3.1.6 的 Sharpen 节点；输出空间 O，渲染图的最后一步）
//
// 输入（按名字绑定）
//   uImage    上一步的图（局部调整之后；sRGB 编码、预乘 alpha = 1），与画布同尺寸，Dart 侧用
//             FilterQuality.low（双线性）绑定；uSize = 画布尺寸（像素）
//   uAmount   强度 0..1
//   uRadius   半径（渲染像素 = L0 半径 / 2^k，§3.5.10）；3×3 核按它拉开取样间距
//   uMasking  边缘掩蔽 0..1：0 = 全图锐化，越大越只锐化强边缘
// 输出      (rgb, 1)，sRGB 编码
//
// 坐标约定：FlutterFragCoord 是画布像素中心（S1），与 uImage 的纹素一一对应。
// 颜色空间：全部在 **sRGB 编码值**上做（细节 = 原图 − 模糊，三个通道分别锐化；梯度用编码值的
// BT.709 亮度）。
// 保护：uSize 下限 1；掩蔽阈值（smoothstep 的上沿）下限 1e-3，两沿不会相等；输出钳到 [0, 1]。
// 邻域取样靠 sampler 钳边（S5，阶段 6 改）。

#include <flutter/runtime_effect.glsl>
precision highp float;

uniform vec2  uSize;        // 渲染分辨率
uniform float uAmount;      // 0-1
uniform float uRadius;      // 像素
uniform float uMasking;     // 0-1

uniform sampler2D uImage;   // sampler 0：待锐化的图（develop 输出）

out vec4 fragColor;

float luma(vec3 c) { return dot(c, vec3(0.2126, 0.7152, 0.0722)); }

void main() {
    vec2 size = max(uSize, vec2(1.0));
    vec2 texel = 1.0 / size;
    vec2 uv = FlutterFragCoord().xy / size;

    vec3 orig = texture(uImage, uv).rgb;

    // —— 高斯模糊（3x3，按 radius 缩放采样偏移）——
    vec2 r = texel * uRadius;
    vec3 blur = vec3(0.0);
    blur += texture(uImage, uv + vec2(-r.x, -r.y)).rgb * 0.0625;
    blur += texture(uImage, uv + vec2( 0.0, -r.y)).rgb * 0.125;
    blur += texture(uImage, uv + vec2( r.x, -r.y)).rgb * 0.0625;
    blur += texture(uImage, uv + vec2(-r.x,  0.0)).rgb * 0.125;
    blur += texture(uImage, uv + vec2( 0.0,  0.0)).rgb * 0.25;
    blur += texture(uImage, uv + vec2( r.x,  0.0)).rgb * 0.125;
    blur += texture(uImage, uv + vec2(-r.x,  r.y)).rgb * 0.0625;
    blur += texture(uImage, uv + vec2( 0.0,  r.y)).rgb * 0.125;
    blur += texture(uImage, uv + vec2( r.x,  r.y)).rgb * 0.0625;

    vec3 detail = orig - blur;

    // —— 边缘掩蔽：用亮度梯度（Sobel 简化）——
    float l  = luma(orig);
    float lx = luma(texture(uImage, uv + vec2(r.x, 0.0)).rgb)
             - luma(texture(uImage, uv - vec2(r.x, 0.0)).rgb);
    float ly = luma(texture(uImage, uv + vec2(0.0, r.y)).rgb)
             - luma(texture(uImage, uv - vec2(0.0, r.y)).rgb);
    float grad = length(vec2(lx, ly));

    // masking=0 → 全图锐化(mask=1)；masking 越大 → 只在强边缘锐化
    // 用 masking 控制 smoothstep 的阈值范围
    float edge = smoothstep(0.0, max(mix(1.0, 0.15, uMasking), 1e-3), grad);
    float mask = mix(1.0, edge, uMasking);

    vec3 sharp = orig + uAmount * detail * mask;
    fragColor = vec4(clamp(sharp, 0.0, 1.0), 1.0);
}