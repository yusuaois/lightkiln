// Develop: global grading in output space, after geometry_warp and before the local adjustments.
//
// Inputs
//   uImage       Output of geometry_warp, sRGB-encoded, premultiplied, alpha = 1. Same size as the
//                canvas, FilterQuality.none.
//   uSize        Canvas size in pixels.
//   uExposure    Exposure in EV, −5..5.
//   uTempScale   Temperature, (K − 5500) / 4500, clamped to [−1, 1].
//   uTint        Tint, slider / 100.
//   uTone[32], uToneInfo
//                Tone curve composed in Dart from contrast, highlights, shadows, whites and blacks,
//                see applyTone.
//   uSaturation, uVibrance
//                Slider / 100, −1..1.
//   uHue*, uSat*, uLum*
//                HSL in eight bands (red, orange, yellow, green | cyan, blue, purple, magenta),
//                slider / 100.
//   uLut, uLutB  3D LUTs as HALD strips: N blocks of N×N side by side, sRGB-encoded. uLutSize = N,
//                uHasLut turns one on, uLutIntensity is the mix ratio. Bind uImage as a placeholder
//                when unused.
//   uCurve       Curve table, 256×5, 8 bits (curve_baker.dart). Row 0 master, 1–3 R / G / B, 4
//                lightness. uHasCurve turns it on.
//   uGrain*      Grain, see applyGrain.
//   uDither      x, y = pixel index of the rectangle's top-left corner in the output layer at this
//                LOD; z = on; w = salt (see quantize8).
//
// Output: (rgb, 1), sRGB-encoded, 8 bits, dithered. Channels that change by less than 1/8 level
// return the input exactly.
//
// The canvas is the whole output layer or one rectangle of it, unscaled, and maps 1:1 to the texels
// of uImage. The grain position is pixel center · 2^k + the L0 origin of the rectangle. The center
// is snapped first and all terms are exact in float32, so whole-layer and tiled renders get the
// same grain.
//
// Color space of each step, in order
//   1. sRGB → linear.
//   2. White balance, exposure: linear light.
//   3. Tone curve: looked up on perceptual luminance, scales linear RGB.
//   4. Clamp to [0, 1] and encode.
//   5. Curves, HSL, saturation and vibrance, LUTs, grain: sRGB-encoded values.

#include <flutter/runtime_effect.glsl>

precision highp float;

// ---- Basic adjustments ----
uniform vec2  uSize;
uniform float uExposure;
uniform float uTempScale;
uniform float uTint;
uniform float uSaturation;
uniform float uVibrance;

// ---- Tone curve inputs, see applyTone ----
uniform vec4  uTone[32];
uniform vec2  uToneInfo;

// ---- HSL: red, orange, yellow, green, cyan, blue, purple, magenta ----
uniform vec4  uHueROYG;
uniform vec4  uHueCBPM;
uniform vec4  uSatROYG;
uniform vec4  uSatCBPM;
uniform vec4  uLumROYG;
uniform vec4  uLumCBPM;

// ---- LUT A ----
uniform float uLutIntensity;
uniform float uLutSize;
uniform float uHasLut;
// ---- LUT B ----
uniform float uLutIntensityB;
uniform float uLutSizeB;
uniform float uHasLutB;

// ---- Curves ----
uniform float uHasCurve;         // On when > 0.5

// ---- Grain ----
uniform float uGrainAmount;      // Strength, 0–1
uniform float uGrainSize;        // Relative size, 0.1–10
uniform float uGrainShadowThr;   // Shadow threshold, 0–1
uniform float uGrainHighlightThr;// Highlight threshold, 0–1
uniform float uGrainShadowStr;   // Strength ratio in the shadows
uniform float uGrainHighlightStr;// Strength ratio in the highlights
uniform float uGrainShadowSize;  // Size ratio in the shadows
uniform float uGrainHighlightSize;// Size ratio in the highlights
uniform float uGrainRedRatio;    // Red channel factor
uniform float uGrainBlueRatio;   // Blue channel factor
uniform float uGrainCorrelation; // Correlation between channels
uniform float uGrainColorPreserve;// Color preservation

