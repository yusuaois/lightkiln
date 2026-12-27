// Last denoise step, luma and chroma, in canonical space before the retouch layers.
//
// - Luma: a bilateral filter. The spatial kernel is a discrete Gaussian defined in L0 pixels (σ =
//   1.5 L0 px / 2^k), so every LOD covers the same area.
// - Chroma: upsamples the low-resolution chroma from denoise_chroma_down.frag → denoise_chroma.frag
//   (factor f). The four bilinear neighbors are weighted by luma and chroma similarity, so color
//   does not bleed across edges. Falls back to bilinear when the weights sum to 0.
//
// Coordinates are layer pixels, whichever region is drawn, and samples are clamped to the layer.
// The low-resolution grid is anchored at the layer origin: pixel I covers [f·I, f·I + f), its
// center is at (I + 0.5)·f. Whole-layer and tiled renders match bit for bit.
//
// Inputs
//   uImage       Part of the layer, sRGB-encoded, premultiplied, alpha = 1. FilterQuality.none.
//   uInRect      Pixel rectangle of the layer that uImage holds: x, y, width, height. Must contain
//                the output rectangle expanded by denoiseHalo, clipped to the layer.
//   uValidRect   Valid range of the layer in pixels: left, top, right, bottom.
//   uLumaKernel  1D spatial weights: uLumaKernel[j / 4][j % 4] is the weight at offset j −
//                uLumaTaps. The 2D weight is a product.
//   uLumaTaps    Half width of the luma kernel, 1..4.
//   uLumaInv2s2  k = 1 / (2σ²) of the luma range weight exp(−d²·k), σ in encoded luma. Computed in
//                Dart because GPU division may not round correctly.
//   uLuma        Mix ratio of luma denoising, 0..1. 0 = off.
//   uChroma      Part of the output of denoise_chroma.frag, FilterQuality.none. Bind a placeholder
//                when uColor = 0.
//   uChromaRect  Pixel rectangle of the low-resolution layer that uChroma holds: x, y, width,
//                height.
//   uLowSize     Size of the low-resolution layer, ceil(layer / f).
//   uFactor      f: 1, 2 or 4.
//   uGuide       σ of the upsampling guide, at least 1e-4: x for luma, y for chroma differences.
//   uColor       Mix ratio of chroma denoising, 0..1. 0 = off.
//   uDither      x, y = 0 (the canvas is already translated); z = on; w = salt (see quantize8).
//
// Output: (rgb, 1), 8 bits, dithered. Returns the center pixel exactly when both parts are off.
//
// Works in YCbCr (BT.709 coefficients) of sRGB-encoded values, without converting to linear light.

#include <flutter/runtime_effect.glsl>
precision highp float;

uniform vec4  uInRect;
uniform vec4  uValidRect;
uniform vec4  uLumaKernel[3];
uniform float uLumaTaps;
uniform float uLumaInv2s2;
uniform float uLuma;
uniform vec4  uChromaRect;
uniform vec2  uLowSize;
uniform float uFactor;
uniform vec2  uGuide;
uniform float uColor;
uniform vec4  uDither;

uniform sampler2D uImage;
uniform sampler2D uChroma;

out vec4 fragColor;

#ifdef WIDE
#include "core/wide.frag"
#define STORE(v) quantize8(v, vec2(0.0))
#else
#define TEXEL(tex, t, tsz) texture(tex, ((t) + 0.5) / (tsz)).rgb
#define STORE(v) (v)
#define LOAD_CHROMA(c) (c)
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

float luma(vec3 c) { return dot(c, vec3(0.2126, 0.7152, 0.0722)); }

vec3 rgb2ycbcr(vec3 c) {
    float y  = luma(c);
    float cb = (c.b - y) * 0.5389 + 0.5;
    float cr = (c.r - y) * 0.6350 + 0.5;
    return vec3(y, cb, cr);
}
vec3 ycbcr2rgb(vec3 ycc) {
    float y = ycc.x;
    float cb = ycc.y - 0.5;
    float cr = ycc.z - 0.5;
    float r = y + cr * 1.5748;
    float b = y + cb * 1.8556;
    float g = (y - 0.2126 * r - 0.0722 * b) / 0.7152;
    return vec3(r, g, b);
}

vec2 unpackChroma(vec3 t) {
    vec3 b = floor(t * 255.0 + 0.5);
    float loX = floor(b.z / 16.0);
    float loY = b.z - loX * 16.0;
    return vec2(b.x * 16.0 + loX, b.y * 16.0 + loY) / 4095.0;
}

