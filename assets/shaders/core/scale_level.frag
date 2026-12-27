// Scales a level to any size with bilinear interpolation, as a whole or one region at a time, in
// canonical space.
//
// Used when the canonical layer is not a level of the source pyramid (spot heal search, guide
// images for smart select). The source is first halved to the coarsest level that is not smaller;
// this is the last step.
//
// Positions come from output pixel indices and neighbors from input pixel indices, so whole-layer
// and tiled renders match bit for bit. Bilinear drawImageRect cannot do that.
//
// Inputs
//   uImage   Part of the input layer, sRGB-encoded, alpha = 1. Bind with FilterQuality.none.
//   uInRect  Pixel rectangle of the input layer that uImage holds: x, y, width, height. Must
//            contain every pixel that is read.
//   uSizes   x, y = size of the input layer; z, w = size of the output layer.
// Canvas: pixels of the output layer. Dart translates the canvas to draw a region.
//
// Output: the four neighbors weighted by distance, clamped to the layer edge. Interpolates encoded
// values, alpha = 1, rounded to 8 bits.

#include <flutter/runtime_effect.glsl>
precision highp float;

uniform vec4 uInRect;
uniform vec4 uSizes;

uniform sampler2D uImage;

out vec4 fragColor;

#ifdef WIDE
#include "wide.frag"
#else
#define TEXEL(tex, t, tsz) texture(tex, ((t) + 0.5) / (tsz)).rgb
#define quantize8(v, pixel) (floor(clamp(v, 0.0, 1.0) * 255.0 + 0.5) / 255.0)
#endif

vec3 texel(vec2 q) {
    vec2 tsz = max(uInRect.zw, vec2(1.0));
    return TEXEL(uImage, clamp(q - uInRect.xy, vec2(0.0), tsz - 1.0), tsz);
}

void main() {
    vec2 idx = floor(FlutterFragCoord().xy);
    vec2 p = (idx + 0.5) * uSizes.xy / max(uSizes.zw, vec2(1.0)) - 0.5;
    vec2 q = floor(p);
    vec2 f = p - q;
    vec3 top = mix(texel(q), texel(q + vec2(1.0, 0.0)), f.x);
    vec3 bottom = mix(texel(q + vec2(0.0, 1.0)), texel(q + vec2(1.0, 1.0)), f.x);
    fragColor = vec4(quantize8(mix(top, bottom, f.y), idx), 1.0);
}
