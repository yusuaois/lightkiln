#include <flutter/runtime_effect.glsl>

precision highp float;

uniform vec2 uOutputSize;
uniform mat3 uInvHomography;  // 逆单应性矩阵（Dart 侧预计算）
uniform sampler2D uImage;

out vec4 fragColor;

void main() {
    // 目标像素的归一化坐标
    vec2 uv = FlutterFragCoord().xy / uOutputSize;

    // 通过逆单应性矩阵映射到源图像坐标
    vec3 src = uInvHomography * vec3(uv, 1.0);
    vec2 srcUV = src.xy / max(src.z, 1e-6);

    // 超出源图范围：钳到边缘像素、保持不透明（与 lens_correct.frag 一致）
    // 以前输出 vec4(钳边颜色, 0)，是非法的预乘值：预览叠在黑底上显示成钳边条纹，
    // 导出 PNG 变透明、JPEG 变白，锐化 / 局部调整 shader 又会把 alpha 改回 1
    vec2 clampedUV = clamp(srcUV, 0.0, 1.0);

    vec3 color = texture(uImage, clampedUV).rgb;

    fragColor = vec4(color, 1.0);
}
