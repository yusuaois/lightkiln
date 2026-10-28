#include <flutter/runtime_effect.glsl>

precision highp float;

// 能力探针（spike S1）：只给 test/shader_capability_test.dart 用，不参与渲染
// 每种 uMode 把一种平台行为编码进输出颜色，测试读回后比对

uniform vec2 uSize;
uniform float uMode;
uniform float uValue;
uniform vec4 uArr[4];
// 采样模式：xy = 加到 FlutterFragCoord 上的偏移，zw = 纹理尺寸（像素）
uniform vec4 uSample;
uniform sampler2D uTex;

out vec4 fragColor;

void main() {
    vec2 fc = FlutterFragCoord().xy;
    if (uMode < 0.5) {
        // 0：FlutterFragCoord 的小数部分（R、G）和 x 的整数部分（B）
        fragColor = vec4(fract(fc.x), fract(fc.y), floor(fc.x) / 255.0, 1.0);
    } else if (uMode < 1.5) {
        // 1：y 的整数部分
        fragColor = vec4(floor(fc.y) / 255.0, 0.0, 0.0, 1.0);
    } else if (uMode < 2.5) {
        // 2：第 floor(x) 列输出 uArr[floor(x)]（常量上限循环里用循环下标访问 uniform 数组）
        int idx = int(floor(fc.x));
        vec4 v = vec4(0.0, 0.0, 0.0, 1.0);
        for (int k = 0; k < 4; k++) {
            if (k == idx) {
                v = uArr[k];
            }
        }
        fragColor = v;
    } else if (uMode < 3.5) {
        // 3：输出 uValue（同一个 shader 在一个 Picture 里多次 draw 时的 uniform 快照）
        fragColor = vec4(uValue, uValue, uValue, 1.0);
    } else {
        // 4：在 (fc + 偏移) / 纹理尺寸 处采样
        fragColor = texture(uTex, (fc + uSample.xy) / uSample.zw);
    }
}
