// First sharpen pass, in output space: horizontal Gaussian blur of the luma. sharpen.frag blurs
// vertically and adds the detail.
//
// Coordinates are pixels of the output layer. To draw a tile, Dart translates the canvas. Samples
// are taken by layer pixel index and clamped to the layer, so whole-layer and tiled renders match
// bit for bit.
//
// Inputs
//   uImage      Image after the local adjustments, sRGB-encoded, premultiplied, alpha = 1; the part
//               uInRect of the layer. Bind with FilterQuality.none.
//   uInRect     Pixel rectangle of the layer that uImage holds: x, y, width, height. Must contain
//               the drawn rectangle expanded horizontally by uTaps, clipped to the layer.
//   uValidRect  Valid range of the layer in pixels: left, top, right, bottom.
//   uKernel     Half of the Gaussian, normalized in Dart (sharpenKernel): uKernel[i / 4][i % 4] is
//               the weight at offset ±i.
//   uTaps       Half width of the kernel, 1..9.
//
// Output: (hi, lo, 0, 1), the blurred luma in 16 bits.
//   n = round(v·65535), hi = ⌊n / 256⌋ / 255, lo = (n mod 256) / 255
// The gain of the sharpening would amplify the steps of an 8-bit intermediate.
//
// Luma is the BT.709 weighted sum of sRGB-encoded values.

#include <flutter/runtime_effect.glsl>
precision highp float;

uniform vec4  uInRect;
uniform vec4  uValidRect;
uniform vec4  uKernel[3];
uniform float uTaps;

uniform sampler2D uImage;

out vec4 fragColor;

float luma(vec3 c) { return dot(c, vec3(0.2126, 0.7152, 0.0722)); }

// Texel of the layer at integer index idx, clamped to the valid range.
vec3 fetchTexel(vec2 idx) {
    vec2 i = clamp(idx, uValidRect.xy, max(uValidRect.zw - 1.0, uValidRect.xy));
    vec2 tsz = max(uInRect.zw, vec2(1.0));
    vec2 t = clamp(i - uInRect.xy, vec2(0.0), tsz - vec2(1.0));
    return texture(uImage, (t + 0.5) / tsz).rgb;
}

void main() {
    vec2 idx = floor(FlutterFragCoord().xy);
    float acc = uKernel[0].x * luma(fetchTexel(idx));
    // SkSL (ES2) allows only loop variables and constants in array indices.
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
