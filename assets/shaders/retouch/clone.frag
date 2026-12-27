// Clone stroke: out = mix(out, in(p + offset), cov·opacity).
//
// Draws in(p + offset), premultiplied by a = cov·opacity, onto the retouch layer with srcOver, one
// draw per stroke.
//
// Coordinates are pixels of the canonical layer. To draw a patch, Dart translates the canvas, so
// whole-layer and region renders match bit for bit. The offset may be fractional: bilinear indices
// and weights are computed here from layer coordinates, independent of the part of the layer that
// is bound.
//
// Inputs
//   uInput      Segment input, sRGB-encoded, premultiplied, alpha = 1; the part uInRect of the
//               layer. Bind with FilterQuality.none.
//   uCoverage   Coverage of the stroke, premultiplied white, .a is read, placed at uCovFrame.
//               FilterQuality.none.
//   uOffset     x, y = sampling offset in layer pixels (source = target + offset); z = opacity.
//   uCovFrame   Rectangle of the coverage in the layer: left, top, width, height.
//   uSrcLimit   Range of the source image in the layer: left, top, right, bottom. A pixel whose
//               sample lies outside is left alone (a = 0).
//   uInRect     Pixel rectangle of the layer that uInput holds: x, y, width, height. Must contain
//               what the stroke reads (readFootprint).
//   uValidRect  Range of the layer in pixels: left, top, right, bottom. Samples are clamped to its
//               outer texel centers.
//
// Output: premultiplied (rgb·a, a). The wide version does not blend: it outputs (rgb, 1) where
// painted and 0 elsewhere, and core/wide_mix.frag mixes by a.
//
// Copies sRGB-encoded values.

#include <flutter/runtime_effect.glsl>

precision highp float;

uniform vec4 uOffset;
uniform vec4 uCovFrame;
uniform vec4 uSrcLimit;
uniform vec4 uInRect;
uniform vec4 uValidRect;

uniform sampler2D uInput;
uniform sampler2D uCoverage;

out vec4 fragColor;

#ifdef WIDE
#include "core/wide.frag"
#else
const float TOP = 1.0;
#define TEXEL(tex, t, tsz) texture(tex, ((t) + 0.5) / (tsz)).rgb
#endif

vec3 fetchTexel(vec2 idx) {
    vec2 tsz = max(uInRect.zw, vec2(1.0));
    vec2 t = clamp(idx - uInRect.xy, vec2(0.0), tsz - vec2(1.0));
    return TEXEL(uInput, t, tsz);
}

// Bilinear sample at layer position p, clamped to the outer texel centers.
vec3 sampleLayer(vec2 p) {
    vec2 lo = uValidRect.xy + 0.5;
    vec2 hi = max(uValidRect.zw - 0.5, lo);
    vec2 u = clamp(p, lo, hi) - 0.5;
    vec2 i0 = floor(u);
    vec2 f = u - i0;
    vec2 i1 = min(i0 + 1.0, max(uValidRect.zw - 1.0, uValidRect.xy));
    vec3 t00 = fetchTexel(i0);
    vec3 t10 = fetchTexel(vec2(i1.x, i0.y));
    vec3 t01 = fetchTexel(vec2(i0.x, i1.y));
    vec3 t11 = fetchTexel(i1);
    return mix(mix(t00, t10, f.x), mix(t01, t11, f.x), f.y);
}

void main() {
    vec2 p = floor(FlutterFragCoord().xy) + 0.5;
    vec2 covUv = (p - uCovFrame.xy) / max(uCovFrame.zw, vec2(1.0));
    float cov = clamp(texture(uCoverage, covUv).a, 0.0, 1.0);
    vec2 s = p + uOffset.xy;
    bool inside = s.x >= uSrcLimit.x && s.y >= uSrcLimit.y && s.x <= uSrcLimit.z && s.y <= uSrcLimit.w;
    float a = inside ? cov * clamp(uOffset.z, 0.0, 1.0) : 0.0;
    if (a <= 0.0) {
        fragColor = vec4(0.0);
        return;
    }
    vec3 src = clamp(sampleLayer(s), 0.0, TOP);
#ifdef WIDE
    fragColor = vec4(quantize8(src, vec2(0.0)), 1.0);
#else
    fragColor = vec4(src * a, a);
#endif
}
