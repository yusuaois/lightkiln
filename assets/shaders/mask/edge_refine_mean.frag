// Second step of edge refinement, in canonical space: a box average of the coefficients (a, b) on
// the coarse grid.
//
// Cell J outputs the mean code of the (2r + 1)² cells around it that exist in the layer, rounded
// half up. Sums of codes are exact in float, so the result equals integer arithmetic.
//
// Inputs
//   uCoeff      Output of edge_refine_coeff.frag: part of the coarse grid, (a, b) as 12-bit codes.
//               FilterQuality.none.
//   uCoeffRect  Rectangle of uCoeff in the coarse grid, in cells: x, y, width, height.
//   uGrid       x, y = grid size of the layer in cells, ceil(W / f) and ceil(H / f); z = r, window
//               radius in cells, 0..4.
//
// Output: (ā, b̄) packed the same way, alpha = 1. The codes are affine in a and b, so the mean code
// is the code of the mean.
//
// The canvas is the coarse grid, translated by whole cells.

#include <flutter/runtime_effect.glsl>
precision highp float;

uniform vec4 uCoeffRect;
uniform vec4 uGrid;

uniform sampler2D uCoeff;

out vec4 fragColor;

const int MAX_R = 4;

vec2 unpack12(vec3 t) {
    vec3 b = floor(t * 255.0 + 0.5);
    float loX = floor(b.z / 16.0);
    float loY = b.z - loX * 16.0;
    return vec2(b.x * 16.0 + loX, b.y * 16.0 + loY);
}

vec3 pack12(vec2 n) {
    vec2 hi = floor(n / 16.0);
    vec2 lo = n - hi * 16.0;
    return vec3(hi.x, hi.y, lo.x * 16.0 + lo.y) / 255.0;
}

// Codes of the coarse grid cell at index idx.
vec2 fetchCell(vec2 idx) {
    vec2 csz = max(uCoeffRect.zw, vec2(1.0));
    vec2 c = clamp(idx - uCoeffRect.xy, vec2(0.0), csz - 1.0);
    return unpack12(texture(uCoeff, (c + 0.5) / csz).rgb);
}

void main() {
    vec2 cell = floor(FlutterFragCoord().xy);
    float r = clamp(uGrid.z, 0.0, float(MAX_R));
    float n = 0.0;
    vec2 s = vec2(0.0);
    for (int j = 0; j <= 2 * MAX_R; j++) {
        if (float(j) > 2.0 * r) break;
        float y = cell.y + float(j) - r;
        if (y < 0.0 || y >= uGrid.y) continue;
        for (int i = 0; i <= 2 * MAX_R; i++) {
            if (float(i) > 2.0 * r) break;
            float x = cell.x + float(i) - r;
            if (x < 0.0 || x >= uGrid.x) continue;
            s += fetchCell(vec2(x, y));
            n += 1.0;
        }
    }
    if (n < 0.5) {
        s = fetchCell(cell);
        n = 1.0;
    }
    // The added 0.5 keeps an inexact division from landing on the wrong side of an integer: the
    // fraction of the quotient is a multiple of 1 / n plus 0.5 / n.
    vec2 m = clamp(floor((s + floor(n * 0.5) + 0.5) / n), 0.0, 4095.0);
    fragColor = vec4(pack12(m), 1.0);
}
