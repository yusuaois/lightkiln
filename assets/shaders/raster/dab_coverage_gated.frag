// Stroke coverage with a color gate, for Auto Mask: dab_coverage.frag with every segment multiplied
// by its gate.
//
// Chunks, compositing, thin lines, modes, coordinates and the inputs not listed here are those of
// dab_coverage.frag.
//   gate = 1 − t²(3 − 2t), t = clamp(distance / tolerance, 0, 1)
//   distance = |pixel color − reference| / (255·√3), RGB in 0..255
//   fMax = max(tip value · gate), F = Σ(deposit · gate), over the segments
// The pixel color is the texel of uGuide at the same pixel; pixels outside the canonical layer use
// its edge texels. The reference of a segment is the mean of its two end points; a single click and
// the end caps use the reference of their point. With gate = 1 the result equals dab_coverage.frag.
//
// Additional inputs
//   uGuideRect   x, y = top-left corner of uGuide on the canvas, whole pixels; z, w = 1 / width, 1
//                / height, computed in Dart.
//   uGuideValid  Range of the canonical layer on the canvas in whole pixels: left, top, right,
//                bottom.
//   uLastRef     Reference color of the stroke's end point, 0..255. Used only by the chunk with
//                uChunk[k].z = 1.
//   uGuide       Part of the canonical layer, sRGB-encoded, opaque. FilterQuality.none, 1:1 with
//                canvas pixels.
//   uGate        x = 1 / tolerance, computed in Dart.
//   uRefs[i]     Reference colors: point n of chunk k is component n mod 4 of element k·8 + n / 4,
//                packed as R·65536 + G·256 + B, which is exact in float32. One extra element keeps
//                indices in range.
//
// One draw holds at most 7 chunks, because the extra uniforms leave no room for 8. The gate is
// computed on sRGB-encoded values.

#include <flutter/runtime_effect.glsl>

precision highp float;

uniform vec4 uPts[224];
uniform vec4 uGroups[56];
uniform vec4 uChunkBox[7];
uniform vec4 uChunk[7];
uniform vec4 uLast;
uniform vec4 uTip;
uniform vec4 uOut;
uniform vec4 uPrevRect;
uniform vec4 uGate;
uniform vec4 uGuideRect;
uniform vec4 uGuideValid;
uniform vec4 uLastRef;
uniform vec4 uRefs[57];
uniform sampler2D uPrev;
uniform sampler2D uGuide;

out vec4 fragColor;

const int MAX_CHUNKS = 7;      // Max chunks per draw (kStrokeGatedChunksPerDraw in Dart)
const int CHUNK_PTS = 32;      // Points per chunk (kStrokeChunkPoints in Dart)
const int CHUNK_GROUPS = 8;    // 4 segments per group: 8 groups cover 31 segments
const int GROUP_SEGS = 4;

// Inner and outer edge of the tip curve: 1 up to inner, smoothstep down to 0 at outer. The only
// falloff curve of all brushes.
vec2 tipEdges(float radius) {
    float r = max(radius, 1e-4);
    float h = clamp(uTip.x, 0.0, 1.0);
    float w = (1.0 - h) * r;
    float e = max(0.0, uTip.y - w) * 0.5;
    return vec2(max(r - w - e, 0.0), r + e);
}

float tipF(float d, vec2 io) {
    if (d <= io.x) return 1.0;
    if (d >= io.y) return 0.0;
    return 1.0 - smoothstep(io.x, io.y, d);
}

// Area R·(1 + hardness) of the tip's cross-section, in LOD pixels. Below uTip.y the line is thin.
float tipArea(float radius) {
    return max(radius, 0.0) * (1.0 + clamp(uTip.x, 0.0, 1.0));
}

// Tip value for fMax. Thin lines use the shape (0, aa) scaled by A / aa.
float tipValue(float d, float radius) {
    float area = tipArea(radius);
    if (area < uTip.y) return tipF(d, vec2(0.0, uTip.y)) * area / uTip.y;
    return tipF(d, tipEdges(radius));
}

// ∫ f(√(h² + u²)) du for u in [lo, hi], which must lie in the soft edge, where the integrand is
// smooth.
float ringIntegral(float lo, float hi, float h, vec2 io) {
    if (hi <= lo) return 0.0;
    float mid = 0.5 * (lo + hi);
    float hw = 0.5 * (hi - lo);
    float h2 = h * h;
    float u;
    float s = 0.0;
    u = mid - hw * 0.8611363116; s += 0.3478548451 * tipF(sqrt(h2 + u * u), io);
    u = mid - hw * 0.3399810436; s += 0.6521451549 * tipF(sqrt(h2 + u * u), io);
    u = mid + hw * 0.3399810436; s += 0.6521451549 * tipF(sqrt(h2 + u * u), io);
    u = mid + hw * 0.8611363116; s += 0.3478548451 * tipF(sqrt(h2 + u * u), io);
    return s * hw;
}

