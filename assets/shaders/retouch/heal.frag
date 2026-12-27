// Heal and spot heal strokes: out = mix(T, M_T + D′, cov·opacity).
//
//   T, S      Target in(p) and source in(p + offset).
//   M_T, M_S  Membranes: smooth interpolation of the colors around the stroke (coverage 0, inside
//             the halo) into its interior, for the target and the source. Dart builds both with a
//             push-pull pyramid, see heal_tool.dart.
//   D         S − M_S, the deviation of the source from its own surroundings.
//   D′        luma(D) + chroma(D) limited to length k.
//
// M_T + D is Poisson blending: the texture comes from the source and the colors meet at the edge,
// where M_T = T and M_S = S. When the source crosses an object of another color, plain Poisson
// would carry that color over. The chroma of D is limited to k (uAux.x), which keeps fine color
// texture and reduces large foreign areas to their luma.
//
// Modes (uOffset.w)
//   0, 4  Boundary. Canvas: the heal frame, the pixels of the coverage image. Outputs premultiplied
//         (X·w, w), w = 1 outside the stroke and 0 inside; X = T for mode 0, S for mode 4.
//   1     Normalize. Canvas: a pyramid level (uMembrane, size uAux). Outputs (rgb / a, 1), or gray
//         0.5 where a = 0.
//   2     Apply. Canvas: the segment. Outputs premultiplied (clamp(M_T + D′)·a, a), a =
//         cov·opacity. D = 0 where the source lies outside the image.
//   3     Push. Canvas: the next pyramid level (size uAux), uMembrane is the previous one (size
//         uSrcLimit.xy). Averages 2×2 premultiplied texels, clamped at odd edges, to (rgb, a) and
//         outputs (c·a', a') with c = rgb / a, a' = min(1, 4a): one known pixel makes the block
//         known. Without this saturation the weights fade level by level, and long strokes across
//         different colors turn gray inside.
//   5     Pull, wide version only. Canvas: this level (uMembrane, size uAux). Keeps it where the
//         weight is 1 and upsamples the previous level (uSourceMembrane, size uSrcLimit.xy)
//         bilinearly elsewhere.
// The wide version cannot blend on the canvas (core/wide.frag). Its mode 2 outputs (clamp(M_T +
// D′), 1) and core/wide_mix.frag mixes by a.
//
// In mode 2 the coordinates are pixels of the canonical layer. To draw a patch, Dart translates the
// canvas, so whole-layer and region renders match bit for bit. The offset may be fractional:
// bilinear indices and weights are computed here from layer coordinates, independent of the part
// that is bound.
//
// Inputs
//   uInput           Segment input, sRGB-encoded, premultiplied, alpha = 1; the part uInRect of the
//                    layer. Bind with FilterQuality.none.
//   uCoverage        Coverage of the stroke, premultiplied white, .a is read, placed at uCovFrame.
//   uMembrane        Modes 1, 3, 5: a pyramid level. Mode 2: M_T at the size of the heal frame,
//                    opaque.
//   uSourceMembrane  Mode 2: M_S, opaque, same placement as uMembrane. Mode 5: the previous level.
//   uOffset          x, y = sampling offset in layer pixels (source = target + offset); z =
//                    opacity; w = mode.
//   uCovFrame        Rectangle of the coverage and membranes in the layer: left, top, width,
//                    height.
//   uSrcLimit        Mode 2: range of the source image in the layer: left, top, right, bottom.
//                    Modes 3, 5: xy = size of the previous level.
//   uInRect          Pixel rectangle of the layer that uInput holds: x, y, width, height. Must
//                    contain what the stroke reads (readFootprint).
//   uValidRect       Range of the layer in pixels: left, top, right, bottom. Samples are clamped to
//                    its outer texel centers.
//   uAux             Modes 1, 3, 5: canvas size. Mode 2: x = chroma limit k in encoded values.
//
// Membranes, D and the limit use sRGB-encoded values. Luma is their BT.709 weighted sum; chroma is
// each channel minus the luma.

#include <flutter/runtime_effect.glsl>

precision highp float;

uniform vec4 uOffset;
uniform vec4 uCovFrame;
uniform vec4 uSrcLimit;
uniform vec4 uInRect;
uniform vec4 uValidRect;
uniform vec2 uAux;

uniform sampler2D uInput;
uniform sampler2D uCoverage;
uniform sampler2D uMembrane;
uniform sampler2D uSourceMembrane;

out vec4 fragColor;

#ifdef WIDE
#include "core/wide.frag"
#define MEMBRANE(tex) TEXEL(tex, fc - 0.5 - uCovFrame.xy, frameSize)
#else
const float TOP = 1.0;
#define TEXEL(tex, t, tsz) texture(tex, ((t) + 0.5) / (tsz)).rgb
#define MEMBRANE(tex) texture(tex, local).rgb
#endif

vec3 fetchTexel(vec2 idx) {
    vec2 tsz = max(uInRect.zw, vec2(1.0));
    vec2 t = clamp(idx - uInRect.xy, vec2(0.0), tsz - vec2(1.0));
    return TEXEL(uInput, t, tsz);
}

// Bilinear sample of the segment input at layer position p, clamped to the outer texel centers.
vec3 sampleInput(vec2 p) {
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
    return clamp(mix(mix(t00, t10, f.x), mix(t01, t11, f.x), f.y), 0.0, TOP);
}

