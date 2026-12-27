// Stroke rasterizer: draws several chunks of one stroke per draw.
//
// A stroke is a polyline through the input points, without resampling. It is split into chunks of
// 32 points (31 segments). Neighboring chunks share a point, so each segment belongs to one chunk.
// Coverage of a stroke:
//   c = min(fMax, 1 − (1 − flow)^F)
//   fMax  Tip curve at the distance to the polyline. With flow = 1, c = fMax: the cross-section of
//         a straight stroke is the tip curve, whatever the point density or LOD.
//   F     Integral of the tip curve along the polyline divided by L_ref = 0.5·R, plus an end cap of
//         half an L_ref at both ends (a single click gives F = f(d)). The hard core is a chord
//         length, the soft edge uses 4-point Gauss–Legendre, so F does not depend on the point
//         density. Painting over the same place raises F, and c deepens up to fMax.
//
// Thin lines: the cross-section of the tip has the area A = R·(1 + hardness). When A is below the
// antialiasing width aa, the tip takes the shape at r* = aa / (1 + hardness), with edges 0 and aa,
// scaled by A / aa. The line fades evenly instead of breaking up. Each evaluation decides by the
// radius at that place. Thin segments and caps deposit with the shape and L_ref of r* into thinT,
// and weighted by A / aa into thinK:
//   prev = aRun + (1 − e^thinT)·max(thinK / thinT − aRun, 0)
//   aRun ← q8(a + prev − a·prev)
//
// Chunks are composited here, because blend modes and saveLayer are expensive on Impeller:
//   fRun ← q8(max(fRun, fMax_chunk))
//   aRun ← q8(a + aRun − a·aRun), a = 1 − (1 − flow)^F_chunk
//   c    = min(fRun, aRun), or fRun when all points have flow = 1
// q8 rounds to 8 bits after every chunk, so the result does not depend on how chunks are grouped
// into draws. A stroke with more than MAX_CHUNKS chunks is split in Dart into disjoint regions,
// each drawn with the chunks that touch it; other chunks contribute exactly 0 there. A small region
// that still has too many is relayed: leading groups write (fRun, aRun) to an 8-bit intermediate
// (mode 0), the next group continues from uPrev, and the last one draws coverage (mode 1).
//
// Inputs
//   uPts[i]       Point n of chunk k at k·32 + n. x, y and radius R in canvas pixels (LOD pixels of
//                 the coverage frame), pressure included; ln(1 − flow) ≤ 0, −30 for flow = 1.
//                 Chunks are in stroke order but need not be adjacent.
//   uGroups[i]    Bounding box of segment group g (points 4g … 4g + 4) of chunk k at k·8 + g: minX,
//                 minY, maxX, maxY, expanded by R + aa. The group contributes nothing outside and
//                 is skipped.
//   uChunkBox[k]  Bounding box of all points of chunk k, expanded the same way.
//   uChunk[k]     x = number of points, 1..32; y, z = 1 when the first / last point is an end of
//                 the stroke, 0 at a seam; w = 1 when all points have the same R, so that fMax
//                 needs only the shortest distance.
//   uLast         End point of the stroke, same components as uPts. Used only by the chunk with
//                 uChunk[k].z = 1.
//   uTip          x = hardness, 0..1; y = aa in LOD pixels, > 0, the minimum width of the soft
//                 edge; z = 1 when a point has flow < 1 and accumulation is needed; w = opacity,
//                 0..1, mode 1 only.
//   uOut          x = number of chunks, 1..MAX_CHUNKS; y = mode; z = 1 when uPrev is used.
//   uPrevRect     Rectangle of uPrev on the canvas in whole pixels: x, y, width, height. fRun =
//                 aRun = 0 outside.
//   uPrev         R = fRun, G = aRun of the leading groups, 8 bits, not a color.
//                 FilterQuality.none, 1:1 with canvas pixels. Bind any image when unused.
//
// Output
//   Mode 0: (fRun, aRun, 0, 1), written with BlendMode.src.
//   Mode 1: premultiplied white with a = opacity·c, drawn with srcOver (paint) or dstOut (erase).
//
// The canvas is translated by whole pixels and never scaled. Coordinates are those before the
// translation, also for intermediates. The pixel center is snapped first: on Impeller
// FlutterFragCoord is interpolated, and the result would depend on the drawn rectangle.