// ∫ f(d(p, ·)) ds over the segment a→b.
float segmentIntegral(vec2 p, vec2 a, vec2 b, vec2 io) {
    vec2 ab = b - a;
    float len = length(ab);
    if (len < 1e-6) return 0.0;
    vec2 dir = ab / len;
    vec2 ap = p - a;
    float s0 = dot(ap, dir);
    float h = abs(ap.x * dir.y - ap.y * dir.x);
    if (h >= io.y) return 0.0;
    float u0 = -s0;
    float u1 = len - s0;
    float aOut = sqrt(max(io.y * io.y - h * h, 0.0));
    if (h < io.x) {
        float aIn = sqrt(max(io.x * io.x - h * h, 0.0));
        float core = max(0.0, min(u1, aIn) - max(u0, -aIn));
        return core
            + ringIntegral(max(u0, -aOut), min(u1, -aIn), h, io)
            + ringIntegral(max(u0, aIn), min(u1, aOut), h, io);
    }
    return ringIntegral(max(u0, -aOut), min(u1, aOut), h, io);
}

bool inBox(vec2 p, vec4 b) {
    return p.x >= b.x && p.y >= b.y && p.x <= b.z && p.y <= b.w;
}

// Rounds to 8 bits, like writing to an 8-bit texture.
float q8(float v) {
    return floor(clamp(v, 0.0, 1.0) * 255.0 + 0.5) / 255.0;
}

// Unpacks a reference color, R·65536 + G·256 + B, to RGB in 0..255.
vec3 unpackRef(float v) {
    float r = floor(v * 0.0000152587890625);
    float rest = v - r * 65536.0;
    float g = floor(rest * 0.00390625);
    return vec3(r, g, rest - g * 256.0);
}

// Color gate. pc and ref are RGB in 0..255.
float gateOf(vec3 pc, vec3 ref) {
    vec3 d = pc - ref;
    // Distance / (255·√3) / tolerance.
    float t = sqrt(max(dot(d, d), 0.0)) * 0.0022641187 * uGate.x;
    if (t <= 0.0) return 1.0;
    if (t >= 1.0) return 0.0;
    return 1.0 - t * t * (3.0 - 2.0 * t);
}

