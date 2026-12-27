// Applies the inverse geometry in one resample: output LOD pixel → canonical space C → input layer.
// Images (uMode = 0) and coverage (uMode = 1) both go through here. No other shader resamples.
//
// Coordinates are pixels of the output layer, whichever rectangle is being drawn: for a tile, Dart
// translates the canvas and leaves the matrix alone, so whole-layer and tiled renders match bit for
// bit. Bilinear weights are computed here from layer pixel coordinates. The sampler's own weights
// change with the size and origin of the texture.
//
// Inputs
//   uInput       Bitmap in C, or a part of it. Bind with FilterQuality.none. Image: sRGB-encoded,
//                premultiplied, alpha = 1. Coverage: premultiplied white, .a is read.
//   uSrcFrame    Rectangle the input layer covers in C (left, top, width, height), in L0 pixels.
//   uSrcTexels   Size of the layer in pixels. Samples are clamped to its outer texel centers.
//   uSrcScale    Layer pixels per C pixel, per axis. Divided in Dart (warpSourceScale) because GPU
//                division may not round correctly, which would shift samples off the texel centers.
//   uTexRect     Pixel rectangle of the layer that uInput holds: x, y, width, height.
//   uClampRect   Image mode: C is clamped to this rectangle, so points outside the source show its
//                edge. Coverage is not clamped, its frame may be larger than the source.
//   uRowX/Y/W    Rows of the 3×3 matrix from output LOD pixels to lens-corrected L0 pixels
//                (GeometryChain.warpGeometry). w > 0 inside the domain.
//   uLens        Optical center x, y and half diagonal R in L0 pixels; w > 0.5 turns the lens on.
//   uK1234, uK5  g(r) = 1 + k1 r² + … + k5 r¹⁰, r in half diagonals (same polynomial as LensPoly).
//                uK5.y = rMono, end of the monotonic range; uK5.z = f(rMono), largest radius with a
//                preimage.
//   uColor       TCA scale of R and B, TCA on, vignetting on.
//   uVig         Vignetting polynomial k1..k3.
//   uMode        0 image, 1 coverage, 2 / 3 debug: C.x / C.y as 16 bits (see uDebug).
//   uDebug       x, y: the encoded value is (coord + x) · y, high byte in R, low byte in G. z >
//                0.5: output magenta when a texel outside uTexRect is needed.
//   uTaps        Samples per axis, 1 or 2. 2 prefilters a source one level finer than the output.
//   uDither      z = on, w = salt (see quantize8). Images only.
//
// Output, premultiplied
//   Image: (rgb, 1), 8 bits, dithered. Pixels without a preimage stay opaque: beyond the fold the
//   radius is clamped to rMono, w ≤ 0 is evaluated at w = 1e-6.
//   Coverage: (c, c, c, c), 0 without a preimage.
//   Debug: (high byte, low byte, 0, 1), or (1, 1, 1, 1) without a preimage.
//
// Vignetting is corrected in linear light, as Lensfun defines it. Interpolation works on encoded
// values.

#include <flutter/runtime_effect.glsl>

precision highp float;

// Largest vectors first, to avoid alignment padding. Uniforms are bound by name.
uniform vec4 uRowX;
uniform vec4 uRowY;
uniform vec4 uRowW;
uniform vec4 uLens;
uniform vec4 uK1234;
uniform vec4 uK5;
uniform vec4 uSrcFrame;
uniform vec4 uTexRect;
uniform vec4 uClampRect;
uniform vec4 uColor;
uniform vec4 uVig;
uniform vec4 uDebug;
uniform vec4 uDither;
uniform vec2 uSrcTexels;
uniform vec2 uSrcScale;
uniform float uMode;
uniform float uTaps;

uniform sampler2D uInput;

out vec4 fragColor;