// ---- Grain position: the noise lives in output L0 coordinates and does not depend on the LOD ----
// At LOD k a pixel takes the mean of the L0 noise over its 2^k footprint.
uniform float uGrainOriginX;     // L0 x of the drawn rectangle's left edge
uniform float uGrainOriginY;     // L0 y of the drawn rectangle's top edge
uniform float uGrainLodScale;    // L0 pixels per rendered pixel (2^k)
uniform float uGrainRefHeight;   // Reference height for the grain size, in L0 pixels

// ---- Quantization dither, see quantize8 ----
uniform vec4  uDither;

uniform sampler2D uImage;
uniform sampler2D uLut;          // LUT A
uniform sampler2D uLutB;         // LUT B
uniform sampler2D uCurve;

out vec4 fragColor;

#ifdef WIDE
#include "core/wide.frag"
#else
#define TOP 1.0
#define LINEAR_TOP 1.0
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

// ---- Color space ----
vec3 srgbToLinear(vec3 c) {
    bvec3 cutoff = lessThanEqual(c, vec3(0.04045));
    vec3 lo = c / 12.92;
    vec3 hi = pow(max((c + 0.055) / 1.055, vec3(0.0)), vec3(2.4));
    return mix(hi, lo, vec3(cutoff));
}
vec3 linearToSrgb(vec3 c) {
    c = clamp(c, 0.0, LINEAR_TOP);
    bvec3 cutoff = lessThanEqual(c, vec3(0.0031308));
    vec3 lo = c * 12.92;
    vec3 hi = 1.055 * pow(c, vec3(1.0 / 2.4)) - 0.055;
    return mix(hi, lo, vec3(cutoff));
}
float luma(vec3 c) { return dot(c, vec3(0.2126, 0.7152, 0.0722)); }

// ---- HSL conversion ----
vec3 rgb2hsl(vec3 c) {
    float maxC = max(max(c.r, c.g), c.b);
    float minC = min(min(c.r, c.g), c.b);
    float d = maxC - minC;
    float l = (maxC + minC) * 0.5;
    float h = 0.0, s = 0.0;
    if (d > 1e-5) {
        s = (l < 0.5) ? d / (maxC + minC) : d / max(2.0 - maxC - minC, 1e-5);
        if (maxC == c.r)      h = (c.g - c.b) / d + (c.g < c.b ? 6.0 : 0.0);
        else if (maxC == c.g) h = (c.b - c.r) / d + 2.0;
        else                  h = (c.r - c.g) / d + 4.0;
        h /= 6.0;
    }
    return vec3(h, s, l);
}

float h2c(float p, float q, float t) {
    if (t < 0.0) t += 1.0;
    if (t > 1.0) t -= 1.0;
    if (t < 1.0/6.0) return p + (q - p) * 6.0 * t;
    if (t < 0.5)     return q;
    if (t < 2.0/3.0) return p + (q - p) * (2.0/3.0 - t) * 6.0;
    return p;
}

vec3 hsl2rgb(vec3 hsl) {
    if (hsl.y < 1e-5) return vec3(hsl.z);
    float q = hsl.z < 0.5 ? hsl.z * (1.0 + hsl.y) : hsl.z + hsl.y - hsl.z * hsl.y;
    float p = 2.0 * hsl.z - q;
    return vec3(h2c(p, q, hsl.x + 1.0/3.0),
                h2c(p, q, hsl.x),
                h2c(p, q, hsl.x - 1.0/3.0));
}