void main() {
    // Snap to the pixel center: on Impeller FlutterFragCoord is interpolated and off in the last
    // bits.
    vec2 p = floor(FlutterFragCoord().xy) + 0.5;
    int chunks = int(clamp(uOut.x, 0.0, float(MAX_CHUNKS)) + 0.5);
    bool accum = uTip.z > 0.5;
    // Color of this pixel in the canonical layer, 0..255. Pixels outside use the edge texels.
    vec2 gq = clamp(p, uGuideValid.xy + 0.5, uGuideValid.zw - 0.5);
    vec2 guv = clamp((gq - uGuideRect.xy) * uGuideRect.zw, 0.5 * uGuideRect.zw, 1.0 - 0.5 * uGuideRect.zw);
    vec3 pc = floor(texture(uGuide, guv).rgb * 255.0 + 0.5);

    float fRun = 0.0; // Max of fMax over the chunks so far, 8 bits
    float aRun = 0.0; // 1 − ∏(1 − a_chunk) so far, 8 bits
    if (uOut.z > 0.5 && inBox(p, vec4(uPrevRect.xy, uPrevRect.xy + uPrevRect.zw))) {
        vec2 size = max(uPrevRect.zw, vec2(1.0));
        vec2 uv = clamp((p - uPrevRect.xy) / size, 0.5 / size, 1.0 - 0.5 / size);
        vec4 prev = texture(uPrev, uv);
        // Texture normalization and q8 may give floats for the same k / 255 that differ in the last
        // bit. Another q8 makes them equal; otherwise the product with the opacity could round
        // differently.
        fRun = q8(prev.r);
        aRun = q8(prev.g);
    }

    for (int k = 0; k < MAX_CHUNKS; k++) {
        if (k >= chunks) break;
        if (!inBox(p, uChunkBox[k])) continue;
        vec4 info = uChunk[k];
        int count = int(clamp(info.x, 0.0, float(CHUNK_PTS)) + 0.5);
        bool sameRadius = info.w > 0.5;

        float fMax = 0.0;
        float logT = 0.0; // Σ ln(1 − flow)·F, ≤ 0
        float thinT = 0.0; // Share of thin lines in Σ ln(1 − flow)·F, with the shape of r* and L_ref = 0.5·r*, ≤ 0
        float thinK = 0.0; // Same, each term scaled by A / aa

        // SkSL allows only loop indices, combined with constants, as array indices.
        if (count == 1) {
            vec4 a = uPts[k * CHUNK_PTS];
            float area = tipArea(a.z);
            if (area < uTip.y) {
                float f = tipF(length(p - a.xy), vec2(0.0, uTip.y));
                fMax = f * area / uTip.y;
                float x = a.w * f * (info.y + info.z) * 0.5;
                thinT = x;
                thinK = x * area / uTip.y;
            } else {
                vec2 io = tipEdges(a.z);
                float f = tipF(length(p - a.xy), io);
                fMax = f;
                // Single point: two end caps of half an L_ref give F = f.
                logT = a.w * f * (info.y + info.z) * 0.5;
            }
            float g0 = gateOf(pc, unpackRef(uRefs[k * CHUNK_GROUPS].x));
            fMax *= g0;
            logT *= g0;
            thinT *= g0;
            thinK *= g0;
        } else {
            for (int g = 0; g < CHUNK_GROUPS; g++) {
                if (g * GROUP_SEGS + 1 >= count) break;
                if (!inBox(p, uGroups[k * CHUNK_GROUPS + g])) continue;
                for (int j = 0; j < GROUP_SEGS; j++) {
                    if (g * GROUP_SEGS + j + 1 >= count) break;
                    vec4 a = uPts[k * CHUNK_PTS + g * GROUP_SEGS + j];
                    vec4 b = uPts[k * CHUNK_PTS + g * GROUP_SEGS + j + 1];
                    vec2 ab = b.xy - a.xy;
                    float l2 = dot(ab, ab);
                    vec4 rq = uRefs[k * CHUNK_GROUPS + g];
                    vec4 rn = uRefs[k * CHUNK_GROUPS + g + 1];
                    float va = j == 0 ? rq.x : (j == 1 ? rq.y : (j == 2 ? rq.z : rq.w));
                    float vb = j == 0 ? rq.y : (j == 1 ? rq.z : (j == 2 ? rq.w : rn.x));
                    float gs = gateOf(pc, 0.5 * (unpackRef(va) + unpackRef(vb)));
                    if (accum) {
                        float r = 0.5 * (a.z + b.z);
                        float area = tipArea(r);
                        if (area < uTip.y) {
                            // Thin: shape of r* and L_ref = 0.5·r*, so F = ∫f ds · 2(1 + hardness)
                            // / aa.
                            float x = 0.5 * (a.w + b.w) * segmentIntegral(p, a.xy, b.xy, vec2(0.0, uTip.y))
                                * (2.0 * (1.0 + clamp(uTip.x, 0.0, 1.0))) / uTip.y * gs;
                            thinT += x;
                            thinK += x * area / uTip.y;
                        } else {
                            float lref = max(0.5 * r, 1e-3);
                            logT += 0.5 * (a.w + b.w) * segmentIntegral(p, a.xy, b.xy, tipEdges(r)) / lref * gs;
                        }
                    }
                    float t = l2 > 1e-12 ? clamp(dot(p - a.xy, ab) / l2, 0.0, 1.0) : 0.0;
                    vec2 d = p - (a.xy + ab * t);
                    if (sameRadius) {
                        fMax = max(fMax, tipValue(sqrt(max(dot(d, d), 0.0)), uPts[k * CHUNK_PTS].z) * gs);
                    } else {
                        fMax = max(fMax, tipValue(length(d), mix(a.z, b.z, t)) * gs);
                    }
                }
            }
            if (accum) {
                // End caps: each real end adds half an L_ref (F += 0.5·f(d)).
                vec4 first = uPts[k * CHUNK_PTS];
                float gF = gateOf(pc, unpackRef(uRefs[k * CHUNK_GROUPS].x));
                float gL = gateOf(pc, uLastRef.rgb);
                float areaF = tipArea(first.z);
                if (areaF < uTip.y) {
                    float x = info.y * first.w * 0.5 * tipF(length(p - first.xy), vec2(0.0, uTip.y)) * gF;
                    thinT += x;
                    thinK += x * areaF / uTip.y;
                } else {
                    logT += info.y * first.w * 0.5 * tipF(length(p - first.xy), tipEdges(first.z)) * gF;
                }
                float areaL = tipArea(uLast.z);
                if (areaL < uTip.y) {
                    float x = info.z * uLast.w * 0.5 * tipF(length(p - uLast.xy), vec2(0.0, uTip.y)) * gL;
                    thinT += x;
                    thinK += x * areaL / uTip.y;
                } else {
                    logT += info.z * uLast.w * 0.5 * tipF(length(p - uLast.xy), tipEdges(uLast.z)) * gL;
                }
            }
        }

        fRun = q8(max(fRun, clamp(fMax, 0.0, 1.0)));
        if (accum) {
            float a = clamp(1.0 - exp(min(logT, 0.0)), 0.0, 1.0);
            float prev = aRun;
            if (thinT < 0.0) {
                // Thin deposits: interpolate toward k, weighted by deposit. This only deepens,
                // never fades. The rest is composited with screen.
                float a2 = clamp(1.0 - exp(thinT), 0.0, 1.0);
                float k2 = clamp(thinK / thinT, 0.0, 1.0);
                prev = prev + a2 * max(k2 - prev, 0.0);
            }
            aRun = q8(a + prev - a * prev);
        }
    }

    if (uOut.y < 0.5) {
        fragColor = vec4(fRun, aRun, 0.0, 1.0);
        return;
    }
    float c = accum ? min(fRun, aRun) : fRun;
    float alpha = clamp(clamp(uTip.w, 0.0, 1.0) * c, 0.0, 1.0);
    fragColor = vec4(alpha);
}