float luma(vec3 c) {
    return dot(c, vec3(0.2126, 0.7152, 0.0722));
}

bool sourceValid(vec2 s) {
    return s.x >= uSrcLimit.x && s.y >= uSrcLimit.y && s.x <= uSrcLimit.z && s.y <= uSrcLimit.w;
}

#ifdef WIDE
vec3 membraneTexel(vec2 t, vec2 size) {
    return TEXEL(uSourceMembrane, clamp(t, vec2(0.0), size - vec2(1.0)), size);
}
#endif

void main() {
    vec2 fc = floor(FlutterFragCoord().xy) + 0.5;
    float mode = uOffset.w;

#ifdef WIDE
    if (mode > 4.5) {
        vec2 size = max(uAux, vec2(1.0));
        if (texture(uMembrane, fc / size).a > 0.5) {
            fragColor = vec4(quantize8(TEXEL(uMembrane, fc - 0.5, size), vec2(0.0)), 1.0);
            return;
        }
        vec2 coarse = max(uSrcLimit.xy, vec2(1.0));
        vec2 u = fc * 0.5 - 0.5;
        vec2 i = floor(u);
        vec2 f = u - i;
        vec3 above = mix(membraneTexel(i, coarse), membraneTexel(i + vec2(1.0, 0.0), coarse), f.x);
        vec3 below = mix(membraneTexel(i + vec2(0.0, 1.0), coarse), membraneTexel(i + 1.0, coarse), f.x);
        fragColor = vec4(quantize8(mix(above, below, f.y), vec2(0.0)), 1.0);
        return;
    }
#endif
    if (mode < 0.5 || mode > 3.5) {
        // Boundary. fc is a pixel of the heal frame; mode 4 samples the source.
        vec2 frameSize = max(uCovFrame.zw, vec2(1.0));
        float cov = texture(uCoverage, fc / frameSize).a;
        float w = cov < 0.5 / 255.0 ? 1.0 : 0.0;
        vec2 at = fc + uCovFrame.xy;
        if (mode > 3.5) at += uOffset.xy;
        vec3 x = sampleInput(at);
#ifdef WIDE
        x = quantize8(x, vec2(0.0));
#endif
        fragColor = vec4(x * w, w);
        return;
    }

    if (mode > 2.5) {
        // Push: premultiplied mean of 2×2 texels, then a' = min(1, 4a).
        vec2 fine = max(uSrcLimit.xy, vec2(1.0));
        vec2 base = floor(fc) * 2.0 + vec2(0.5);
        vec4 m = vec4(0.0);
        for (int dy = 0; dy < 2; dy++) {
            for (int dx = 0; dx < 2; dx++) {
                vec2 t = min(base + vec2(float(dx), float(dy)), fine - vec2(0.5));
#ifdef WIDE
                float known = texture(uMembrane, t / fine).a;
                m += vec4(TEXEL(uMembrane, t - 0.5, fine) * known, known);
#else
                m += texture(uMembrane, t / fine);
#endif
            }
        }
        m *= 0.25;
        if (m.a < 0.5 / 255.0) {
            fragColor = vec4(0.0);
            return;
        }
        vec3 c = clamp(m.rgb / max(m.a, 1.0 / 255.0), 0.0, TOP);
        float a2 = min(1.0, 4.0 * m.a);
#ifdef WIDE
        c = quantize8(c, vec2(0.0));
#endif
        fragColor = vec4(c * a2, a2);
        return;
    }

    if (mode < 1.5) {
        vec4 m = texture(uMembrane, fc / max(uAux, vec2(1.0)));
#ifdef WIDE
        vec2 size = max(uAux, vec2(1.0));
        vec3 c = quantize8(m.a > 0.5 ? TEXEL(uMembrane, fc - 0.5, size) : vec3(0.5), vec2(0.0));
#else
        vec3 c = m.a > 0.5 / 255.0 ? clamp(m.rgb / max(m.a, 1.0 / 255.0), 0.0, 1.0) : vec3(0.5);
#endif
        fragColor = vec4(c, 1.0);
        return;
    }

    // Apply. fc is a pixel of the layer.
    vec2 frameSize = max(uCovFrame.zw, vec2(1.0));
    vec2 local = (fc - uCovFrame.xy) / frameSize;
    float a = clamp(texture(uCoverage, local).a, 0.0, 1.0) * clamp(uOffset.z, 0.0, 1.0);
    if (a <= 0.0) {
        fragColor = vec4(0.0);
        return;
    }
    vec2 s = fc + uOffset.xy;
    vec3 d = vec3(0.0);
    if (sourceValid(s)) {
        d = sampleInput(s) - clamp(MEMBRANE(uSourceMembrane), 0.0, TOP);
        float dl = luma(d);
        vec3 dc = d - vec3(dl);
        float len = length(dc);
        float k = max(uAux.x, 0.0);
        if (len > k) dc *= k / max(len, 1e-6);
        d = vec3(dl) + dc;
    }
    vec3 mt = clamp(MEMBRANE(uMembrane), 0.0, TOP);
    vec3 healed = clamp(mt + d, 0.0, TOP);
#ifdef WIDE
    fragColor = vec4(quantize8(healed, vec2(0.0)), 1.0);
#else
    fragColor = vec4(healed * a, a);
#endif
}
