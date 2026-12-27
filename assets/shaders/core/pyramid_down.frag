// Halves a level in both directions by averaging 2×2 texels. Used for the source pyramid and for
// previews reduced after denoising, in canonical space.
//
// Output pixel (I, J) averages input pixels [2I, 2I + 2) × [2J, 2J + 2). The grid is anchored at
// the layer origin, so whole-layer and tiled renders match bit for bit. The output has ceil(W / 2)
// × ceil(H / 2) pixels; for an odd input size, the last column or row averages only the texels
// inside the layer.
//
// Inputs
//   uImage      Part of the input layer, sRGB-encoded, premultiplied, alpha = 1. Bind with
//               FilterQuality.none.
//   uInRect     Pixel rectangle of the input layer that uImage holds: x, y, width, height.
//   uValidRect  Valid range of the input layer in pixels: left, top, right, bottom. The edges of
//               the layer, not of uImage.
//   uLinear     0 = average encoded values (default, kPyramidLinearLight = false), 1 = average in
//               linear light.
//   uDither     x, y = 0 (the canvas is already translated); z = on; w = salt (see quantize8).
// Canvas: pixels of the output layer. Dart translates the canvas to draw a region.
//
// Output: (rgb, 1), sRGB-encoded, 8 bits, dithered. The average of four 8-bit values has only the
// fractions 0, ¼, ½ and ¾, so plain rounding would shift the mean at every level and bring back
// steps in smooth areas.
//
// Encoded values are averaged because the UI scales images that way, so brightness does not jump
// when zooming crosses a level. High-contrast detail comes out darker than in linear light. Turn
// uLinear on only when display scaling is linear too.

#include <flutter/runtime_effect.glsl>
precision highp float;

uniform vec4 uInRect;
uniform vec4 uValidRect;
uniform float uLinear;
uniform vec4 uDither;

uniform sampler2D uImage;

out vec4 fragColor;

#ifdef WIDE
#include "wide.frag"
#else
#define TOP 1.0
#define LINEAR_TOP 1.0
#define TEXEL(tex, t, tsz) texture(tex, ((t) + 0.5) / (tsz)).rgb
// ---- 8-bit dither: the same text in every shader that writes an 8-bit image, and in dither.dart ----
// q = floor(v · 255 + 0.5 + d) / 255, d uniform in ±(0.5 − 1/64) level: region means survive
// quantization, and values that are already on a level do not move. d is shared by the three
// channels, so grays stay neutral. It is a hash of the layer pixel (pixel + uDither.xy) and the
// pass salt (uDither.w), so whole-layer and tiled renders match. d = 0 when uDither.z < 0.5.
// quantize8Near returns ref for channels that change by less than 1/8 level: a pass that leaves a
// pixel alone returns it exactly, whatever the rounding of sRGB → linear → sRGB.
float ditherNoise(vec2 pixel) {
    vec3 p = fract(vec3(pixel + uDither.xy, uDither.w) * 0.1031);
    p += dot(p, p.zyx + 31.32);
    return fract((p.x + p.y) * p.z);
}

vec3 quantize8(vec3 v, vec2 pixel) {
    float d = uDither.z > 0.5 ? (ditherNoise(pixel) - 0.5) * (1.0 - 1.0 / 32.0) : 0.0;
    return floor(clamp(v, 0.0, 1.0) * 255.0 + 0.5 + d) / 255.0;
}

vec3 quantize8Near(vec3 v, vec3 ref, vec2 pixel) {
    vec3 keep = step(abs(clamp(v, 0.0, 1.0) - ref) * 255.0, vec3(0.125));
    return mix(quantize8(v, pixel), ref, keep);
}
// ---- 8-bit dither (end) ----
#endif

vec3 toLinear(vec3 c) {
    c = clamp(c, 0.0, TOP);
    vec3 lo = c / 12.92;
    vec3 hi = pow((c + 0.055) / 1.055, vec3(2.4));
    return mix(hi, lo, vec3(lessThanEqual(c, vec3(0.04045))));
}

vec3 toSrgb(vec3 l) {
    l = clamp(l, 0.0, LINEAR_TOP);
    vec3 lo = l * 12.92;
    vec3 hi = 1.055 * pow(l, vec3(1.0 / 2.4)) - 0.055;
    return mix(hi, lo, vec3(lessThanEqual(l, vec3(0.0031308))));
}

void main() {
    vec2 idx = floor(FlutterFragCoord().xy);
    vec2 base = idx * 2.0;
    vec2 tsz = max(uInRect.zw, vec2(1.0));
    bool linear = uLinear > 0.5;
    vec3 acc = vec3(0.0);
    vec3 first = vec3(0.0);
    float n = 0.0;
    for (int dy = 0; dy < 2; dy++) {
        for (int dx = 0; dx < 2; dx++) {
            vec2 q = base + vec2(float(dx), float(dy));
            if (q.x < uValidRect.x || q.y < uValidRect.y || q.x >= uValidRect.z || q.y >= uValidRect.w) continue;
            vec2 tq = clamp(q - uInRect.xy, vec2(0.0), tsz - vec2(1.0));
            vec3 c = TEXEL(uImage, tq, tsz);
            if (n < 0.5) first = c;
            acc += linear ? toLinear(c) : c;
            n += 1.0;
        }
    }
    vec3 m = acc / max(n, 1.0);
    // Returns the first texel when the average differs by less than 1/8 level, so solid areas are
    // not changed by the round trip through linear light.
    fragColor = vec4(quantize8Near(linear ? toSrgb(m) : m, first, idx), 1.0);
}