// ---- HSL in eight bands: red, orange, yellow, green, cyan, blue, purple, magenta ----
const float HC0 = 0.0;     // R   0°
const float HC1 = 0.0833;  // O   30°
const float HC2 = 0.1667;  // Y   60°
const float HC3 = 0.3333;  // G   120°
const float HC4 = 0.5;     // C   180°
const float HC5 = 0.6667;  // B   240°
const float HC6 = 0.792;   // P   285°
const float HC7 = 0.903;   // M   325°

// Component i (0..7) of two vec4: 0–3 = red to green, 4–7 = cyan to magenta.
float pickBand(vec4 a, vec4 b, int i) {
    if (i == 0) return a.x;
    if (i == 1) return a.y;
    if (i == 2) return a.z;
    if (i == 3) return a.w;
    if (i == 4) return b.x;
    if (i == 5) return b.y;
    if (i == 6) return b.z;
    return b.w;
}

vec3 applyHsl8(vec3 rgb) {
    vec3 hsl = rgb2hsl(rgb);
    float h = hsl.x;

    int iA; int iB; float t;
    if      (h < HC1) { iA = 0; iB = 1; t = (h - HC0) / (HC1 - HC0); }
    else if (h < HC2) { iA = 1; iB = 2; t = (h - HC1) / (HC2 - HC1); }
    else if (h < HC3) { iA = 2; iB = 3; t = (h - HC2) / (HC3 - HC2); }
    else if (h < HC4) { iA = 3; iB = 4; t = (h - HC3) / (HC4 - HC3); }
    else if (h < HC5) { iA = 4; iB = 5; t = (h - HC4) / (HC5 - HC4); }
    else if (h < HC6) { iA = 5; iB = 6; t = (h - HC5) / (HC6 - HC5); }
    else if (h < HC7) { iA = 6; iB = 7; t = (h - HC6) / (HC7 - HC6); }
    else              { iA = 7; iB = 0; t = (h - HC7) / (1.0  - HC7); }

    // Neighboring bands get weights (1 − t) and t, scaled by satW. The hue of gray is meaningless
    // and the hue of weakly saturated pixels is noise: no adjustment at s ≤ 0.02, full at s ≥ 0.20.
    // The second factor uses chroma (max − min channel). s jumps to 1 near white and black, which
    // would stain bright skies and add colored dots in the shadows. It is 1 from a chroma of 0.12
    // up.
    float chroma = max(max(rgb.r, rgb.g), rgb.b) - min(min(rgb.r, rgb.g), rgb.b);
    float satW = smoothstep(0.02, 0.20, hsl.y) * smoothstep(0.0, 0.12, chroma);
    float hAdj = satW * mix(pickBand(uHueROYG, uHueCBPM, iA),
                            pickBand(uHueROYG, uHueCBPM, iB), t);
    float sAdj = satW * mix(pickBand(uSatROYG, uSatCBPM, iA),
                            pickBand(uSatROYG, uSatCBPM, iB), t);
    float lAdj = satW * mix(pickBand(uLumROYG, uLumCBPM, iA),
                            pickBand(uLumROYG, uLumCBPM, iB), t);

    hsl.x = mod(hsl.x + hAdj * 0.083, 1.0);          // Hue, about ±30°
    hsl.y = clamp(hsl.y * (1.0 + sAdj), 0.0, 1.0);   // Saturation
    hsl.z = clamp(hsl.z + lAdj * 0.3,  0.0, 1.0);    // Lightness

    return hsl2rgb(hsl);
}

// ---- Basic adjustments ----
vec3 applyWB(vec3 c, float t, float tint) {
    return c * vec3(1.0 + t * 0.4, 1.0 - tint * 0.2, 1.0 - t * 0.4);
}
vec3 applyExposure(vec3 c, float ev) { return c * pow(2.0, ev); }
vec3 applySaturation(vec3 c, float s) { return mix(vec3(luma(c)), c, 1.0 + s); }
vec3 applyVibrance(vec3 c, float v) {
    float maxC = max(max(c.r, c.g), c.b);
    float minC = min(min(c.r, c.g), c.b);
    float chroma = maxC - minC;
    float skin = clamp((c.r - max(c.g, c.b)) * 2.0, 0.0, 1.0);
    float amount = v * (1.0 - chroma) * (1.0 - skin * 0.5);
    return mix(vec3(luma(c)), c, 1.0 + amount);
}

