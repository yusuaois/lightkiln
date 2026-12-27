// Draws the mask of a local adjustment by folding its components in order.
//
// One pass folds up to 8 components, at most 3 of them textured. c starts at 0; each component
// applies c ← op(c, o·x) with opacity o and coverage x:
//   add        c = c + (1 − c)·o·x
//   subtract   c = c·(1 − o·x)
//   intersect  c = c·(1 − o + o·x)
// Then c ← (invert ? 1 − c : c)·amount. The fold runs in float; only textured components are 8-bit.
//
// Used for the mask view (Tap.mask) and for the leading groups of masks that exceed one pass.
// local_apply.frag and history_apply.frag fold the same way in their own pass.
//
// Inputs
//   uMask       x = number of components, 0..8; y = amount; z = invert (> 0.5). Intermediate passes
//               use amount = 1 and invert = 0.
//   uCompOp[i]  x = op: 0 add, 1 subtract, 2 intersect. y = opacity. z = source of x: 0 / 1 / 2 =
//               alpha of uCov0 / 1 / 2, which hold brush or raster coverage in output space, or the
//               result of the previous group (add, opacity 1); 3 = linear gradient, 4 = radial
//               gradient, 5 = luminance range, 6 = color range.
//   uCompA[i], uCompB[i]
//               Analytic shapes in L0 output pixels, anchors already mapped by GeometryChain. See
//               below.
//   uColorX[i], uColorU[i], uColorV[i], uColorR[i]
//               Color range: X, u, v and 1 / max(X, 0.02) of its four colors, one color per
//               component. Fewer than four are padded with the first. 0 for other sources.
//   uOutput     x, y = L0 output position of the drawn rectangle's top-left corner; z = L0 pixels
//               per LOD pixel (2^k).
//   uSize       Canvas size in pixels.
//   uCov0..2    Premultiplied white coverage, .a is read. Same size as the canvas,
//               FilterQuality.none. Bind any image when unused.
//   uDeveloped  The image after develop (Tap.developed), sRGB-encoded, same size as the canvas.
//               Read by luminance and color ranges; bind any image without them.
//
// Shapes
//   Linear gradient   A = (s'.x, s'.y, e'.x, e'.y). t = dot(p − s', e' − s') / ‖e' − s'‖², x =
//                     smoothstep(0, 1, t). x = 0 when s' = e'.
//   Radial gradient   A = (c'.x, c'.y, rx', ry'), B = (cos(−θ'), sin(−θ'), feather, inverted). d =
//                     (lx/rx')² + (ly/ry')² in ellipse coordinates, x = 1 − smoothstep(1 − feather,
//                     1, d), complemented when inverted.
//   Luminance range   A = (curve, lo, hi, feather) on lum, the BT.709 weighted sum of encoded
//                     values.
//     0 shadows     1 − smoothstep(0, 0.75, lum)
//     1 midtones    smoothstep(0, 0.5, lum)·(1 − smoothstep(0.5, 1, lum))
//     2 highlights  smoothstep(0.25, 1, lum)
//     3 custom      smoothstep(lo − feather, lo, lum)·(1 − smoothstep(hi, hi + feather, lum))
//   Color range       A = (threshold t, 1 / feather f, lightness weight w, lightness scaling λ),
//                     B.x = metric (0 srgb, 1 ycc). With d the distance to the nearest color
//                     (colorDistance), k = clamp((d − t)·(1/f), 0, 1), x = 1 − k²(3 − 2k).
//
// Output: premultiplied white (c, c, c, c).
//
// The L0 position is p = pixel center · 2^k + origin. The center is snapped first and the rest is
// exact, so whole-layer and tiled renders get the same p.

#include <flutter/runtime_effect.glsl>

precision highp float;

uniform vec4 uOutput;
uniform vec4 uMask;
uniform vec4 uCompOp[8];
uniform vec4 uCompA[8];
uniform vec4 uCompB[8];
uniform vec4 uColorX[8];
uniform vec4 uColorU[8];
uniform vec4 uColorV[8];
uniform vec4 uColorR[8];
uniform vec2 uSize;

uniform sampler2D uCov0;
uniform sampler2D uCov1;
uniform sampler2D uCov2;
uniform sampler2D uDeveloped;

out vec4 fragColor;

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
    vec2 p = fc * uOutput.z + uOutput.xy;
    float c = foldMask(p, uv);
    fragColor = vec4(c);
}
