// Second chroma denoise step, in canonical space: a cross-bilateral filter on low-resolution
// chroma, guided by luma.
//
// The input comes from denoise_chroma_down.frag (f = 2 or 4), or is the RGB of the canonical layer
// when f = 1 (uDirect = 1). The kernel is a dense discrete Gaussian. Range weights multiply chroma
// and luma similarity: at high strength the chroma σ exceeds the difference across a color edge,
// and chroma alone would let color bleed.
//
// Coordinates are pixels of the low-resolution layer and samples are clamped to its valid range, so
// whole-layer and tiled renders match bit for bit.
//
// Inputs
//   uImage      FilterQuality.none. uDirect = 0: texture of double width from
//               denoise_chroma_down.frag. uDirect = 1: sRGB-encoded canonical layer.
//   uInRect     Rectangle in low-resolution pixels that uImage covers: x, y, width, height.
//   uValidRect  Valid range of the low-resolution layer in pixels: left, top, right, bottom.
//   uKernel     1D spatial weights, normalized in Dart: uKernel[j / 4][j % 4] is the weight at
//               offset j − uTaps. The 2D weight is a product.
//   uTaps       Half width of the kernel, 1..7.
//   uInv2s2     k = 1 / (2σ²) of the range weights exp(−d²·k): x for chroma, y for luma
//               differences. Computed in Dart because GPU division may not round correctly.
//   uDirect     1 = the input is RGB, 0 = reduced chroma and luma.
//
// Output: filtered (Cb, Cr) in 12 bits, packed like the even columns of denoise_chroma_down.frag.
// Alpha = 1.
//
// Works in YCbCr (BT.709 coefficients) of sRGB-encoded values.

#include <flutter/runtime_effect.glsl>
precision highp float;

uniform vec4  uInRect;
uniform vec4  uValidRect;
uniform vec4  uKernel[4];
uniform float uTaps;
uniform vec2  uInv2s2;
uniform float uDirect;

uniform sampler2D uImage;

out vec4 fragColor;

#ifdef WIDE
#include "core/wide.frag"
#else
#define TEXEL(tex, t, tsz) texture(tex, ((t) + 0.5) / (tsz)).rgb
#define STORE_CHROMA(c) (c)
#define LOAD_LUMA(y) (y)
#define LOAD_CHROMA(c) (c)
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

vec2 unpackChroma(vec3 t) {
    vec3 b = floor(t * 255.0 + 0.5);
    float loX = floor(b.z / 16.0);
    float loY = b.z - loX * 16.0;
    return vec2(b.x * 16.0 + loX, b.y * 16.0 + loY) / 4095.0;
}

float unpackLuma(vec3 t) {
    vec2 b = floor(t.rg * 255.0 + 0.5);
    return (b.x * 256.0 + b.y) / 65535.0;
}

// (Y, Cb, Cr) of the low-resolution layer at index idx, clamped to the valid range.
vec3 fetchCell(vec2 idx) {
    vec2 i = clamp(idx, uValidRect.xy, max(uValidRect.zw - 1.0, uValidRect.xy));
    vec2 csz = max(uInRect.zw, vec2(1.0));
    vec2 c = clamp(i - uInRect.xy, vec2(0.0), csz - vec2(1.0));
    if (uDirect > 0.5) return rgb2ycbcr(TEXEL(uImage, c, csz));
    vec2 tsz = vec2(2.0 * csz.x, csz.y);
    vec2 tc = vec2(2.0 * c.x, c.y);
    vec2 ch = LOAD_CHROMA(unpackChroma(texture(uImage, (tc + 0.5) / tsz).rgb));
    float y = LOAD_LUMA(unpackLuma(texture(uImage, (tc + vec2(1.5, 0.5)) / tsz).rgb));
    return vec3(y, ch);
}

void main() {
    vec2 idx = floor(FlutterFragCoord().xy);
    vec3 c0 = fetchCell(idx);
    vec2 acc = vec2(0.0);
    float sumW = 0.0;
    // SkSL (ES2) allows only loop variables and constants in array indices.
    for (int j = 0; j < 15; j++) {
        if (float(j) > 2.0 * uTaps) break;
        float wy = uKernel[j / 4][j - (j / 4) * 4];
        for (int i = 0; i < 15; i++) {
            if (float(i) > 2.0 * uTaps) break;
            float wx = uKernel[i / 4][i - (i / 4) * 4];
            vec3 c = fetchCell(idx + vec2(float(i), float(j)) - uTaps);
            vec2 dc = c.yz - c0.yz;
            float dyl = c.x - c0.x;
            float w = wx * wy * exp(-dot(dc, dc) * uInv2s2.x - dyl * dyl * uInv2s2.y);
            acc += c.yz * w;
            sumW += w;
        }
    }
    vec2 outC = sumW > 0.0 ? acc / sumW : c0.yz;
    fragColor = vec4(packChroma(STORE_CHROMA(outC)), 1.0);
}
