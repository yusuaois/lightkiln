// Third step of edge refinement, in canonical space: interpolates the coefficients to every pixel,
// evaluates q = ā·I + b̄ and mixes it with the original coverage by the strength.
//
// Inputs, all FilterQuality.none
//   uGuide      Guide image: part of the canonical layer, 8-bit sRGB-encoded.
//   uCov        Coverage: part of the coverage layer, premultiplied white, .a is read. Same pixel
//               grid as the canonical layer, may be larger.
//   uCoeff      Output of edge_refine_mean.frag: part of the coarse grid, (ā, b̄) as 12-bit codes.
//               Bilinear weights are computed here, independent of the part that is bound.
//   uGuideRect  Pixel rectangle of uGuide in the layer: x, y, width, height.
//   uCovRect    Rectangle of uCov on the pixel grid of the layer. The origin may be negative.
//   uCoeffRect  Rectangle of uCoeff in the coarse grid, in cells.
//   uGrid       x, y = grid size of the layer in cells; z = 1 / f, where f is the cell size in
//               pixels, a power of 2.
//   uLayer      x, y = size of the canonical layer in pixels.
//   uDecode     Computed in Dart. x = a per code step (AMAX / 2047), y = b per code step (1 / S), z
//               = zero point B0 of b, w = strength 0..1 (0 = original coverage, 1 = filtered).
//
// Output: premultiplied white (c, c, c, c) with c = p + (clamp(q) − p)·strength, 8 bits, no dither.
//
// The canvas uses pixels of the coverage layer, translated by whole pixels. Pixel i lies at (i +
// 0.5) / f − 0.5 in grid coordinates, where cell J has its center at J. Pixels outside the
// canonical layer use the edge cells and the edge texels of the guide.
//
// The guide luma is a Rec. 709 weighted sum of sRGB-encoded values.

#include <flutter/runtime_effect.glsl>
precision highp float;

uniform vec4 uGuideRect;
uniform vec4 uCovRect;
uniform vec4 uCoeffRect;
uniform vec4 uGrid;
uniform vec4 uLayer;
uniform vec4 uDecode;

uniform sampler2D uGuide;
uniform sampler2D uCov;
uniform sampler2D uCoeff;

out vec4 fragColor;

vec2 unpack12(vec3 t) {
    vec3 b = floor(t * 255.0 + 0.5);
    float loX = floor(b.z / 16.0);
    float loY = b.z - loX * 16.0;
    return vec2(b.x * 16.0 + loX, b.y * 16.0 + loY);
}

// Codes of the cell at index idx, clamped to the cells of the layer.
vec2 coeffAt(vec2 idx) {
    vec2 g = clamp(idx, vec2(0.0), max(uGrid.xy - 1.0, vec2(0.0)));
    vec2 csz = max(uCoeffRect.zw, vec2(1.0));
    vec2 c = clamp(g - uCoeffRect.xy, vec2(0.0), csz - 1.0);
    return unpack12(texture(uCoeff, (c + 0.5) / csz).rgb);
}

void main() {
    vec2 px = floor(FlutterFragCoord().xy);
    vec2 u = (px + 0.5) * uGrid.z - 0.5;
    vec2 j0 = floor(u);
    vec2 w = u - j0;
    vec2 c00 = coeffAt(j0);
    vec2 c10 = coeffAt(j0 + vec2(1.0, 0.0));
    vec2 c01 = coeffAt(j0 + vec2(0.0, 1.0));
    vec2 c11 = coeffAt(j0 + vec2(1.0, 1.0));
    // Four equal cells return exactly their value.
    vec2 top = c00 + (c10 - c00) * w.x;
    vec2 bot = c01 + (c11 - c01) * w.x;
    vec2 m = top + (bot - top) * w.y;
    float a = (m.x - 2048.0) * uDecode.x;
    float b = (m.y - uDecode.z) * uDecode.y;

    vec2 gsz = max(uGuideRect.zw, vec2(1.0));
    vec2 gp = clamp(px, vec2(0.0), max(uLayer.xy - 1.0, vec2(0.0)));
    vec2 gi = clamp(gp - uGuideRect.xy, vec2(0.0), gsz - 1.0);
    float I = dot(texture(uGuide, (gi + 0.5) / gsz).rgb, vec3(0.2126, 0.7152, 0.0722));
    vec2 csz = max(uCovRect.zw, vec2(1.0));
    vec2 ci = clamp(px - uCovRect.xy, vec2(0.0), csz - 1.0);
    float p = texture(uCov, (ci + 0.5) / csz).a;

    float q = clamp(a * I + b, 0.0, 1.0);
    float c = clamp(p + (q - p) * clamp(uDecode.w, 0.0, 1.0), 0.0, 1.0);
    c = floor(c * 255.0 + 0.5) / 255.0;
    fragColor = vec4(c);
}
