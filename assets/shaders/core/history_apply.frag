// Restores a history picture: out = mix(in, snap, c).
//
// in is the output of the previous node. snap is the snapshot's picture: its sub-document rendered
// on the same rectangle up to Tap.localsApplied. c is the mask of this local adjustment, amount and
// invert included.
//
// The mask components are folded here (foldMask, see mask_compose.frag). When they exceed the
// capacity of one pass (8, of which 3 textured), mask_compose.frag folds the leading groups into
// one intermediate, which enters as the first textured component.
//
// Inputs
//   uInput      Output of the previous node. sRGB-encoded, premultiplied, alpha = 1.
//   uSnapshot   The snapshot's picture. Same encoding, size and rectangle as uInput.
//   uCov0..2    Coverage of the textured components: premultiplied white, .a is read. Same size as
//               uInput. Bind any image when unused.
//   uDeveloped  The current document after develop (Tap.developed), same encoding and size as
//               uInput. Read only by luminance and color ranges; bind any image without them.
//   uMask, uCompOp, uCompA, uCompB, uColorX, uColorU, uColorV, uColorR, uOutput
//               The mask fold, see mask_compose.frag.
//   uDither     x, y = pixel index of the rectangle's top-left corner in the output layer at this
//               LOD; z = on; w = salt (see quantize8).
//   uSize       Canvas size in pixels.
// All samplers use FilterQuality.none.
//
// Output: (rgb, 1), 8 bits, dithered. Pixels with zero coverage return the input exactly.
//
// The canvas is the whole output layer or one rectangle of it, unscaled. Canvas pixels map 1:1 to
// the texels of every input. Analytic masks use the L0 position (pixel center · 2^k + origin), with
// the center snapped first, so whole-layer and tiled renders match.
//
// Blending works on sRGB-encoded values, like the last step of local_apply.frag.

#include <flutter/runtime_effect.glsl>

precision highp float;

uniform vec2 uSize;
uniform vec4 uOutput;
uniform vec4 uMask;
uniform vec4 uCompOp[8];
uniform vec4 uCompA[8];
uniform vec4 uCompB[8];
uniform vec4 uColorX[8];
uniform vec4 uColorU[8];
uniform vec4 uColorV[8];
uniform vec4 uColorR[8];
uniform vec4 uDither;

uniform sampler2D uInput;
uniform sampler2D uSnapshot;
uniform sampler2D uCov0;
uniform sampler2D uCov1;
uniform sampler2D uCov2;
uniform sampler2D uDeveloped;

out vec4 fragColor;

#ifdef WIDE
#include "wide.frag"
#define STORE(v) quantize8(v, vec2(0.0))
#else
#define TEXEL(tex, t, tsz) texture(tex, uv).rgb
#define STORE(v) (v)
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

// ---- Color distance: the same text in every shader that folds a mask, and in color_distance.dart ----
// Compares the pixel with up to four picked colors, one vec4 per component, and keeps the nearest.
// Each color is split into lightness X and chroma (u, v), on sRGB-encoded values:
//   metric < 0.5 (srgb)  X, u, v = R, G, B divided by √3
//   otherwise (ycc)      X = BT.709 luma, u = (B − X) / 1.8556, v = (R − X) / 1.5748
// With r = 1 / max(X, 0.02) from Dart:
//   g = 1 + λ·(Xp·r − 1), d² = w·(Xp − X)² + (up − g·u)² + (vp − g·v)²
vec3 colorFeature(vec3 srgb, float metric) {
    vec3 c = clamp(srgb, 0.0, 1.0);
    if (metric < 0.5) return c * 0.57735026918962576;
    float x = dot(c, vec3(0.2126, 0.7152, 0.0722));
    return vec3(x, (c.b - x) * 0.53890925, (c.r - x) * 0.63500127);
}

float colorDistance(vec3 p, vec4 x, vec4 u, vec4 v, vec4 r, float w, float lambda) {
    vec4 g = vec4(1.0) + lambda * (p.x * r - vec4(1.0));
    vec4 dx = vec4(p.x) - x;
    vec4 du = vec4(p.y) - g * u;
    vec4 dv = vec4(p.z) - g * v;
    vec4 d2 = w * dx * dx + du * du + dv * dv;
    return sqrt(max(min(min(d2.x, d2.y), min(d2.z, d2.w)), 0.0));
}
// ---- Color distance (end) ----

// ---- Mask fold: the same text in every shader that folds a mask, and in mask_fold.dart ----
const int MASK_COMPONENTS = 8;