// ---- Tone curve: the same text in develop.frag and local_apply.frag, and in tone_curve.dart ----
// uTone holds 128 points F(vᵢ). vᵢ covers [0, 1.5], evenly spaced in u = ln(1 + v / 0.1), which is
// denser in the shadows. v is perceptual luminance: the sRGB encoding function applied to linear
// BT.709 luminance, extended above 1 by the same power function. F is monotone with F(0) = 0. Above
// v = 1.5, F is a line with slope uToneInfo.y. Skipped unless uToneInfo.x > 0.5. Scales linear RGB,
// which keeps the hue:
//   rgb *= P⁻¹(F(P(Y))) / Y
// SkSL allows only constants and loop indices as array indices, so the lookup sums all 128 points
// with hat weights. The result equals linear interpolation, as in ToneCurve.lookup.
const int TONE_VEC4 = 32;
#ifdef WIDE
const float TONE_VMAX = TOP;
#else
const float TONE_VMAX = 1.5;
#endif
const float TONE_KNEE = 0.1;

float toneEncode(float y) {
    return y <= 0.0031308 ? 12.92 * y : 1.055 * pow(max(y, 0.0), 1.0 / 2.4) - 0.055;
}

float toneDecode(float v) {
    return v <= 0.04045 ? v / 12.92 : pow(max((v + 0.055) / 1.055, 0.0), 2.4);
}

float toneLookup(float v) {
    float x = log(1.0 + clamp(v, 0.0, TONE_VMAX) / TONE_KNEE) / log(1.0 + TONE_VMAX / TONE_KNEE)
        * (float(TONE_VEC4 * 4) - 1.0);
    float acc = 0.0;
    for (int i = 0; i < TONE_VEC4; i++) {
        float k = float(i * 4);
        vec4 w = max(vec4(0.0), vec4(1.0) - abs(vec4(x) - vec4(k, k + 1.0, k + 2.0, k + 3.0)));
        acc += dot(w, uTone[i]);
    }
    return acc + max(v - TONE_VMAX, 0.0) * uToneInfo.y;
}

vec3 applyTone(vec3 lin) {
    if (uToneInfo.x < 0.5) return lin;
    float y = max(dot(lin, vec3(0.2126, 0.7152, 0.0722)), 1e-6);
    float y2 = toneDecode(toneLookup(toneEncode(y)));
    return lin * (y2 / y);
}
// ---- Tone curve (end) ----

// ---- 3D LUT ----
// HALD strip: N tiles of N×N side by side, N² wide and N high. Reads texel centers and interpolates
// trilinearly here.
vec3 sampleLutCell(float r, float g, float b, float N) {
    vec2 cellPos = vec2(b * N + r, g);
    vec2 texSize = vec2(N * N, N);
    return texture(uLut, (cellPos + 0.5) / texSize).rgb;
}

