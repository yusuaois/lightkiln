#include <flutter/runtime_effect.glsl>

precision highp float;

// Capability probe, used only by test/shader_capability_test.dart. Each uMode encodes one platform
// behavior in the output color for the test to read back.

uniform vec2 uSize;
uniform float uMode;
uniform float uValue;
uniform vec4 uArr[4];
// Sampling mode: xy = offset added to FlutterFragCoord, zw = texture size in pixels.
uniform vec4 uSample;
uniform sampler2D uTex;

out vec4 fragColor;

void main() {
    vec2 fc = FlutterFragCoord().xy;
    if (uMode < 0.5) {
        // 0: fraction of FlutterFragCoord (R, G) and integer part of x (B).
        fragColor = vec4(fract(fc.x), fract(fc.y), floor(fc.x) / 255.0, 1.0);
    } else if (uMode < 1.5) {
        // 1: integer part of y.
        fragColor = vec4(floor(fc.y) / 255.0, 0.0, 0.0, 1.0);
    } else if (uMode < 2.5) {
        // 2: column floor(x) outputs uArr[floor(x)], indexed by the loop variable of a loop with a
        // constant bound.
        int idx = int(floor(fc.x));
        vec4 v = vec4(0.0, 0.0, 0.0, 1.0);
        for (int k = 0; k < 4; k++) {
            if (k == idx) {
                v = uArr[k];
            }
        }
        fragColor = v;
    } else if (uMode < 3.5) {
        // 3: outputs uValue, to check the uniform snapshot when one shader draws several times in a
        // Picture.
        fragColor = vec4(uValue, uValue, uValue, 1.0);
    } else {
        // 4: samples at (fc + offset) / texture size.
        fragColor = texture(uTex, (fc + uSample.xy) / uSample.zw);
    }
}