float linearMask(vec2 p, vec4 a) {
    vec2 s = a.xy;
    vec2 dir = a.zw - s;
    float lenSq = dot(dir, dir);
    if (lenSq < 1e-12) return 0.0;
    return smoothstep(0.0, 1.0, dot(p - s, dir) / lenSq);
}

float radialMask(vec2 p, vec4 a, vec4 b) {
    vec2 local = p - a.xy;
    local = vec2(b.x * local.x - b.y * local.y, b.y * local.x + b.x * local.y);
    float rx = max(a.z, 1e-3);
    float ry = max(a.w, 1e-3);
    float d = (local.x * local.x) / (rx * rx) + (local.y * local.y) / (ry * ry);
    float feather = clamp(b.z, 0.0, 1.0);
    float inside = feather < 1e-6 ? step(d, 1.0) : 1.0 - smoothstep(1.0 - feather, 1.0, d);
    return b.w > 0.5 ? 1.0 - inside : inside;
}

float rangeEdgeUp(float lo, float hi, float x) {
    return hi - lo < 1e-6 ? step(hi, x) : smoothstep(lo, hi, x);
}

float rangeMask(vec3 developed, vec4 r) {
    float lum = dot(clamp(developed, 0.0, 1.0), vec3(0.2126, 0.7152, 0.0722));
    if (r.x < 0.5) return 1.0 - smoothstep(0.0, 0.75, lum);
    if (r.x < 1.5) return smoothstep(0.0, 0.5, lum) * (1.0 - smoothstep(0.5, 1.0, lum));
    if (r.x < 2.5) return smoothstep(0.25, 1.0, lum);
    float f = max(r.w, 0.0);
    return rangeEdgeUp(r.y - f, r.y, lum) * (1.0 - rangeEdgeUp(r.z, r.z + f, lum));
}

// p: L0 output position of the pixel. uv: its coordinate in the input textures, which all have the
// canvas size. Each texture is read only in the branch that uses it. Most pixels of a brush
// adjustment have zero coverage and return early, so reads up front would slow down the most common
// path. Derivatives do not matter here: sampling is nearest-neighbor with a single mip level.
float foldMask(vec2 p, vec2 uv) {
    float c = 0.0;
    for (int i = 0; i < MASK_COMPONENTS; i++) {
        if (float(i) >= uMask.x) break;
        vec4 op = uCompOp[i];
        float x;
        if (op.z < 0.5) {
            x = texture(uCov0, uv).a;
        } else if (op.z < 1.5) {
            x = texture(uCov1, uv).a;
        } else if (op.z < 2.5) {
            x = texture(uCov2, uv).a;
        } else if (op.z < 3.5) {
            x = linearMask(p, uCompA[i]);
        } else if (op.z < 4.5) {
            x = radialMask(p, uCompA[i], uCompB[i]);
        } else if (op.z < 5.5) {
            x = rangeMask(texture(uDeveloped, uv).rgb, uCompA[i]);
        } else {
            vec4 band = uCompA[i];
            vec3 f = colorFeature(texture(uDeveloped, uv).rgb, uCompB[i].x);
            float d = colorDistance(f, uColorX[i], uColorU[i], uColorV[i], uColorR[i], band.z, band.w);
            float k = clamp((d - band.x) * band.y, 0.0, 1.0);
            x = 1.0 - k * k * (3.0 - 2.0 * k);
        }
        float o = clamp(op.y, 0.0, 1.0);
        x = clamp(x, 0.0, 1.0) * o;
        if (op.x < 0.5) {
            c = c + (1.0 - c) * x;
        } else if (op.x < 1.5) {
            c = c * (1.0 - x);
        } else {
            c = c * (1.0 - o + x);
        }
        c = clamp(c, 0.0, 1.0);
    }
    if (uMask.z > 0.5) c = 1.0 - c;
    return clamp(c * clamp(uMask.y, 0.0, 1.0), 0.0, 1.0);
}
// ---- Mask fold (end) ----

void main() {
    vec2 fc = floor(FlutterFragCoord().xy) + 0.5;
    vec2 uv = fc / max(uSize, vec2(1.0));
    vec3 src = TEXEL(uInput, fc - 0.5, max(uSize, vec2(1.0)));
    vec2 p = fc * uOutput.z + uOutput.xy;
    float c = foldMask(p, uv);
    if (c <= 0.0) {
        fragColor = vec4(STORE(src), 1.0);
        return;
    }
    vec3 snap = TEXEL(uSnapshot, fc - 0.5, max(uSize, vec2(1.0)));
    fragColor = vec4(quantize8Near(mix(src, snap, c), src, fc - 0.5), 1.0);
}