vec3 sampleLut3D(vec3 c, float N) {
    N = max(N, 2.0);
    c = clamp(c, 0.0, 1.0);
    vec3 idx = c * (N - 1.0);
    vec3 i0 = floor(idx);
    vec3 i1 = min(i0 + 1.0, vec3(N - 1.0));
    vec3 f  = idx - i0;

    vec3 c000 = sampleLutCell(i0.r, i0.g, i0.b, N);
    vec3 c100 = sampleLutCell(i1.r, i0.g, i0.b, N);
    vec3 c010 = sampleLutCell(i0.r, i1.g, i0.b, N);
    vec3 c110 = sampleLutCell(i1.r, i1.g, i0.b, N);
    vec3 c001 = sampleLutCell(i0.r, i0.g, i1.b, N);
    vec3 c101 = sampleLutCell(i1.r, i0.g, i1.b, N);
    vec3 c011 = sampleLutCell(i0.r, i1.g, i1.b, N);
    vec3 c111 = sampleLutCell(i1.r, i1.g, i1.b, N);

    vec3 c00 = mix(c000, c100, f.r);
    vec3 c10 = mix(c010, c110, f.r);
    vec3 c01 = mix(c001, c101, f.r);
    vec3 c11 = mix(c011, c111, f.r);
    vec3 c0  = mix(c00, c10, f.g);
    vec3 c1  = mix(c01, c11, f.g);
    return mix(c0, c1, f.b);
}

vec3 sampleLutCellB(float r, float g, float b, float N) {
    vec2 cellPos = vec2(b * N + r, g);
    vec2 texSize = vec2(N * N, N);
    return texture(uLutB, (cellPos + 0.5) / texSize).rgb;
}

vec3 sampleLut3DB(vec3 c, float N) {
    N = max(N, 2.0);
    c = clamp(c, 0.0, 1.0);
    vec3 idx = c * (N - 1.0);
    vec3 i0 = floor(idx);
    vec3 i1 = min(i0 + 1.0, vec3(N - 1.0));
    vec3 f  = idx - i0;
    vec3 c000 = sampleLutCellB(i0.r, i0.g, i0.b, N);
    vec3 c100 = sampleLutCellB(i1.r, i0.g, i0.b, N);
    vec3 c010 = sampleLutCellB(i0.r, i1.g, i0.b, N);
    vec3 c110 = sampleLutCellB(i1.r, i1.g, i0.b, N);
    vec3 c001 = sampleLutCellB(i0.r, i0.g, i1.b, N);
    vec3 c101 = sampleLutCellB(i1.r, i0.g, i1.b, N);
    vec3 c011 = sampleLutCellB(i0.r, i1.g, i1.b, N);
    vec3 c111 = sampleLutCellB(i1.r, i1.g, i1.b, N);
    vec3 c00 = mix(c000, c100, f.r);
    vec3 c10 = mix(c010, c110, f.r);
    vec3 c01 = mix(c001, c101, f.r);
    vec3 c11 = mix(c011, c111, f.r);
    vec3 c0  = mix(c00, c10, f.g);
    vec3 c1  = mix(c01, c11, f.g);
    return mix(c0, c1, f.b);
}

// Curve lookup, v in [0, 1].
float sampleCurveRow(float v, float row) {
    return texture(uCurve, vec2(clamp(v, 0.0, 1.0), (row + 0.5) / 5.0)).r;
}
vec3 applyCurve(vec3 c) {
    // R, G and B curves
    float r = sampleCurveRow(c.r, 1.0);
    float g = sampleCurveRow(c.g, 2.0);
    float b = sampleCurveRow(c.b, 3.0);
    // Master curve
    vec3 rgb = vec3(
        sampleCurveRow(r, 0.0),
        sampleCurveRow(g, 0.0),
        sampleCurveRow(b, 0.0)
    );
    // Lightness curve
    float y = luma(rgb);
    if (y > 1e-4) {
        float y2 = sampleCurveRow(y, 4.0);
        rgb *= (y2 / y);
    }
    return clamp(rgb, 0.0, 1.0);
}

