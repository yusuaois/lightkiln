// First chroma denoise step, in canonical space: averages chroma and luma over f×f blocks into a
// low-resolution layer.
//
// denoise_chroma.frag filters the result, and denoise.frag upsamples it. Not used when f = 1, where
// the next step reads RGB directly.
//
// Low-resolution pixel (I, J) averages canonical pixels [f·I, f·I + f) × [f·J, f·J + f). The grid
// is anchored at the layer origin, so whole-layer and tiled renders match bit for bit. The output
// texture has twice the width of the low-resolution layer: texel (2I, J) holds chroma and (2I + 1,
// J) holds luma.
//
// Inputs
//   uImage      Part of the canonical layer, sRGB-encoded, premultiplied, alpha = 1. Bind with
//               FilterQuality.none.
//   uInRect     Pixel rectangle of the canonical layer that uImage holds: x, y, width, height.
//   uValidRect  Valid range of the canonical layer in pixels: left, top, right, bottom. Pixels of a
//               block outside it are not counted.
//   uFactor     f: 2 or 4.
// Canvas: texels of the low-resolution texture. Dart translates the canvas to draw a region.
//
// Output, alpha = 1
//   Even columns: mean (Cb, Cr), 12 bits each. With n = round(c·4095):
//     R = ⌊n_Cb / 16⌋ / 255, G = ⌊n_Cr / 16⌋ / 255, B = ((n_Cb mod 16)·16 + n_Cr mod 16) / 255
//   Odd columns: mean luma, 16 bits. R = high byte, G = low byte, B = 0.
// 8 bits of chroma would show steps in smooth skies.
//
// Works in YCbCr (BT.709 coefficients, Cb and Cr offset by 0.5) of sRGB-encoded values.

#include <flutter/runtime_effect.glsl>
precision highp float;

uniform vec4  uInRect;
uniform vec4  uValidRect;
uniform float uFactor;

uniform sampler2D uImage;

out vec4 fragColor;

#ifdef WIDE
#include "core/wide.frag"
#else
#define TEXEL(tex, t, tsz) texture(tex, ((t) + 0.5) / (tsz)).rgb
#define STORE_LUMA(y) (y)
#define STORE_CHROMA(c) (c)
#endif

vec3 rgb2ycbcr(vec3 c) {
    float y = dot(c, vec3(0.2126, 0.7152, 0.0722));
    return vec3(y, (c.b - y) * 0.5389 + 0.5, (c.r - y) * 0.6350 + 0.5);
}

vec3 packChroma(vec2 c) {
    vec2 n = floor(clamp(c, 0.0, 1.0) * 4095.0 + 0.5);
    vec2 hi = floor(n / 16.0);
    vec2 lo = n - hi * 16.0;
    return vec3(hi.x, hi.y, lo.x * 16.0 + lo.y) / 255.0;
}

vec3 packLuma(float y) {
    float n = floor(clamp(y, 0.0, 1.0) * 65535.0 + 0.5);
    float hi = floor(n / 256.0);
    return vec3(hi, n - hi * 256.0, 0.0) / 255.0;
}

void main() {
    vec2 t = floor(FlutterFragCoord().xy);
    float cx = floor(t.x * 0.5);
    bool isLuma = t.x - 2.0 * cx > 0.5;
    vec2 cell = vec2(cx, t.y);
    float f = max(uFactor, 1.0);
    vec2 base = cell * f;
    vec2 tsz = max(uInRect.zw, vec2(1.0));
    vec3 acc = vec3(0.0);
    float n = 0.0;
    for (int dy = 0; dy < 4; dy++) {
        if (float(dy) >= f) break;
        for (int dx = 0; dx < 4; dx++) {
            if (float(dx) >= f) break;
            vec2 q = base + vec2(float(dx), float(dy));
            if (q.x < uValidRect.x || q.y < uValidRect.y || q.x >= uValidRect.z || q.y >= uValidRect.w) continue;
            vec2 tq = clamp(q - uInRect.xy, vec2(0.0), tsz - vec2(1.0));
            acc += rgb2ycbcr(TEXEL(uImage, tq, tsz));
            n += 1.0;
        }
    }
    vec3 m = acc / max(n, 1.0);
    fragColor = vec4(isLuma ? packLuma(STORE_LUMA(m.x)) : packChroma(STORE_CHROMA(m.yz)), 1.0);
}