#ifdef WIDE
#include "wide.frag"
#define TEXEL4(tex, t, tsz) vec4(TEXEL(tex, t, tsz), 1.0)
#else
#define TOP 1.0
#define LINEAR_TOP 1.0
#define TEXEL4(tex, t, tsz) texture(tex, ((t) + 0.5) / (tsz))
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

// Must equal kWarpNewtonIterations in Dart.
const int NEWTON_ITERATIONS = 8;

float lensG(float r) {
    float r2 = r * r;
    return 1.0 + r2 * (uK1234.x + r2 * (uK1234.y + r2 * (uK1234.z + r2 * (uK1234.w + r2 * uK5.x))));
}

// f'(ρ) = d/dρ [ρ·g(ρ)]
float lensDf(float r) {
    float r2 = r * r;
    return 1.0 + r2 * (3.0 * uK1234.x + r2 * (5.0 * uK1234.y + r2 * (7.0 * uK1234.z
        + r2 * (9.0 * uK1234.w + r2 * 11.0 * uK5.x))));
}

// Texel at integer index idx of the layer. Sets oob and clamps when it is outside uTexRect.
vec4 fetchTexel(vec2 idx, inout float oob) {
    vec2 tsz = max(uTexRect.zw, vec2(1.0));
    vec2 t = idx - uTexRect.xy;
    if (t.x < 0.0 || t.y < 0.0 || t.x > tsz.x - 1.0 || t.y > tsz.y - 1.0) oob = 1.0;
    t = clamp(t, vec2(0.0), tsz - vec2(1.0));
    return TEXEL4(uInput, t, tsz);
}

// Bilinear sample of the input layer at c (C coordinates).
vec4 sampleLayer(vec2 c, inout float oob) {
    vec2 texels = max(uSrcTexels, vec2(1.0));
    // Layer pixel coordinates, clamped to the outer texel centers.
    vec2 px = clamp((c - uSrcFrame.xy) * uSrcScale, vec2(0.5), texels - vec2(0.5));
    vec2 u = px - 0.5;
    vec2 i0 = floor(u);
    vec2 f = u - i0;
    vec2 i1 = min(i0 + 1.0, texels - 1.0);
    vec4 t00 = fetchTexel(i0, oob);
    vec4 t10 = fetchTexel(vec2(i1.x, i0.y), oob);
    vec4 t01 = fetchTexel(vec2(i0.x, i1.y), oob);
    vec4 t11 = fetchTexel(i1, oob);
    return mix(mix(t00, t10, f.x), mix(t01, t11, f.x), f.y);
}

vec4 encodeDebug(float v, bool valid) {
    if (!valid) return vec4(1.0);
    float e = clamp(floor((v + uDebug.x) * uDebug.y + 0.5), 0.0, 65534.0);
    float hi = floor(e / 256.0);
    float lo = e - hi * 256.0;
    return vec4(hi / 255.0, lo / 255.0, 0.0, 1.0);
}

// Maps an output LOD pixel position to L0 pixels in C. valid: it has a preimage. rOut: radius in
// lens-corrected space, in half diagonals, for vignetting.
vec2 toCanonical(vec2 p, out bool valid, out float rOut) {
    vec3 q = vec3(p, 1.0);
    float w = dot(uRowW.xyz, q);
    valid = w > 0.0;
    float ws = max(w, 1e-6);
    vec2 xl = vec2(dot(uRowX.xyz, q), dot(uRowY.xyz, q)) / ws;

    // Inverse lens: solves ρ·g(ρ) = rOut, the same polynomial as LensPoly.invertRadial in Dart.
    vec2 o = uLens.xy;
    float radius = max(uLens.z, 1e-6);
    vec2 d = xl - o;
    float len = length(d);
    rOut = len / radius;
    vec2 c = xl;
    if (uLens.w > 0.5 && len > 1e-9) {
        float rMono = uK5.y;
        float rho;
        if (rOut > uK5.z) {
            // Beyond the fold there is no preimage.
            valid = false;
            rho = rMono;
        } else {
            rho = clamp(rOut / max(lensG(rOut), 1e-3), 0.0, rMono);
            for (int i = 0; i < NEWTON_ITERATIONS; i++) {
                float f = rho * lensG(rho) - rOut;
                rho = clamp(rho - f / max(lensDf(rho), 1e-6), 0.0, rMono);
            }
        }
        c = o + d * (rho / rOut);
    }
    return c;
}