// Texel of the layer at integer index idx, clamped to the valid range.
vec3 fetchTexel(vec2 idx) {
    vec2 i = clamp(idx, uValidRect.xy, max(uValidRect.zw - 1.0, uValidRect.xy));
    vec2 tsz = max(uInRect.zw, vec2(1.0));
    vec2 t = clamp(i - uInRect.xy, vec2(0.0), tsz - vec2(1.0));
    return TEXEL(uImage, t, tsz);
}

// Chroma of the low-resolution layer at index idx, clamped to the layer.
vec2 fetchLow(vec2 idx) {
    vec2 i = clamp(idx, vec2(0.0), max(uLowSize - 1.0, vec2(0.0)));
    vec2 tsz = max(uChromaRect.zw, vec2(1.0));
    vec2 t = clamp(i - uChromaRect.xy, vec2(0.0), tsz - vec2(1.0));
    return LOAD_CHROMA(unpackChroma(texture(uChroma, (t + 0.5) / tsz).rgb));
}

// Luma guide of a low-resolution pixel: mean luma of the central 2×2 pixels of its block, or the
// pixel itself when f = 1. cell must be inside the layer.
float guideLuma(vec2 cell, float f) {
    if (f < 1.5) return luma(fetchTexel(cell));
    vec2 c = cell * f + (f * 0.5 - 1.0);
    return 0.25 * (luma(fetchTexel(c)) + luma(fetchTexel(c + vec2(1.0, 0.0))) +
                   luma(fetchTexel(c + vec2(0.0, 1.0))) + luma(fetchTexel(c + vec2(1.0, 1.0))));
}

void main() {
    vec2 idx = floor(FlutterFragCoord().xy);
    vec3 centerRgb = fetchTexel(idx);
    vec3 centerYcc = rgb2ycbcr(centerRgb);

    if (uLuma < 0.001 && uColor < 0.001) {
        fragColor = vec4(STORE(centerRgb), 1.0);
        return;
    }

    // ---- Luma: bilateral ----
    float outY = centerYcc.x;
    if (uLuma > 0.001) {
        float accY = 0.0;
        float sumWY = 0.0;
        // SkSL (ES2) allows only loop variables and constants in array indices.
        for (int j = 0; j < 9; j++) {
            if (float(j) > 2.0 * uLumaTaps) break;
            float wy = uLumaKernel[j / 4][j - (j / 4) * 4];
            for (int i = 0; i < 9; i++) {
                if (float(i) > 2.0 * uLumaTaps) break;
                float wx = uLumaKernel[i / 4][i - (i / 4) * 4];
                float y = luma(fetchTexel(idx + vec2(float(i), float(j)) - uLumaTaps));
                float dY = y - centerYcc.x;
                float w = wx * wy * exp(-dY * dY * uLumaInv2s2);
                accY += y * w;
                sumWY += w;
            }
        }
        if (sumWY > 0.0) outY = mix(centerYcc.x, accY / sumWY, uLuma);
    }

    // ---- Chroma: guided upsampling ----
    vec2 outC = centerYcc.yz;
    if (uColor > 0.001) {
        float f = max(uFactor, 1.0);
        vec2 u = (idx + 0.5) / f - 0.5;
        vec2 i0 = floor(u);
        vec2 fr = u - i0;
        vec2 hiCell = max(uLowSize - 1.0, vec2(0.0));
        float sy = max(uGuide.x, 1e-4);
        float sc = max(uGuide.y, 1e-4);
        vec2 acc = vec2(0.0);
        float sumW = 0.0;
        vec2 accB = vec2(0.0);
        for (int b = 0; b < 2; b++) {
            for (int a = 0; a < 2; a++) {
                vec2 o = vec2(float(a), float(b));
                vec2 cell = clamp(i0 + o, vec2(0.0), hiCell);
                float bil = (a == 0 ? 1.0 - fr.x : fr.x) * (b == 0 ? 1.0 - fr.y : fr.y);
                vec2 c = fetchLow(cell);
                float dY = centerYcc.x - guideLuma(cell, f);
                vec2 dC = centerYcc.yz - c;
                float w = bil * exp(-dY * dY / (2.0 * sy * sy)) * exp(-dot(dC, dC) / (2.0 * sc * sc));
                acc += c * w;
                sumW += w;
                accB += c * bil;
            }
        }
        vec2 filtered = sumW > 1e-6 ? acc / sumW : accB;
        outC = mix(centerYcc.yz, filtered, uColor);
    }

    vec3 outRgb = ycbcr2rgb(vec3(outY, outC));
    fragColor = vec4(quantize8Near(outRgb, centerRgb, idx), 1.0);
}