// ---- Grain: Gaussian noise with tone zones, channel differences and color preservation ----
// Hash-based random number.
float grainRandom(vec2 co, float seed) {
    vec2 p = co + seed;
    float h1 = fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453123);
    float h2 = fract(sin(dot(p, vec2(269.5, 183.3))) * 43758.5453123);
    return fract(h1 + h2);
}
// Box–Muller Gaussian, mean 0 and standard deviation 1.
float grainGauss(vec2 uv, float seed) {
    float u1 = max(grainRandom(uv, seed), 0.0001);
    float u2 = grainRandom(uv, seed + 0.5);
    return sqrt(-2.0 * log(u1)) * cos(6.28318 * u2);
}
// Value noise with Gaussian values.
float grainNoise(vec2 p, float seed) {
    vec2 i = floor(p);
    vec2 f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    float a = grainGauss(i,                  seed);
    float b = grainGauss(i + vec2(1.0, 0.0), seed);
    float c = grainGauss(i + vec2(0.0, 1.0), seed);
    float d = grainGauss(i + vec2(1.0, 1.0), seed);
    return mix(mix(a, b, f.x), mix(c, d, f.x), f.y);
}
// Grain noise of the three channels at a point. p is in grain cells.
vec3 grainAt(vec2 p) {
    const float SEED = 73.0;    // Fixed seed
    // Each channel mixes its own noise with the shared noise by the correlation. Green is the
    // reference (1.0).
    float base = grainNoise(p, SEED);
    float rN = mix(grainNoise(p, SEED + 0.1), base, uGrainCorrelation) * uGrainRedRatio;
    float gN = mix(grainNoise(p, SEED + 0.2), base, uGrainCorrelation);
    float bN = mix(grainNoise(p, SEED + 0.3), base, uGrainCorrelation) * uGrainBlueRatio;
    return vec3(rN, gN, bN);
}

// Grain noise of the rendered pixel at center with cells of cellPx, both in L0 pixels.
vec3 grainField(vec2 center, float cellPx) {
    float s = max(uGrainLodScale, 1.0);
    if (s <= 1.0) return grainAt(center / cellPx);
    // LOD k: averages n×n points (n ≤ 4) of the 2^k × 2^k L0 footprint, close to a box average of
    // the L0 noise. Points farther apart than a cell are nearly independent, so their mean has a
    // standard deviation of 1/n. A true box average drops to about 1.346·cell/2^k, hence the
    // correction factor.
    int n = int(min(s, 4.0) + 0.5);
    // 1 / n, selected instead of divided: GPU division of two uniform-only values may not round
    // correctly.
    float tapStep = n == 2 ? 0.5 : (n == 3 ? 1.0 / 3.0 : 0.25);
    vec3 sum = vec3(0.0);
    for (int a = 0; a < 4; a++) {
        if (a >= n) break;
        for (int b = 0; b < 4; b++) {
            if (b >= n) break;
            vec2 off = (vec2(float(a), float(b)) + 0.5) * tapStep - 0.5;
            sum += grainAt((center + off * s) / cellPx);
        }
    }
    float fn = float(n);
    return sum / (fn * fn) * min(1.0, 1.346 * cellPx * fn / s);
}