vec3 srgbToLinear(vec3 c) {
    return mix(c / 12.92,
               pow(max((c + 0.055) / 1.055, vec3(0.0)), vec3(2.4)),
               step(0.04045, c));
}

vec3 linearToSrgb(vec3 c) {
    return mix(c * 12.92,
               1.055 * pow(max(c, vec3(0.0)), vec3(1.0 / 2.4)) - 0.055,
               step(0.0031308, c));
}

// Clamps outside the source. TCA moves only the R and B samples.
vec3 sampleImage(vec2 c, float rOut, inout float oob) {
    vec2 o = uLens.xy;
    vec2 lo = uClampRect.xy;
    vec2 hi = uClampRect.xy + uClampRect.zw;
    vec2 cg = clamp(c, lo, hi);
    vec3 color;
    if (uColor.z > 0.5) {
        vec2 cr = clamp(o + (c - o) * uColor.x, lo, hi);
        vec2 cb = clamp(o + (c - o) * uColor.y, lo, hi);
        color = vec3(sampleLayer(cr, oob).r,
                     sampleLayer(cg, oob).g,
                     sampleLayer(cb, oob).b);
    } else {
        color = sampleLayer(cg, oob).rgb;
    }
    // Lensfun stores the natural falloff; divide by it in linear light.
    if (uColor.w > 0.5) {
        float r2 = rOut * rOut;
        float poly = 1.0 + r2 * (uVig.x + r2 * (uVig.y + r2 * uVig.z));
        vec3 lin = srgbToLinear(clamp(color, 0.0, TOP)) / max(poly, 0.01);
        color = linearToSrgb(clamp(lin, 0.0, LINEAR_TOP));
    }
    return clamp(color, 0.0, TOP);
}

void main() {
    // Snap to the pixel center: on Impeller FlutterFragCoord is interpolated and off in the last
    // bits.
    vec2 fc = floor(FlutterFragCoord().xy) + 0.5;
    bool valid;
    float rOut;

    if (uMode > 1.5) {
        vec2 c = toCanonical(fc, valid, rOut);
        fragColor = encodeDebug(uMode < 2.5 ? c.x : c.y, valid);
        return;
    }

    // The loop bound must be a constant. The step 1 / n is selected, not divided: GPU division may
    // not round correctly, and n = 1 must give an offset of exactly 0 and a weight of exactly 1.
    int taps = uTaps > 1.5 ? 2 : 1;
    float invN = uTaps > 1.5 ? 0.5 : 1.0;
    vec3 color = vec3(0.0);
    float cov = 0.0;
    float oob = 0.0;
    for (int a = 0; a < 2; a++) {
        if (a >= taps) break;
        for (int b = 0; b < 2; b++) {
            if (b >= taps) break;
            vec2 p = fc + (vec2(float(a), float(b)) + 0.5) * invN - 0.5;
            vec2 c = toCanonical(p, valid, rOut);
            if (uMode > 0.5) {
                // Coverage: premultiplied white, read from alpha. 0 without a preimage.
                if (valid) cov += clamp(sampleLayer(c, oob).a, 0.0, 1.0);
            } else {
                color += sampleImage(c, rOut, oob);
            }
        }
    }
    if (uDebug.z > 0.5 && oob > 0.5) {
        fragColor = vec4(1.0, 0.0, 1.0, 1.0);
        return;
    }
    float inv = invN * invN;
    if (uMode > 0.5) {
        fragColor = vec4(clamp(cov * inv, 0.0, 1.0));
    } else {
        fragColor = vec4(quantize8(color * inv, fc - 0.5), 1.0);
    }
}
