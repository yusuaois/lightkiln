// Second sharpen pass, in output space; sharpening is the last step of the render graph.
//
// An unsharp mask on luma only. The blur is a separable discrete Gaussian with σ = radius:
// sharpen_blur.frag blurs horizontally, this pass vertically. Overshoot is limited softly by the
// luma range of the 3×3 neighborhood.
//
// Coordinates are pixels of the output layer. To draw a tile, Dart translates the canvas. Samples
// are taken by layer pixel index and clamped to the layer, and fractional positions are
// interpolated here, so whole-layer and tiled renders match bit for bit.
//
// Inputs
//   uImage      Image after the local adjustments, sRGB-encoded, premultiplied, alpha = 1; the part
//               uInRect of the layer. Bind with FilterQuality.none.
//   uBlur       Output of sharpen_blur.frag: horizontally blurred luma in 16 bits, R = high byte, G
//               = low byte; the part uBlurRect of the layer. FilterQuality.none.
//   uInRect     Pixel rectangle of the layer that uImage holds: x, y, width, height. For a tile,
//               the tile expanded by sharpenHalo and clipped to the layer.
//   uBlurRect   Same for uBlur. At least the drawn rectangle expanded by uTaps above and below.
//   uValidRect  Valid range of the layer in pixels: left, top, right, bottom.
//   uKernel     Half of the Gaussian: uKernel[i / 4][i % 4] is the weight at offset ±i.
//   uTaps       Half width of the kernel, 1..9.
//   uAmount     Gain of the detail (sharpenGain).
//   uRadius     Radius in rendered pixels, L0 radius / 2^k. The gradient for masking is taken at
//               ±uRadius.
//   uMasking    Edge masking, 0..1. 0 sharpens everything, higher values only strong edges.
//   uHalo       Overshoot limit: an excess e over the 3×3 range [min, max] becomes e·L / (e + L),
//               with L = uHalo.x + uHalo.y·(max − min).
//
// Output: (rgb + ΔY, 1), sRGB-encoded.
//
// Works on sRGB-encoded values. Adding the same ΔY to all channels changes only the luma, so color
// edges get no colored halos.

#include <flutter/runtime_effect.glsl>
precision highp float;

uniform vec4  uInRect;
uniform vec4  uBlurRect;
uniform vec4  uValidRect;
uniform vec4  uKernel[3];
uniform float uTaps;
uniform float uAmount;
uniform float uRadius;      // Pixels
uniform float uMasking;     // 0-1
uniform vec2  uHalo;

uniform sampler2D uImage;
uniform sampler2D uBlur;

out vec4 fragColor;

float luma(vec3 c) { return dot(c, vec3(0.2126, 0.7152, 0.0722)); }

vec2 clampValid(vec2 idx) {
    return clamp(idx, uValidRect.xy, max(uValidRect.zw - 1.0, uValidRect.xy));
}

// Texel of the layer at integer index idx, clamped to the valid range.
vec3 fetchTexel(vec2 idx) {
    vec2 tsz = max(uInRect.zw, vec2(1.0));
    vec2 t = clamp(clampValid(idx) - uInRect.xy, vec2(0.0), tsz - vec2(1.0));
    return texture(uImage, (t + 0.5) / tsz).rgb;
}

// Horizontally blurred luma at layer index idx, clamped to the valid range.
float fetchBlur(vec2 idx) {
    vec2 tsz = max(uBlurRect.zw, vec2(1.0));
    vec2 t = clamp(clampValid(idx) - uBlurRect.xy, vec2(0.0), tsz - vec2(1.0));
    vec2 hl = floor(texture(uBlur, (t + 0.5) / tsz).rg * 255.0 + 0.5);
    return (hl.x * 256.0 + hl.y) / 65535.0;
}

// Bilinear luma at layer position p, clamped to the outer texel centers of the valid range.
float sampleLuma(vec2 p) {
    vec2 lo = uValidRect.xy + 0.5;
    vec2 hi = max(uValidRect.zw - 0.5, lo);
    vec2 u = clamp(p, lo, hi) - 0.5;
    vec2 i0 = floor(u);
    vec2 f = u - i0;
    vec2 i1 = min(i0 + 1.0, max(uValidRect.zw - 1.0, uValidRect.xy));
    float t00 = luma(fetchTexel(i0));
    float t10 = luma(fetchTexel(vec2(i1.x, i0.y)));
    float t01 = luma(fetchTexel(vec2(i0.x, i1.y)));
    float t11 = luma(fetchTexel(i1));
    return mix(mix(t00, t10, f.x), mix(t01, t11, f.x), f.y);
}

void main() {
    vec2 p = floor(FlutterFragCoord().xy) + 0.5;
    vec2 idx = floor(p);
    vec3 orig = fetchTexel(idx);
    float y = luma(orig);

    // ---- Vertical blur ----
    float blur = uKernel[0].x * fetchBlur(idx);
    for (int i = 1; i <= 9; i++) {
        if (float(i) > uTaps) break;
        float w = uKernel[i / 4][i - (i / 4) * 4];
        blur += w * (fetchBlur(idx - vec2(0.0, float(i))) + fetchBlur(idx + vec2(0.0, float(i))));
    }
    float detail = y - blur;

    // ---- Edge masking: luma gradient at ±r ----
    float r = max(uRadius, 0.0);
    float gx = sampleLuma(p + vec2(r, 0.0)) - sampleLuma(p - vec2(r, 0.0));
    float gy = sampleLuma(p + vec2(0.0, r)) - sampleLuma(p - vec2(0.0, r));
    float grad = length(vec2(gx, gy));
    // masking = 0 gives mask = 1 everywhere. Higher values keep only strong edges.
    float edge = smoothstep(0.0, max(mix(1.0, 0.15, uMasking), 1e-3), grad);
    float mask = mix(1.0, edge, uMasking);

    float ys = y + uAmount * detail * mask;

    // ---- Overshoot limit ----
    float mn = y;
    float mx = y;
    for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
            float v = luma(fetchTexel(idx + vec2(float(dx), float(dy))));
            mn = min(mn, v);
            mx = max(mx, v);
        }
    }
    float lim = max(uHalo.x + uHalo.y * (mx - mn), 1e-4);
    if (ys > mx) {
        float e = ys - mx;
        ys = mx + e * lim / (e + lim);
    } else if (ys < mn) {
        float e = mn - ys;
        ys = mn - e * lim / (e + lim);
    }

    fragColor = vec4(clamp(orig + (ys - y), 0.0, 1.0), 1.0);
}
