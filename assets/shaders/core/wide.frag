// Wide images: a pixel takes two texels side by side and stores 16 bits, the high byte on the left
// and the low byte on the right, alpha = 1.
//
// Values are sRGB-encoded, with the encoding function extended by the same power function: 1 =
// white, and the maximum TOP corresponds to LINEAR_TOP in linear light (16 × white).
//
// Compiled alone, this is the pass from a wide to an 8-bit image. uImage is the wide image and
// uSize its size in pixels (the texture is twice as wide); the canvas has the same size. Values
// above 1 are clamped and rounded without dither.
//
// Included after #define WIDE, it provides only the constants and functions below, which replace
// those of the standard version. Read a pixel with TEXEL and write with quantize8 or quantize8Near.
// 16 bits need no dither.
//
// For a wide output the canvas uses logical coordinates, one unit per pixel, and Dart scales it by
// 2 horizontally. floor(FlutterFragCoord().xy) is still the pixel index; the left texel is the one
// whose x has a fraction below one half.

#include <flutter/runtime_effect.glsl>
precision highp float;

const float TOP = 3.2944157;
const float LINEAR_TOP = 16.0;

vec3 joinHalves(vec3 high, vec3 low) {
    return (floor(high * 255.0 + 0.5) * 256.0 + floor(low * 255.0 + 0.5)) * (TOP / 65535.0);
}

// Pixel with index t. tsz is the image size in pixels.
#define TEXEL(tex, t, tsz) joinHalves( \
    texture(tex, vec2((t).x + 0.25, (t).y + 0.5) / (tsz)).rgb, \
    texture(tex, vec2((t).x + 0.75, (t).y + 0.5) / (tsz)).rgb)

vec3 quantize8(vec3 v, vec2 pixel) {
    vec3 q = floor(clamp(v, 0.0, TOP) * (65535.0 / TOP) + 0.5);
    vec3 high = floor(q / 256.0);
    return (fract(FlutterFragCoord().x) < 0.5 ? high : q - high * 256.0) / 255.0;
}

vec3 quantize8Near(vec3 v, vec3 ref, vec2 pixel) {
    return quantize8(v, pixel);
}

// The denoise intermediates store luma and chroma (0.5 = gray) in [0, 1], scaled by TOP.
#define STORE_LUMA(y) ((y) / TOP)
#define LOAD_LUMA(y) ((y) * TOP)
#define STORE_CHROMA(c) (((c) - 0.5) / TOP + 0.5)
#define LOAD_CHROMA(c) (((c) - 0.5) * TOP + 0.5)

#ifndef WIDE
uniform vec2 uSize;

uniform sampler2D uImage;

out vec4 fragColor;

void main() {
    vec3 c = TEXEL(uImage, floor(FlutterFragCoord().xy), max(uSize, vec2(1.0)));
    fragColor = vec4(floor(clamp(c, 0.0, 1.0) * 255.0 + 0.5) / 255.0, 1.0);
}
#endif
