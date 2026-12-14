// edge_refine_apply.frag —— 边缘感知的第三步：系数双线性插值到每个像素，q = ā·I + b̄，与原来的覆盖率按强度混合
// （EdgeRefineNode；规范空间 C）
//
// 输入（按名字绑定）
//   uGuide      导向图：规范层的一块，8 位 sRGB 编码值。FilterQuality.none
//   uCov        覆盖率：覆盖率层（与规范层同一个像素网格，可以比它大）的一块，预乘白色，读 alpha。FilterQuality.none
//   uCoeff      `edge_refine_mean.frag` 的输出：粗网格的一块，(ā, b̄) 各 12 位的码。FilterQuality.none（双线性的权重
//               自己算：纹理的原点和大小随画的是哪一块变）
//   uGuideRect  uGuide 在层里的像素矩形：x, y = 左上角的下标，z, w = 尺寸
//   uCovRect    uCov 在层的像素网格上的矩形：同上（左上角可以是负的）
//   uCoeffRect  uCoeff 在粗网格里的矩形：x, y = 左上角的格下标，z, w = 尺寸（格）
//   uGrid       x, y = 层的格数；z = 1 / f（f = 格的边长，像素，2 的幂）
//   uLayer      x, y = 规范层的像素尺寸 W, H
//   uDecode     x = 每个码的 a（AMAX / 2047）；y = 每个码的 b（1 / S）；z = b 的零点 B0；w = 强度 0..1
//               （0 = 原来的覆盖率，1 = 导向滤波的结果）。都由 Dart 算好
// 输出      预乘白色 (c, c, c, c)，c = p + (clamp(q) − p)·强度，量化成 8 位（不抖动）
//
// 坐标约定：画布是覆盖率层的像素，平移到这一块的左上角（整数）；FlutterFragCoord 是层的像素下标 + 0.5，先取 floor。
//           像素 i 在格坐标里是 (i + 0.5) / f − 0.5（格 J 的中心是 J）。层外的像素：格下标钳到边上的格，导向图取
//           边上的纹素。
// 颜色空间：亮度是 **sRGB 编码值**上的 Rec.709 加权。
// 保护：格下标钳到层里有的范围和纹理内；纹素下标钳到纹理内、取纹素中心；尺寸下限 1；强度、输出钳到 [0, 1]。

#include <flutter/runtime_effect.glsl>
precision highp float;

uniform vec4 uGuideRect;
uniform vec4 uCovRect;
uniform vec4 uCoeffRect;
uniform vec4 uGrid;
uniform vec4 uLayer;
uniform vec4 uDecode;

uniform sampler2D uGuide;
uniform sampler2D uCov;
uniform sampler2D uCoeff;

out vec4 fragColor;

vec2 unpack12(vec3 t) {
    vec3 b = floor(t * 255.0 + 0.5);
    float loX = floor(b.z / 16.0);
    float loY = b.z - loX * 16.0;
    return vec2(b.x * 16.0 + loX, b.y * 16.0 + loY);
}

// 粗网格里下标为 idx 的格的码（下标先钳到层里有的格）
vec2 coeffAt(vec2 idx) {
    vec2 g = clamp(idx, vec2(0.0), max(uGrid.xy - 1.0, vec2(0.0)));
    vec2 csz = max(uCoeffRect.zw, vec2(1.0));
    vec2 c = clamp(g - uCoeffRect.xy, vec2(0.0), csz - 1.0);
    return unpack12(texture(uCoeff, (c + 0.5) / csz).rgb);
}

void main() {
    vec2 px = floor(FlutterFragCoord().xy);
    vec2 u = (px + 0.5) * uGrid.z - 0.5;
    vec2 j0 = floor(u);
    vec2 w = u - j0;
    vec2 c00 = coeffAt(j0);
    vec2 c10 = coeffAt(j0 + vec2(1.0, 0.0));
    vec2 c01 = coeffAt(j0 + vec2(0.0, 1.0));
    vec2 c11 = coeffAt(j0 + vec2(1.0, 1.0));
    // 四格相同时结果恰好是那个值
    vec2 top = c00 + (c10 - c00) * w.x;
    vec2 bot = c01 + (c11 - c01) * w.x;
    vec2 m = top + (bot - top) * w.y;
    float a = (m.x - 2048.0) * uDecode.x;
    float b = (m.y - uDecode.z) * uDecode.y;

    vec2 gsz = max(uGuideRect.zw, vec2(1.0));
    vec2 gp = clamp(px, vec2(0.0), max(uLayer.xy - 1.0, vec2(0.0)));
    vec2 gi = clamp(gp - uGuideRect.xy, vec2(0.0), gsz - 1.0);
    float I = dot(texture(uGuide, (gi + 0.5) / gsz).rgb, vec3(0.2126, 0.7152, 0.0722));
    vec2 csz = max(uCovRect.zw, vec2(1.0));
    vec2 ci = clamp(px - uCovRect.xy, vec2(0.0), csz - 1.0);
    float p = texture(uCov, (ci + 0.5) / csz).a;

    float q = clamp(a * I + b, 0.0, 1.0);
    float c = clamp(p + (q - p) * clamp(uDecode.w, 0.0, 1.0), 0.0, 1.0);
    c = floor(c * 255.0 + 0.5) / 255.0;
    fragColor = vec4(c);
}
