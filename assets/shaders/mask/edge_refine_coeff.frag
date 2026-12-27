// First step of edge refinement, in canonical space: the guided filter coefficients (a, b) on a
// coarse grid.
//
// The coverage p of a brush component is fitted to the luma I of the canonical layer: q = a·I + b.
// The grid is anchored at the origin of the canonical layer; cell J covers pixels [f·J, f·J + f).
// Its window is the (2r + 1)² cells around it. Only pixels inside the layer count. The sums stay in
// float, so no moments go through 8-bit intermediates:
//   a = cov(I, p) / (var(I) + ε), b = mean(p) − a·mean(I)
//
// Inputs, all FilterQuality.none
//   uGuide      Guide image: part of the canonical layer, 8-bit sRGB-encoded, opaque.
//   uCov        Coverage: part of the coverage layer, premultiplied white, .a is read. Same pixel
//               grid as the canonical layer, may be larger.
//   uGuideRect  Pixel rectangle of uGuide in the layer: x, y, width, height.
//   uCovRect    Rectangle of uCov on the pixel grid of the layer. The origin may be negative.
//   uLayer      x, y = size of the canonical layer in pixels; z = f, cell size in pixels; w = r,
//               window radius in cells.
//   uParam      Computed in Dart. x = ε; y = code scale of a, 2047 / AMAX; z = code scale S of b; w
//               = zero point B0 of b. S and B0 are integers. AMAX = 1 / (4√ε) bounds |a|.
//
// Output: a and b as 12-bit codes packed into RGB (R, G = high 8 bits, B = both low 4 bits), alpha
// = 1.
//   code(a) = 2048 + round(a · 2047 / AMAX), code(b) = B0 + round(b · S)
// a = 0, b = 0 and b = 1 are exact codes.
//
// The canvas is the coarse grid, one pixel per cell, translated by whole cells. The luma is a Rec.
// 709 weighted sum of sRGB-encoded values. a = b = 0 when the window has no pixels. The loop bound
// limits (2r + 1)·f to 40.

#include <flutter/runtime_effect.glsl>
precision highp float;

uniform vec4 uGuideRect;
uniform vec4 uCovRect;
uniform vec4 uLayer;
uniform vec4 uParam;

uniform sampler2D uGuide;
uniform sampler2D uCov;

out vec4 fragColor;

const int MAX_WIN = 40;

vec3 pack12(vec2 n) {
    vec2 hi = floor(n / 16.0);
    vec2 lo = n - hi * 16.0;
    return vec3(hi.x, hi.y, lo.x * 16.0 + lo.y) / 255.0;
}

void main() {
    vec2 cell = floor(FlutterFragCoord().xy);
    float f = max(uLayer.z, 1.0);
    float r = max(uLayer.w, 0.0);
    float win = (2.0 * r + 1.0) * f;
    vec2 first = f * (cell - r);
    vec2 gsz = max(uGuideRect.zw, vec2(1.0));
    vec2 csz = max(uCovRect.zw, vec2(1.0));
    float n = 0.0;
    float sI = 0.0;
    float sP = 0.0;
    float sII = 0.0;
    float sIP = 0.0;
    for (int j = 0; j < MAX_WIN; j++) {
        if (float(j) >= win) break;
        float y = first.y + float(j);
        if (y < 0.0 || y >= uLayer.y) continue;
        for (int i = 0; i < MAX_WIN; i++) {
            if (float(i) >= win) break;
            float x = first.x + float(i);
            if (x < 0.0 || x >= uLayer.x) continue;
            vec2 q = vec2(x, y);
            vec2 gi = clamp(q - uGuideRect.xy, vec2(0.0), gsz - 1.0);
            vec2 ci = clamp(q - uCovRect.xy, vec2(0.0), csz - 1.0);
            float I = dot(texture(uGuide, (gi + 0.5) / gsz).rgb, vec3(0.2126, 0.7152, 0.0722));
            float p = texture(uCov, (ci + 0.5) / csz).a;
            n += 1.0;
            sI += I;
            sP += p;
            sII += I * I;
            sIP += I * p;
        }
    }
    float a = 0.0;
    float b = 0.0;
    if (n > 0.5) {
        float inv = 1.0 / n;
        float mI = sI * inv;
        float mP = sP * inv;
        float varI = max(sII * inv - mI * mI, 0.0);
        float covIP = sIP * inv - mI * mP;
        a = covIP / (varI + max(uParam.x, 1e-6));
        b = mP - a * mI;
    }
    float na = clamp(floor(a * uParam.y + 2048.5), 1.0, 4095.0);
    float nb = clamp(floor(b * uParam.z + uParam.w + 0.5), 0.0, 4095.0);
    fragColor = vec4(pack12(vec2(na, nb)), 1.0);
}