// fragCoord: center of the rendered pixel. The noise is defined in output L0 coordinates and added
// to sRGB-encoded values.
vec3 applyGrain(vec3 c, vec2 fragCoord) {
    if (uGrainAmount < 0.001) return c;
    const float REF  = 1000.0;  // Reference height, makes the size independent of the resolution
    const float CELL = 1.6;     // Cell size in pixels at grain size 1
    const float AMP  = 0.15;    // Overall amplitude
    const float TW   = 0.04;    // Half the width of the transition between two tone zones

    // Position t between two tone zones, each with a (strength, size) ratio: from shadows to
    // midtones, or from midtones to highlights. Tones are Rec. 601 luma.
    float l = dot(c, vec3(0.299, 0.587, 0.114));
    bool dark = l < 0.5 * (uGrainShadowThr + uGrainHighlightThr);
    vec2 from = dark ? vec2(uGrainShadowStr, uGrainShadowSize) : vec2(1.0);
    vec2 to = dark ? vec2(1.0) : vec2(uGrainHighlightStr, uGrainHighlightSize);
    float t = smoothstep(-TW, TW, l - (dark ? uGrainShadowThr : uGrainHighlightThr));

    // Cell sizes in L0 pixels, scaled with the reference height. A transition mixes the noise of
    // both zones, scaled to keep its strength. A cell size that followed the tone would shift the
    // noise from pixel to pixel and tear it into streaks.
    vec2 center = fragCoord * max(uGrainLodScale, 1.0) + vec2(uGrainOriginX, uGrainOriginY);
    float ref = max(uGrainRefHeight, 1.0) / REF;
    float fromCell = max(uGrainSize * from.y * CELL * ref, 0.5);
    float toCell = max(uGrainSize * to.y * CELL * ref, 0.5);
    vec3 noise = vec3(0.0);
    if (t < 1.0) noise += grainField(center, fromCell) * (1.0 - t);
    if (t > 0.0) noise += grainField(center, toCell) * t;
    // The noise of the zones is independent, except where their cells lie on top of each other:
    // close to the origin, and everywhere if the sizes are equal.
    vec2 same = max(1.0 - abs(center / fromCell - center / toCell), 0.0);
    noise /= sqrt(1.0 - 2.0 * t * (1.0 - t) * (1.0 - same.x * same.y));

    // Negative saturation also reduces the color of the grain and keeps its luma. At −100 all
    // channels get the same noise, so black-and-white photos keep R = G = B.
    if (uSaturation < 0.0) noise = mix(vec3(luma(noise)), noise, 1.0 + uSaturation);

    // Strength = amount × tone ratio × AMP × color preservation.
    float amp = uGrainAmount * mix(from.x, to.x, t) * AMP * uGrainColorPreserve;
    return clamp(c + noise * amp, 0.0, TOP);
}

// ============================================================================
// Main
// ============================================================================
void main() {
#ifdef WIDE
    vec3 src = TEXEL(uImage, floor(FlutterFragCoord().xy), max(uSize, vec2(1.0)));
#else
    vec2 uv = FlutterFragCoord().xy / max(uSize, vec2(1.0));
    vec3 src = texture(uImage, uv).rgb;
#endif

    vec3 c = srgbToLinear(src);
    c = applyWB(c, uTempScale, uTint);
    c = applyExposure(c, uExposure);
    c = applyTone(c);

    vec3 disp = linearToSrgb(c);
#ifdef WIDE
    // Curves, HSL, saturation and LUTs are defined on [0, 1]. Values above white are scaled down by
    // the brightest channel and scaled back afterwards.
    float over = max(max(max(disp.r, disp.g), disp.b), 1.0);
    disp /= over;
#endif
    if (uHasCurve > 0.5) {
        disp = applyCurve(disp);
    }
    disp = applyHsl8(disp);
    disp = applySaturation(disp, uSaturation);
    disp = applyVibrance(disp, uVibrance);

    // ---- LUTs, applied to display-referred sRGB ----
    if (uHasLut > 0.5 && uLutIntensity > 0.001) {
        vec3 graded = sampleLut3D(disp, uLutSize);
        disp = mix(disp, graded, uLutIntensity);
    }
    if (uHasLutB > 0.5 && uLutIntensityB > 0.001) {
        vec3 gradedB = sampleLut3DB(disp, uLutSizeB);
        disp = mix(disp, gradedB, uLutIntensityB);
    }

#ifdef WIDE
    disp *= over;
#endif

    vec2 idx = floor(FlutterFragCoord().xy);
    disp = applyGrain(disp, idx + 0.5);

    // A pixel that turned gray quantizes its three channels together. Per channel, one that happens
    // to match the input would keep the old value and the pixel would no longer be gray. A
    // reference of −1 is far from any value, so no channel keeps it.
    bool turnedGray = disp.r == disp.g && disp.g == disp.b && (src.r != src.g || src.g != src.b);
    fragColor = vec4(quantize8Near(disp, turnedGray ? vec3(-1.0) : src, idx), 1.0);
}