#include <flutter/runtime_effect.glsl>

precision highp float;

uniform vec4 uPts[256];
uniform vec4 uGroups[64];
uniform vec4 uChunkBox[8];
uniform vec4 uChunk[8];
uniform vec4 uLast;
uniform vec4 uTip;
uniform vec4 uOut;
uniform vec4 uPrevRect;
uniform sampler2D uPrev;

out vec4 fragColor;

const int MAX_CHUNKS = 8;      // Max chunks per draw (kStrokeChunksPerDraw in Dart)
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

void main() {
    // Snap to the pixel center: on Impeller FlutterFragCoord is interpolated and off in the last
    // bits.
    vec2 p = floor(FlutterFragCoord().xy) + 0.5;
    int chunks = int(clamp(uOut.x, 0.0, float(MAX_CHUNKS)) + 0.5);
    bool accum = uTip.z > 0.5;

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
        } else {
            float minD2 = 1e30;
            for (int g = 0; g < CHUNK_GROUPS; g++) {
                if (g * GROUP_SEGS + 1 >= count) break;
                if (!inBox(p, uGroups[k * CHUNK_GROUPS + g])) continue;
                for (int j = 0; j < GROUP_SEGS; j++) {
                    if (g * GROUP_SEGS + j + 1 >= count) break;
                    vec4 a = uPts[k * CHUNK_PTS + g * GROUP_SEGS + j];
                    vec4 b = uPts[k * CHUNK_PTS + g * GROUP_SEGS + j + 1];
                    vec2 ab = b.xy - a.xy;
                    float l2 = dot(ab, ab);
                    if (accum) {
                        float r = 0.5 * (a.z + b.z);
                        float area = tipArea(r);
                        if (area < uTip.y) {
                            // Thin: shape of r* and L_ref = 0.5·r*, so F = ∫f ds · 2(1 + hardness)
                            // / aa.
                            float x = 0.5 * (a.w + b.w) * segmentIntegral(p, a.xy, b.xy, vec2(0.0, uTip.y))
                                * (2.0 * (1.0 + clamp(uTip.x, 0.0, 1.0))) / uTip.y;
                            thinT += x;
                            thinK += x * area / uTip.y;
                        } else {
                            float lref = max(0.5 * r, 1e-3);
                            logT += 0.5 * (a.w + b.w) * segmentIntegral(p, a.xy, b.xy, tipEdges(r)) / lref;
                        }
                    }
                    float t = l2 > 1e-12 ? clamp(dot(p - a.xy, ab) / l2, 0.0, 1.0) : 0.0;
                    vec2 d = p - (a.xy + ab * t);
                    if (sameRadius) {
                        minD2 = min(minD2, dot(d, d));
                    } else {
                        fMax = max(fMax, tipValue(length(d), mix(a.z, b.z, t)));
                    }
                }
            }
            if (sameRadius) {
                fMax = minD2 < 1e29 ? tipValue(sqrt(max(minD2, 0.0)), uPts[k * CHUNK_PTS].z) : 0.0;
            }
            if (accum) {
                // End caps: each real end adds half an L_ref (F += 0.5·f(d)).
                vec4 first = uPts[k * CHUNK_PTS];
                float areaF = tipArea(first.z);
                if (areaF < uTip.y) {
                    float x = info.y * first.w * 0.5 * tipF(length(p - first.xy), vec2(0.0, uTip.y));
                    thinT += x;
                    thinK += x * areaF / uTip.y;
                } else {
                    logT += info.y * first.w * 0.5 * tipF(length(p - first.xy), tipEdges(first.z));
                }
                float areaL = tipArea(uLast.z);
                if (areaL < uTip.y) {
                    float x = info.z * uLast.w * 0.5 * tipF(length(p - uLast.xy), vec2(0.0, uTip.y));
                    thinT += x;
                    thinK += x * areaL / uTip.y;
                } else {
                    logT += info.z * uLast.w * 0.5 * tipF(length(p - uLast.xy), tipEdges(uLast.z));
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
