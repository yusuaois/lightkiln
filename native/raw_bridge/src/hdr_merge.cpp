#include "hdr_merge.h"

#include <algorithm>
#include <cmath>
#include <condition_variable>
#include <cstring>
#include <exception>
#include <limits>
#include <mutex>
#include <new>
#include <thread>
#include <vector>

namespace lightkiln
{
    namespace merge
    {
        namespace
        {
            // Raw data above this share of the saturation level counts as clipped.
            constexpr float kClipLine = 0.95f;
            // Over this last part below saturation the weight falls to 0 by smoothstep.
            constexpr float kFadeSpan = 0.1f;
            // Outside the clipped cells (including their margin) the validity rises from 0 to 1
            // over this many cells.
            constexpr int kFeatherCells = 6;
            // Exposure ratios use only samples that are within this range of the saturation level
            // in both frames.
            constexpr float kRatioLow = 0.05f, kRatioHigh = 0.8f;
            // A block for ghost removal is this many cells wide and high.
            constexpr int kGhostCells = 2;
            // A block is judged only when at least this share of its samples can be compared.
            constexpr float kGhostDecided = 0.25f;
            // Blocks whose average exceeds the threshold count as moved: off, low, medium, high.
            constexpr float kGhostThreshold[4] = {0, 2.6f, 1.9f, 1.4f};
            // Limit for the difference of a sample ÷ the expected variation.
            constexpr float kGhostClamp = 4;
            // Parts of the expected variation: error of the exposure ratio (as a share of the
            // brightness) and tolerance for misalignment (as a share of the gradient of the small
            // image).
            constexpr float kGhostRatioError = 0.03f, kGhostShift = 0.25f;
            // Approximate number of independent samples per channel (R, G, B) in a cell of the
            // small image.
            constexpr float kThumbSamples[3] = {4, 8, 4};
            // Pixels above this share of the saturation level are not compared.
            constexpr float kGhostHigh = 0.9f;
            // When more than this share of the blocks counts as moved, the detection is ignored.
            constexpr double kMovedTooMuch = 0.5;
            // Rows processed at once in a strip, and columns processed at once when resampling.
            constexpr int kBandRows = 32, kTileCols = 512;
            // Sampling positions outside the source by less than this use its edge.
            constexpr double kEdgeSlack = 1e-3;

            inline float smoothstep(float u) { return u <= 0 ? 0.0f : u >= 1 ? 1.0f : u * u * (3 - 2 * u); }

            bool is_identity(const Frame &f)
            {
                static const double eye[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1};
                return f.identity || std::memcmp(f.matrix, eye, sizeof eye) == 0;
            }

            bool invert3(const double *m, double *out)
            {
                const double a = m[0], b = m[1], c = m[2], d = m[3], e = m[4], f = m[5], g = m[6], h = m[7], i = m[8];
                const double det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g);
                if (!(std::fabs(det) > 1e-12))
                    return false;
                const double adj[9] = {e * i - f * h, c * h - b * i, b * f - c * e, f * g - d * i, a * i - c * g,
                                       c * d - a * f, d * h - e * g, b * g - a * h, a * e - b * d};
                for (int k = 0; k < 9; k++)
                    out[k] = adj[k] / det;
                return true;
            }

            // Maps a point of the reference to a point of this frame.
            struct Warp
            {
                bool identity = true;
                double m[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1};

                bool init(const Frame &f)
                {
                    identity = is_identity(f);
                    return identity || invert3(f.matrix, m);
                }
                // Returns false when the position is not finite.
                bool map(double x, double y, double &sx, double &sy) const
                {
                    const double w = m[6] * x + m[7] * y + m[8];
                    if (!(w > 1e-9))
                        return false;
                    sx = (m[0] * x + m[1] * y + m[2]) / w;
                    sy = (m[3] * x + m[4] * y + m[5]) / w;
                    return true;
                }
            };

            // Validity (0–255): 0 in clipped cells and within grow cells around them, then rising
            // to 255 over kFeatherCells cells.
            std::vector<uint8_t> validity(const Frame &f, int cw, int ch, int grow)
            {
                const size_t n = static_cast<size_t>(cw) * static_cast<size_t>(ch);
                // 3-4 chamfer distance, in thirds of a cell.
                constexpr uint16_t kFar = 60000;
                std::vector<uint16_t> dist(n, kFar);
                float line[3];
                for (int c = 0; c < 3; c++)
                    line[c] = kClipLine * f.sat[c] / std::max(f.cell_scale[c], 1e-30f);
                for (size_t i = 0; i < n; i++)
                {
                    const uint16_t *m = f.cell_max + i * 3;
                    if (static_cast<float>(m[0]) >= line[0] || static_cast<float>(m[1]) >= line[1] ||
                        static_cast<float>(m[2]) >= line[2])
                        dist[i] = 0;
                }
                auto relax = [&](size_t at, int x, int y, int dx, int dy, int cost) {
                    const int nx = x + dx, ny = y + dy;
                    if (nx < 0 || ny < 0 || nx >= cw || ny >= ch)
                        return;
                    const int v = dist[static_cast<size_t>(ny) * static_cast<size_t>(cw) + static_cast<size_t>(nx)] + cost;
                    if (v < dist[at])
                        dist[at] = static_cast<uint16_t>(v);
                };
                for (int y = 0; y < ch; y++)
                    for (int x = 0; x < cw; x++)
                    {
                        const size_t at = static_cast<size_t>(y) * static_cast<size_t>(cw) + static_cast<size_t>(x);
                        relax(at, x, y, -1, 0, 3);
                        relax(at, x, y, -1, -1, 4);
                        relax(at, x, y, 0, -1, 3);
                        relax(at, x, y, 1, -1, 4);
                    }
                for (int y = ch - 1; y >= 0; y--)
                    for (int x = cw - 1; x >= 0; x--)
                    {
                        const size_t at = static_cast<size_t>(y) * static_cast<size_t>(cw) + static_cast<size_t>(x);
                        relax(at, x, y, 1, 0, 3);
                        relax(at, x, y, 1, 1, 4);
                        relax(at, x, y, 0, 1, 3);
                        relax(at, x, y, -1, 1, 4);
                    }
                // The distance of grow cells along a diagonal is 4 · grow: everything within it is
                // 0.
                const int zero = 4 * grow;
                std::vector<uint8_t> out(n);
                for (size_t i = 0; i < n; i++)
                {
                    const float u = static_cast<float>(dist[i] - zero) / static_cast<float>(3 * kFeatherCells);
                    out[i] = static_cast<uint8_t>(std::lround(255 * smoothstep(u)));
                }
                return out;
            }

            // Small image of a frame, read on the cells of the reference: directly without
            // alignment, otherwise bilinear.
            struct ThumbView
            {
                const Frame *frame = nullptr;
                Warp warp;
                const uint8_t *valid = nullptr;
                int cw = 0, ch = 0;

                // Cells in row cy of the reference. rgb gets the linear values (cw × 3), and ok
                // whether a cell is usable: inside the picture, with a validity of at least least
                // around it, and with all channels below high of the saturation level.
                void row(int cy, int least, float high, float *rgb, uint8_t *ok) const
                {
                    const Frame &f = *frame;
                    const size_t stride = static_cast<size_t>(cw);
                    for (int cx = 0; cx < cw; cx++)
                    {
                        float *o = rgb + static_cast<size_t>(cx) * 3;
                        ok[cx] = 0;
                        o[0] = o[1] = o[2] = 0;
                        if (warp.identity)
                        {
                            const size_t at = static_cast<size_t>(cy) * stride + static_cast<size_t>(cx);
                            if (valid[at] < least)
                                continue;
                            for (int c = 0; c < 3; c++)
                                o[c] = static_cast<float>(f.thumb[at * 3 + static_cast<size_t>(c)]) * f.scale[c];
                        }
                        else
                        {
                            const double half = (kCell - 1) / 2.0;
                            double sx, sy;
                            if (!warp.map(kCell * cx + half, kCell * cy + half, sx, sy))
                                continue;
                            const double u = (sx - half) / kCell, v = (sy - half) / kCell;
                            if (!(u >= 0 && v >= 0 && u <= cw - 1 && v <= ch - 1))
                                continue;
                            const int x0 = std::min(static_cast<int>(u), std::max(cw - 2, 0));
                            const int y0 = std::min(static_cast<int>(v), std::max(ch - 2, 0));
                            const int x1 = std::min(x0 + 1, cw - 1), y1 = std::min(y0 + 1, ch - 1);
                            const float fx = static_cast<float>(u - x0), fy = static_cast<float>(v - y0);
                            const size_t a = static_cast<size_t>(y0) * stride + static_cast<size_t>(x0);
                            const size_t b = static_cast<size_t>(y0) * stride + static_cast<size_t>(x1);
                            const size_t c2 = static_cast<size_t>(y1) * stride + static_cast<size_t>(x0);
                            const size_t d = static_cast<size_t>(y1) * stride + static_cast<size_t>(x1);
                            if (std::min(std::min(valid[a], valid[b]), std::min(valid[c2], valid[d])) < least)
                                continue;
                            const float wa = (1 - fx) * (1 - fy), wb = fx * (1 - fy), wc = (1 - fx) * fy, wd = fx * fy;
                            for (size_t c = 0; c < 3; c++)
                                o[c] = (static_cast<float>(f.thumb[a * 3 + c]) * wa + static_cast<float>(f.thumb[b * 3 + c]) * wb +
                                        static_cast<float>(f.thumb[c2 * 3 + c]) * wc + static_cast<float>(f.thumb[d * 3 + c]) * wd) *
                                       f.scale[c];
                        }
                        ok[cx] = o[0] < high * f.sat[0] && o[1] < high * f.sat[1] && o[2] < high * f.sat[2];
                    }
                }
            };

            // Ghost removal: compares frame with other and sets flags to 1 for moved blocks.
            void compare_blocks(const ThumbView &frame, const ThumbView &other, const Options &opt, float threshold,
                                std::vector<uint8_t> &flags)
            {
                const int cw = frame.cw, ch = frame.ch;
                const int gw = (cw + kGhostCells - 1) / kGhostCells;
                const size_t row = static_cast<size_t>(cw);
                const float ta = static_cast<float>(frame.frame->exposure), tb = static_cast<float>(other.frame->exposure);
                const float well_a = static_cast<float>(frame.frame->full_well), read_a = static_cast<float>(opt.read_noise) / well_a;
                const float well_b = static_cast<float>(other.frame->full_well), read_b = static_cast<float>(opt.read_noise) / well_b;
                // Three rows of other (above, current, below), for the gradient.
                std::vector<float> a(row * 3), b[3];
                std::vector<uint8_t> a_ok(row), b_ok[3];
                for (int k = 0; k < 3; k++)
                {
                    b[k].resize(row * 3);
                    b_ok[k].assign(row, 0);
                }
                std::vector<float> sum(static_cast<size_t>(gw));
                std::vector<int> count(static_cast<size_t>(gw));
                other.row(0, 1, kGhostHigh, b[1].data(), b_ok[1].data());
                for (int cy = 0; cy < ch; cy++)
                {
                    if (cy % kGhostCells == 0)
                    {
                        std::fill(sum.begin(), sum.end(), 0.0f);
                        std::fill(count.begin(), count.end(), 0);
                    }
                    if (cy + 1 < ch)
                        other.row(cy + 1, 1, kGhostHigh, b[2].data(), b_ok[2].data());
                    else
                        std::fill(b_ok[2].begin(), b_ok[2].end(), static_cast<uint8_t>(0));
                    frame.row(cy, 1, kGhostHigh, a.data(), a_ok.data());
                    for (int cx = 0; cx < cw; cx++)
                    {
                        if (!a_ok[static_cast<size_t>(cx)] || !b_ok[1][static_cast<size_t>(cx)])
                            continue;
                        const size_t at = static_cast<size_t>(cx) * 3;
                        const bool left = cx > 0 && b_ok[1][static_cast<size_t>(cx - 1)];
                        const bool right = cx + 1 < cw && b_ok[1][static_cast<size_t>(cx + 1)];
                        const bool up = b_ok[0][static_cast<size_t>(cx)] != 0, down = b_ok[2][static_cast<size_t>(cx)] != 0;
                        float z = 0;
                        for (size_t c = 0; c < 3; c++)
                        {
                            const float va = a[at + c], vb = b[1][at + c];
                            const float la = va / ta, lb = vb / tb;
                            // Gradient: central difference with both neighbors, one-sided with a
                            // single one.
                            float gx = 0, gy = 0;
                            if (left && right)
                                gx = (b[1][at + 3 + c] - b[1][at - 3 + c]) / 2;
                            else if (right)
                                gx = b[1][at + 3 + c] - vb;
                            else if (left)
                                gx = vb - b[1][at - 3 + c];
                            if (up && down)
                                gy = (b[2][at + c] - b[0][at + c]) / 2;
                            else if (down)
                                gy = b[2][at + c] - vb;
                            else if (up)
                                gy = vb - b[0][at + c];
                            const float grad = std::sqrt(gx * gx + gy * gy) / tb * kGhostShift;
                            const float na = (va / well_a + read_a * read_a) / (ta * ta * kThumbSamples[c]);
                            const float nb = (vb / well_b + read_b * read_b) / (tb * tb * kThumbSamples[c]);
                            const float level = kGhostRatioError * (la + lb) / 2;
                            const float sigma = std::sqrt(na + nb + level * level + grad * grad);
                            z += std::min(kGhostClamp, std::fabs(la - lb) / sigma);
                        }
                        sum[static_cast<size_t>(cx / kGhostCells)] += z;
                        count[static_cast<size_t>(cx / kGhostCells)] += 3;
                    }
                    if (cy % kGhostCells == kGhostCells - 1 || cy == ch - 1)
                    {
                        const int gy = cy / kGhostCells;
                        const int rows = cy - gy * kGhostCells + 1;
                        for (int gx = 0; gx < gw; gx++)
                        {
                            const int cols = std::min(kGhostCells, cw - gx * kGhostCells);
                            const int n = count[static_cast<size_t>(gx)];
                            if (static_cast<float>(n) < kGhostDecided * static_cast<float>(rows * cols * 3))
                                continue;
                            if (sum[static_cast<size_t>(gx)] > threshold * static_cast<float>(n))
                                flags[static_cast<size_t>(gy) * static_cast<size_t>(gw) + static_cast<size_t>(gx)] = 1;
                        }
                    }
                    b[0].swap(b[1]);
                    b_ok[0].swap(b_ok[1]);
                    b[1].swap(b[2]);
                    b_ok[1].swap(b_ok[2]);
                }
            }

            // What the merge needs for a frame.
            struct Prepared
            {
                const Frame *frame = nullptr;
                Warp warp;
                std::vector<uint8_t> valid;
                // Moved blocks (0 or 255), extended by one block. Empty when there are none.
                std::vector<uint8_t> moved;
                float t = 1;
                // Pixel × to_sat = share of the saturation level.
                float to_sat[3] = {1, 1, 1};
            };

            struct Shared
            {
                Options opt;
                int count = 0;
                int cw = 0, ch = 0, gw = 0, gh = 0;
                std::vector<Prepared> frames;
                // Order of processing: reference, shorter frames from near to far, longer frames
                // from near to far. side is 0, −1 or +1.
                std::vector<int> order, side;
                // Position of every column in the validity cells and in the ghost blocks: the cell
                // on the left and the weight of the one on the right.
                std::vector<int> cell_x0, ghost_x0;
                std::vector<float> cell_fx, ghost_fx;
            };

            // Finds the cells around the position at among n cells: i0 on the left and the weight f
            // of the one on the right. Positions beyond the ends use the edge.
            void grid_position(double at, int n, int &i0, float &f)
            {
                const double u = std::min(std::max(at, 0.0), static_cast<double>(n - 1));
                i0 = std::min(static_cast<int>(u), std::max(n - 2, 0));
                f = n > 1 ? static_cast<float>(u - i0) : 0.0f;
            }

            // Buffers of a thread.
            struct Scratch
            {
                std::vector<uint16_t> raw;
                // For every pixel of a strip: linear value of the current frame, fade, and validity
                // × fade (−1 without a pixel).
                std::vector<float> value, fade, weight;
                // Denominator, and the largest validity × fade in the reference and in the frames
                // already processed on the same side.
                std::vector<float> den, avail_ref, avail;
                // Shortest frame at every pixel: value, fade, normal weight, share left after ghost
                // removal, exposure.
                std::vector<float> last, last_fade, last_weight, last_stay, last_t;
                // Validity and moved share for the current row, already interpolated vertically.
                std::vector<float> row_valid, row_moved;
                uint64_t histogram[kHistBins] = {};
            };

            inline float fade_of(const float *v, const float *to_sat)
            {
                const float r = std::max(std::max(v[0] * to_sat[0], v[1] * to_sat[1]), v[2] * to_sat[2]);
                return smoothstep((1 - r) / kFadeSpan);
            }

            // Loads a frame without alignment: a plain copy.
            bool load_plain(const Shared &s, const Prepared &p, Scratch &t, int y0, int y1)
            {
                const int w = s.opt.width, rows = y1 - y0;
                const Frame &f = *p.frame;
                if (!f.pixels->read(0, y0, w, rows, t.raw.data()))
                    return false;
                const float s0 = f.scale[0], s1 = f.scale[1], s2 = f.scale[2];
                for (int y = y0; y < y1; y++)
                {
                    // Validity of this row: interpolate vertically first.
                    int cy0;
                    float fy;
                    grid_position((y - (kCell - 1) / 2.0) / kCell, s.ch, cy0, fy);
                    const int cy1 = std::min(cy0 + 1, s.ch - 1);
                    const uint8_t *va = p.valid.data() + static_cast<size_t>(cy0) * static_cast<size_t>(s.cw);
                    const uint8_t *vb = p.valid.data() + static_cast<size_t>(cy1) * static_cast<size_t>(s.cw);
                    for (int cx = 0; cx < s.cw; cx++)
                        t.row_valid[static_cast<size_t>(cx)] =
                            (static_cast<float>(va[cx]) * (1 - fy) + static_cast<float>(vb[cx]) * fy) * (1.0f / 255);

                    const size_t at = static_cast<size_t>(y - y0) * static_cast<size_t>(w);
                    const uint16_t *in = t.raw.data() + at * 3;
                    float *value = t.value.data() + at * 3, *fade = t.fade.data() + at, *weight = t.weight.data() + at;
                    for (int x = 0; x < w; x++)
                    {
                        float v[3] = {static_cast<float>(in[0]) * s0, static_cast<float>(in[1]) * s1,
                                      static_cast<float>(in[2]) * s2};
                        value[0] = v[0];
                        value[1] = v[1];
                        value[2] = v[2];
                        const size_t cx = static_cast<size_t>(s.cell_x0[static_cast<size_t>(x)]);
                        const float fx = s.cell_fx[static_cast<size_t>(x)];
                        const size_t cx1 = std::min(cx + 1, static_cast<size_t>(s.cw - 1));
                        const float valid = t.row_valid[cx] * (1 - fx) + t.row_valid[cx1] * fx;
                        fade[x] = fade_of(v, p.to_sat);
                        weight[x] = valid * fade[x];
                        in += 3;
                        value += 3;
                    }
                }
                return true;
            }

            inline void catmull_rom(float f, float *w)
            {
                const float f2 = f * f, f3 = f2 * f;
                w[0] = -0.5f * f3 + f2 - 0.5f * f;
                w[1] = 1.5f * f3 - 2.5f * f2 + 1;
                w[2] = -1.5f * f3 + 2 * f2 + 0.5f * f;
                w[3] = 0.5f * f3 - 0.5f * f2;
            }

            // Loads an aligned frame with Catmull-Rom sampling, clamped to the range of the nearest
            // 2×2 samples to avoid dark halos around bright edges. The validity is bilinear.
            bool load_warped(const Shared &s, const Prepared &p, Scratch &t, int y0, int y1)
            {
                const int w = s.opt.width, h = s.opt.height;
                const Frame &f = *p.frame;
                const double half = (kCell - 1) / 2.0;
                for (int tx0 = 0; tx0 < w; tx0 += kTileCols)
                {
                    const int tx1 = std::min(w, tx0 + kTileCols);
                    // Bounds of this tile in the source, from its four corners.
                    double lo_x = 1e300, lo_y = 1e300, hi_x = -1e300, hi_y = -1e300;
                    bool finite = true;
                    const int xs[2] = {tx0, tx1 - 1}, ys[2] = {y0, y1 - 1};
                    for (int k = 0; k < 4; k++)
                    {
                        double sx, sy;
                        if (!p.warp.map(xs[k & 1], ys[k >> 1], sx, sy))
                        {
                            finite = false;
                            break;
                        }
                        lo_x = std::min(lo_x, sx);
                        hi_x = std::max(hi_x, sx);
                        lo_y = std::min(lo_y, sy);
                        hi_y = std::max(hi_y, sy);
                    }
                    int rx0 = 0, ry0 = 0, rw = 0, rh = 0;
                    if (finite && hi_x >= -2 && hi_y >= -2 && lo_x <= w + 1 && lo_y <= h + 1)
                    {
                        rx0 = std::max(0, static_cast<int>(std::floor(lo_x)) - 2);
                        ry0 = std::max(0, static_cast<int>(std::floor(lo_y)) - 2);
                        const int rx1 = std::min(w, static_cast<int>(std::floor(hi_x)) + 4);
                        const int ry1 = std::min(h, static_cast<int>(std::floor(hi_y)) + 4);
                        rw = std::max(0, rx1 - rx0);
                        rh = std::max(0, ry1 - ry0);
                    }
                    const bool any = rw > 0 && rh > 0;
                    if (any)
                    {
                        const size_t need = static_cast<size_t>(rw) * static_cast<size_t>(rh) * 3;
                        if (t.raw.size() < need)
                            t.raw.resize(need);
                        if (!f.pixels->read(rx0, ry0, rw, rh, t.raw.data()))
                            return false;
                    }
                    for (int y = y0; y < y1; y++)
                    {
                        const size_t at = static_cast<size_t>(y - y0) * static_cast<size_t>(w) + static_cast<size_t>(tx0);
                        float *value = t.value.data() + at * 3, *fade = t.fade.data() + at, *weight = t.weight.data() + at;
                        for (int x = tx0; x < tx1; x++, value += 3, fade++, weight++)
                        {
                            double sx, sy;
                            *weight = -1;
                            value[0] = value[1] = value[2] = 0;
                            if (!any || !p.warp.map(x, y, sx, sy))
                                continue;
                            if (!(sx >= -kEdgeSlack && sy >= -kEdgeSlack && sx <= w - 1 + kEdgeSlack &&
                                  sy <= h - 1 + kEdgeSlack))
                                continue;
                            sx = std::min(std::max(sx, 0.0), static_cast<double>(w - 1));
                            sy = std::min(std::max(sy, 0.0), static_cast<double>(h - 1));
                            const int ix = static_cast<int>(sx), iy = static_cast<int>(sy);
                            float wx[4], wy[4];
                            catmull_rom(static_cast<float>(sx - ix), wx);
                            catmull_rom(static_cast<float>(sy - iy), wy);
                            // Positions of the four rows and columns. Outside the loaded area use
                            // its edge.
                            size_t col[4], line[4];
                            for (int k = 0; k < 4; k++)
                            {
                                const int cx = std::min(std::max(ix - 1 + k, rx0), rx0 + rw - 1) - rx0;
                                const int cy = std::min(std::max(iy - 1 + k, ry0), ry0 + rh - 1) - ry0;
                                col[k] = static_cast<size_t>(cx) * 3;
                                line[k] = static_cast<size_t>(cy) * static_cast<size_t>(rw) * 3;
                            }
                            const uint16_t *src = t.raw.data();
                            float v[3];
                            for (size_t c = 0; c < 3; c++)
                            {
                                float sum = 0;
                                for (int j = 0; j < 4; j++)
                                {
                                    const uint16_t *r = src + line[j] + c;
                                    sum += wy[j] * (wx[0] * static_cast<float>(r[col[0]]) + wx[1] * static_cast<float>(r[col[1]]) +
                                                    wx[2] * static_cast<float>(r[col[2]]) + wx[3] * static_cast<float>(r[col[3]]));
                                }
                                const float a = static_cast<float>(src[line[1] + col[1] + c]);
                                const float b = static_cast<float>(src[line[1] + col[2] + c]);
                                const float d = static_cast<float>(src[line[2] + col[1] + c]);
                                const float e = static_cast<float>(src[line[2] + col[2] + c]);
                                const float lo = std::min(std::min(a, b), std::min(d, e));
                                const float hi = std::max(std::max(a, b), std::max(d, e));
                                v[c] = std::min(std::max(sum, lo), hi) * f.scale[c];
                                value[c] = v[c];
                            }
                            // Validity.
                            int cx0, cy0;
                            float fx, fy;
                            grid_position((sx - half) / kCell, s.cw, cx0, fx);
                            grid_position((sy - half) / kCell, s.ch, cy0, fy);
                            const int cx1 = std::min(cx0 + 1, s.cw - 1), cy1 = std::min(cy0 + 1, s.ch - 1);
                            const uint8_t *va = p.valid.data() + static_cast<size_t>(cy0) * static_cast<size_t>(s.cw);
                            const uint8_t *vb = p.valid.data() + static_cast<size_t>(cy1) * static_cast<size_t>(s.cw);
                            const float top = static_cast<float>(va[cx0]) * (1 - fx) + static_cast<float>(va[cx1]) * fx;
                            const float bottom = static_cast<float>(vb[cx0]) * (1 - fx) + static_cast<float>(vb[cx1]) * fx;
                            const float valid = (top * (1 - fy) + bottom * fy) * (1.0f / 255);
                            *fade = fade_of(v, p.to_sat);
                            *weight = valid * *fade;
                        }
                    }
                }
                return true;
            }

            // Merges rows [y0, y1) into out (width × 3 per row).
            //
            // The shortest frame at a pixel always counts, whatever its validity and fade. Where it
            // reaches saturation itself, that share becomes white: all channels get the level of
            // the brightest one after white balance. The other frames are weighted by validity ×
            // fade.
            bool merge_band(const Shared &s, Scratch &t, int y0, int y1, float *out)
            {
                const int w = s.opt.width, rows = y1 - y0;
                const size_t n = static_cast<size_t>(w) * static_cast<size_t>(rows);
                constexpr float kNone = std::numeric_limits<float>::infinity();
                std::fill(out, out + n * 3, 0.0f);
                std::fill(t.den.begin(), t.den.begin() + static_cast<std::ptrdiff_t>(n), 0.0f);
                std::fill(t.last_t.begin(), t.last_t.begin() + static_cast<std::ptrdiff_t>(n), kNone);

                for (size_t k = 0; k < s.order.size(); k++)
                {
                    const Prepared &p = s.frames[static_cast<size_t>(s.order[k])];
                    const int side = s.side[k];
                    if (!(p.warp.identity ? load_plain(s, p, t, y0, y1) : load_warped(s, p, t, y0, y1)))
                        return false;
                    // The other side starts again from the reference.
                    if (k > 0 && side != s.side[k - 1])
                        std::copy(t.avail_ref.begin(), t.avail_ref.begin() + static_cast<std::ptrdiff_t>(n), t.avail.begin());
                    const bool ghosts = side != 0 && !p.moved.empty();
                    const float exposure = p.t;
                    for (int y = y0; y < y1; y++)
                    {
                        if (ghosts)
                        {
                            int gy0;
                            float fy;
                            grid_position((y + 0.5) / (kCell * kGhostCells) - 0.5, s.gh, gy0, fy);
                            const int gy1 = std::min(gy0 + 1, s.gh - 1);
                            const uint8_t *ma = p.moved.data() + static_cast<size_t>(gy0) * static_cast<size_t>(s.gw);
                            const uint8_t *mb = p.moved.data() + static_cast<size_t>(gy1) * static_cast<size_t>(s.gw);
                            for (int gx = 0; gx < s.gw; gx++)
                                t.row_moved[static_cast<size_t>(gx)] =
                                    (static_cast<float>(ma[gx]) * (1 - fy) + static_cast<float>(mb[gx]) * fy) * (1.0f / 255);
                        }
                        const size_t at = static_cast<size_t>(y - y0) * static_cast<size_t>(w);
                        const float *value = t.value.data() + at * 3, *fade = t.fade.data() + at, *weight = t.weight.data() + at;
                        float *num = out + at * 3, *den = t.den.data() + at;
                        float *avail = t.avail.data() + at, *avail_ref = t.avail_ref.data() + at;
                        float *last = t.last.data() + at * 3, *last_fade = t.last_fade.data() + at;
                        float *last_weight = t.last_weight.data() + at, *last_stay = t.last_stay.data() + at;
                        float *last_t = t.last_t.data() + at;
                        for (int x = 0; x < w; x++, value += 3, num += 3, last += 3)
                        {
                            const float q0 = weight[x];
                            if (q0 < 0)
                                continue;
                            float stay = 1;
                            if (side == 0)
                            {
                                avail_ref[x] = q0;
                                avail[x] = q0;
                            }
                            else
                            {
                                if (ghosts)
                                {
                                    const size_t gx = static_cast<size_t>(s.ghost_x0[static_cast<size_t>(x)]);
                                    const float fx = s.ghost_fx[static_cast<size_t>(x)];
                                    const size_t gx1 = std::min(gx + 1, static_cast<size_t>(s.gw - 1));
                                    const float moved = t.row_moved[gx] * (1 - fx) + t.row_moved[gx1] * fx;
                                    // Where something moved, this frame gives way by as much as the
                                    // frames nearer to the reference are available.
                                    stay = 1 - moved * avail[x];
                                }
                                avail[x] = std::max(avail[x], q0);
                            }
                            const float q = q0 * stay;
                            if (exposure < last_t[x])
                            {
                                // This frame is the shortest so far: keep it aside and add the
                                // previous one with its normal weight.
                                if (last_t[x] != kNone)
                                {
                                    const float lq = last_weight[x];
                                    num[0] += lq * last[0];
                                    num[1] += lq * last[1];
                                    num[2] += lq * last[2];
                                    den[x] += lq * last_t[x];
                                }
                                last[0] = value[0];
                                last[1] = value[1];
                                last[2] = value[2];
                                last_fade[x] = fade[x];
                                last_weight[x] = q;
                                last_stay[x] = stay;
                                last_t[x] = exposure;
                                continue;
                            }
                            num[0] += q * value[0];
                            num[1] += q * value[1];
                            num[2] += q * value[2];
                            den[x] += q * exposure;
                        }
                    }
                }

                // Finally add the shortest frame and divide by the weights.
                const float *wb = s.opt.wb, *luma = s.opt.luma;
                for (int y = y0; y < y1; y++)
                {
                    const size_t at = static_cast<size_t>(y - y0) * static_cast<size_t>(w);
                    float *o = out + at * 3;
                    const float *den = t.den.data() + at;
                    const float *last = t.last.data() + at * 3, *last_fade = t.last_fade.data() + at;
                    const float *last_stay = t.last_stay.data() + at, *last_t = t.last_t.data() + at;
                    for (int x = 0; x < w; x++, o += 3, last += 3)
                    {
                        const float top = std::max(std::max(last[0] * wb[0], last[1] * wb[1]), last[2] * wb[2]);
                        const float own = last_fade[x], stay = last_stay[x], lt = last_t[x];
                        const float total = den[x] + stay * lt;
                        for (int c = 0; c < 3; c++)
                        {
                            const float mixed = own * last[c] + (1 - own) * (top / wb[c]);
                            const float v = total > 0 ? (o[c] + stay * mixed) / total : mixed / lt;
                            // Write 0 for anything that is not a finite positive number.
                            o[c] = v > 0 && v <= std::numeric_limits<float>::max() ? v : 0.0f;
                        }
                        if (((x | y) & 1) == 0)
                        {
                            const float level = o[0] * luma[0] + o[1] * luma[1] + o[2] * luma[2];
                            int bin = 0;
                            if (level > 0)
                            {
                                const float at_stop = (std::log2(level) - static_cast<float>(kHistMinLog2)) * kHistPerStop;
                                bin = at_stop < 0 ? 0 : 1 + std::min(static_cast<int>(at_stop), kHistStops * kHistPerStop);
                            }
                            t.histogram[bin]++;
                        }
                    }
                }
                return true;
            }

            bool sane(const Frame *frames, int count, const Options &opt)
            {
                if (!frames || count < 1 || count > kMaxFrames || opt.width < 1 || opt.height < 1)
                    return false;
                if (opt.reference < 0 || opt.reference >= count || opt.strip_rows < 1 || opt.threads < 1)
                    return false;
                if (opt.clip_grow_cells < 0 || opt.clip_grow_cells > 64 || !(opt.read_noise >= 0))
                    return false;
                for (int c = 0; c < 3; c++)
                    if (!(opt.wb[c] > 0) || !std::isfinite(opt.wb[c]) || !std::isfinite(opt.luma[c]))
                        return false;
                for (int i = 0; i < count; i++)
                {
                    const Frame &f = frames[i];
                    if (!f.pixels || !f.thumb || !f.cell_max || !(f.exposure > 0) || !std::isfinite(f.exposure) ||
                        !(f.full_well > 0))
                        return false;
                    for (int c = 0; c < 3; c++)
                        if (!(f.scale[c] > 0) || !(f.sat[c] > 0) || !(f.cell_scale[c] > 0) || !std::isfinite(f.scale[c]) ||
                            !std::isfinite(f.sat[c]) || !std::isfinite(f.cell_scale[c]))
                            return false;
                }
                return is_identity(frames[opt.reference]) && frames[opt.reference].exposure == 1;
            }

            // Finds the blocks for ghost removal by comparing every frame with all frames between
            // it and the reference. Returns the share of moved blocks.
            double find_ghosts(Shared &s, float threshold)
            {
                const size_t blocks = static_cast<size_t>(s.gw) * static_cast<size_t>(s.gh);
                std::vector<ThumbView> views(static_cast<size_t>(s.count));
                for (int i = 0; i < s.count; i++)
                {
                    ThumbView &v = views[static_cast<size_t>(i)];
                    v.frame = s.frames[static_cast<size_t>(i)].frame;
                    v.warp = s.frames[static_cast<size_t>(i)].warp;
                    v.valid = s.frames[static_cast<size_t>(i)].valid.data();
                    v.cw = s.cw;
                    v.ch = s.ch;
                }
                std::vector<uint8_t> any(blocks, 0);
                // Frames of one side are together in order, from near to far: compare frame k with
                // the reference and with the earlier ones of its side.
                for (size_t k = 1; k < s.order.size(); k++)
                {
                    std::vector<uint8_t> flags(blocks, 0);
                    for (size_t j = 0; j < k; j++)
                        if (j == 0 || s.side[j] == s.side[k])
                            compare_blocks(views[static_cast<size_t>(s.order[k])], views[static_cast<size_t>(s.order[j])],
                                           s.opt, threshold, flags);
                    // Extend by one block.
                    std::vector<uint8_t> &moved = s.frames[static_cast<size_t>(s.order[k])].moved;
                    moved.assign(blocks, 0);
                    bool some = false;
                    for (int gy = 0; gy < s.gh; gy++)
                        for (int gx = 0; gx < s.gw; gx++)
                        {
                            const size_t at = static_cast<size_t>(gy) * static_cast<size_t>(s.gw) + static_cast<size_t>(gx);
                            if (!flags[at])
                                continue;
                            any[at] = 1;
                            some = true;
                            for (int dy = -1; dy <= 1; dy++)
                                for (int dx = -1; dx <= 1; dx++)
                                {
                                    const int nx = gx + dx, ny = gy + dy;
                                    if (nx >= 0 && ny >= 0 && nx < s.gw && ny < s.gh)
                                        moved[static_cast<size_t>(ny) * static_cast<size_t>(s.gw) + static_cast<size_t>(nx)] = 255;
                                }
                        }
                    if (!some)
                        moved.clear();
                }
                size_t flagged = 0;
                for (uint8_t f : any)
                    flagged += f;
                return static_cast<double>(flagged) / static_cast<double>(blocks);
            }

            // Several threads process strips, and the results are passed on in order.
            struct Run
            {
                const Shared *shared = nullptr;
                StripSink *sink = nullptr;
                const std::atomic<int> *cancel = nullptr;
                std::atomic<int> *rows_done = nullptr;
                int strips = 0;
                std::atomic<int> next{0};
                std::atomic<int> status{static_cast<int>(Status::ok)};
                std::mutex mutex;
                std::condition_variable turn;
                int committed = 0;
                uint64_t histogram[kHistBins] = {};

                void stop(Status why)
                {
                    int ok = static_cast<int>(Status::ok);
                    status.compare_exchange_strong(ok, static_cast<int>(why));
                    std::lock_guard<std::mutex> lock(mutex);
                    turn.notify_all();
                }
                bool stopped() const { return status.load() != static_cast<int>(Status::ok); }

                void work()
                {
                    const Shared &s = *shared;
                    const int w = s.opt.width, h = s.opt.height;
                    Scratch t;
                    std::vector<float> strip;
                    try
                    {
                        const size_t band = static_cast<size_t>(w) * static_cast<size_t>(std::min(kBandRows, h));
                        t.raw.resize(band * 3);
                        t.value.resize(band * 3);
                        t.fade.resize(band);
                        t.weight.resize(band);
                        t.den.resize(band);
                        t.avail_ref.resize(band);
                        t.avail.resize(band);
                        t.last.resize(band * 3);
                        t.last_fade.resize(band);
                        t.last_weight.resize(band);
                        t.last_stay.resize(band);
                        t.last_t.resize(band);
                        t.row_valid.resize(static_cast<size_t>(s.cw));
                        t.row_moved.resize(static_cast<size_t>(s.gw));
                        strip.resize(static_cast<size_t>(w) * static_cast<size_t>(std::min(s.opt.strip_rows, h)) * 3);
                    }
                    catch (const std::bad_alloc &)
                    {
                        stop(Status::out_of_memory);
                        return;
                    }
                    for (;;)
                    {
                        const int index = next.fetch_add(1);
                        if (index >= strips || stopped())
                            break;
                        if (cancel && cancel->load(std::memory_order_relaxed))
                        {
                            stop(Status::cancelled);
                            break;
                        }
                        const int y0 = index * s.opt.strip_rows, y1 = std::min(h, y0 + s.opt.strip_rows);
                        bool ok = true;
                        for (int b0 = y0; b0 < y1 && ok; b0 += kBandRows)
                        {
                            const int b1 = std::min(y1, b0 + kBandRows);
                            if (stopped())
                                return;
                            if (cancel && cancel->load(std::memory_order_relaxed))
                            {
                                stop(Status::cancelled);
                                return;
                            }
                            try
                            {
                                ok = merge_band(s, t, b0, b1, strip.data() + static_cast<size_t>(b0 - y0) * static_cast<size_t>(w) * 3);
                            }
                            catch (const std::bad_alloc &)
                            {
                                stop(Status::out_of_memory);
                                return;
                            }
                            if (ok && rows_done)
                                rows_done->fetch_add(b1 - b0);
                        }
                        if (!ok)
                        {
                            stop(Status::read_failed);
                            break;
                        }
                        void *encoded = sink->encode(y0, y1, strip.data());
                        if (!encoded)
                        {
                            stop(Status::write_failed);
                            break;
                        }
                        std::unique_lock<std::mutex> lock(mutex);
                        turn.wait(lock, [&] { return committed == index || stopped(); });
                        if (stopped())
                        {
                            lock.unlock();
                            sink->discard(encoded);
                            break;
                        }
                        const bool written = sink->commit(y0, y1, encoded);
                        committed++;
                        lock.unlock();
                        if (!written)
                            stop(Status::write_failed);
                        else
                            turn.notify_all();
                    }
                    std::lock_guard<std::mutex> lock(mutex);
                    for (int i = 0; i < kHistBins; i++)
                        histogram[i] += t.histogram[i];
                }
            };
        } // namespace

        Status merge(const Frame *frames, int count, const Options &options, StripSink &sink,
                     const std::atomic<int> *cancel, std::atomic<int> *rows_done, Result *result)
        {
            if (!sane(frames, count, options))
                return Status::bad_argument;
            try
            {
                Shared s;
                s.opt = options;
                s.count = count;
                const int w = options.width, h = options.height;
                s.cw = cells(w);
                s.ch = cells(h);
                s.gw = (s.cw + kGhostCells - 1) / kGhostCells;
                s.gh = (s.ch + kGhostCells - 1) / kGhostCells;
                s.frames.resize(static_cast<size_t>(count));
                for (int i = 0; i < count; i++)
                {
                    Prepared &p = s.frames[static_cast<size_t>(i)];
                    p.frame = &frames[i];
                    if (!p.warp.init(frames[i]))
                        return Status::bad_argument;
                    p.valid = validity(frames[i], s.cw, s.ch, options.clip_grow_cells);
                    p.t = static_cast<float>(frames[i].exposure);
                    for (int c = 0; c < 3; c++)
                        p.to_sat[c] = 1 / frames[i].sat[c];
                    if (cancel && cancel->load(std::memory_order_relaxed))
                        return Status::cancelled;
                }

                // Order: reference, shorter frames from near to far, longer frames from near to
                // far. Equal exposures by index.
                std::vector<int> shorter, longer;
                const int ref = options.reference;
                for (int i = 0; i < count; i++)
                    if (i != ref)
                        (frames[i].exposure < 1 || (frames[i].exposure == 1 && i < ref) ? shorter : longer).push_back(i);
                auto by_exposure = [&](int a, int b) {
                    return frames[a].exposure != frames[b].exposure ? frames[a].exposure < frames[b].exposure : a < b;
                };
                std::sort(shorter.begin(), shorter.end(), [&](int a, int b) { return by_exposure(b, a); });
                std::sort(longer.begin(), longer.end(), by_exposure);
                s.order.push_back(ref);
                s.side.push_back(0);
                for (int i : shorter)
                {
                    s.order.push_back(i);
                    s.side.push_back(-1);
                }
                for (int i : longer)
                {
                    s.order.push_back(i);
                    s.side.push_back(1);
                }

                Result local;
                const int level = static_cast<int>(options.deghost);
                if (level > 0 && level <= 3 && count > 1)
                {
                    local.moved_share = find_ghosts(s, kGhostThreshold[level]);
                    if (local.moved_share > kMovedTooMuch)
                    {
                        local.deghost_dropped = true;
                        for (Prepared &p : s.frames)
                            p.moved.clear();
                    }
                    if (cancel && cancel->load(std::memory_order_relaxed))
                        return Status::cancelled;
                }

                s.cell_x0.resize(static_cast<size_t>(w));
                s.cell_fx.resize(static_cast<size_t>(w));
                s.ghost_x0.resize(static_cast<size_t>(w));
                s.ghost_fx.resize(static_cast<size_t>(w));
                for (int x = 0; x < w; x++)
                {
                    grid_position((x - (kCell - 1) / 2.0) / kCell, s.cw, s.cell_x0[static_cast<size_t>(x)],
                                  s.cell_fx[static_cast<size_t>(x)]);
                    grid_position((x + 0.5) / (kCell * kGhostCells) - 0.5, s.gw, s.ghost_x0[static_cast<size_t>(x)],
                                  s.ghost_fx[static_cast<size_t>(x)]);
                }

                Run run;
                run.shared = &s;
                run.sink = &sink;
                run.cancel = cancel;
                run.rows_done = rows_done;
                run.strips = (h + options.strip_rows - 1) / options.strip_rows;
                const int threads = std::min(options.threads, run.strips);
                // When a thread cannot be started, continue with those already running.
                std::vector<std::thread> pool;
                pool.reserve(static_cast<size_t>(threads));
                for (int i = 1; i < threads; i++)
                {
                    try
                    {
                        pool.emplace_back([&run] { run.work(); });
                    }
                    catch (const std::exception &)
                    {
                        break;
                    }
                }
                run.work();
                for (std::thread &t : pool)
                    t.join();
                const Status status = static_cast<Status>(run.status.load());
                if (status != Status::ok)
                    return status;
                std::memcpy(local.histogram, run.histogram, sizeof local.histogram);
                if (result)
                    *result = local;
                return Status::ok;
            }
            catch (const std::bad_alloc &)
            {
                return Status::out_of_memory;
            }
        }

        Ratio exposure_ratio(const Frame &a, const Frame &b, int width, int height)
        {
            Ratio out;
            if (width < 1 || height < 1 || !a.thumb || !b.thumb || !a.cell_max || !b.cell_max)
                return out;
            try
            {
                const int cw = cells(width), ch = cells(height);
                const std::vector<uint8_t> valid_a = validity(a, cw, ch, 1), valid_b = validity(b, cw, ch, 1);
                ThumbView va, vb;
                va.frame = &a;
                vb.frame = &b;
                if (!va.warp.init(a) || !vb.warp.init(b))
                    return out;
                va.valid = valid_a.data();
                vb.valid = valid_b.data();
                va.cw = vb.cw = cw;
                va.ch = vb.ch = ch;
                const size_t row = static_cast<size_t>(cw);
                std::vector<float> ra(row * 3), rb(row * 3);
                std::vector<uint8_t> oa(row), ob(row);
                // Find the median in a histogram of the log2 ratios (64 bins per stop, ±12 stops),
                // then use only samples within a quarter of a stop of it.
                constexpr int kPerStop = 64, kStops = 12, kBins = 2 * kStops * kPerStop;
                std::vector<uint64_t> histogram(static_cast<size_t>(kBins), 0);
                double center = 0, sum_a = 0, sum_b = 0;
                uint64_t total = 0, used = 0;
                for (int pass = 0; pass < 2; pass++)
                {
                    for (int cy = 0; cy < ch; cy++)
                    {
                        va.row(cy, 255, kRatioHigh, ra.data(), oa.data());
                        vb.row(cy, 255, kRatioHigh, rb.data(), ob.data());
                        for (size_t cx = 0; cx < row; cx++)
                        {
                            if (!oa[cx] || !ob[cx])
                                continue;
                            for (size_t c = 0; c < 3; c++)
                            {
                                const float x = ra[cx * 3 + c], y = rb[cx * 3 + c];
                                if (x < kRatioLow * a.sat[c] || y < kRatioLow * b.sat[c])
                                    continue;
                                const double stops = std::log2(static_cast<double>(y) / static_cast<double>(x));
                                if (pass == 0)
                                {
                                    const int bin = static_cast<int>(std::floor((stops + kStops) * kPerStop));
                                    if (bin >= 0 && bin < kBins)
                                    {
                                        histogram[static_cast<size_t>(bin)]++;
                                        total++;
                                    }
                                }
                                else if (std::fabs(stops - center) < 0.25)
                                {
                                    sum_a += x;
                                    sum_b += y;
                                    used++;
                                }
                            }
                        }
                    }
                    if (pass == 0)
                    {
                        if (total == 0)
                            return out;
                        uint64_t seen = 0;
                        for (int i = 0; i < kBins; i++)
                        {
                            seen += histogram[static_cast<size_t>(i)];
                            if (seen * 2 >= total)
                            {
                                center = (i + 0.5) / kPerStop - kStops;
                                break;
                            }
                        }
                    }
                }
                if (used == 0 || !(sum_a > 0))
                    return out;
                out.ratio = sum_b / sum_a;
                out.share = static_cast<double>(used) / (static_cast<double>(cw) * static_cast<double>(ch) * 3);
            }
            catch (const std::bad_alloc &)
            {
                return Ratio();
            }
            return out;
        }

        int pile_up(const uint32_t *histogram, int size, int nominal)
        {
            if (!histogram || size < 2 || nominal < 1)
                return -1;
            uint64_t total = 0;
            for (int i = 0; i < size; i++)
                total += histogram[i];
            if (total == 0)
                return -1;
            // Top: counted down from the highest value until 1/100000 of the samples is reached,
            // which skips single hot pixels.
            const uint64_t stray = std::max<uint64_t>(1, total / 100000);
            int top = size - 1;
            for (uint64_t seen = 0; top > 0; top--)
            {
                seen += histogram[top];
                if (seen >= stray)
                    break;
            }
            const int span = std::max(1, static_cast<int>(std::lround(0.005 * nominal)));
            if (top - 2 * span < 0)
                return -1;
            uint64_t upper = 0, lower = 0;
            for (int i = top - span + 1; i <= top; i++)
                upper += histogram[i];
            for (int i = top - 2 * span + 1; i <= top - span; i++)
                lower += histogram[i];
            if (upper * 10000 <= total || upper <= 2 * lower)
                return -1;
            // Lower end: the point in this range where the count from below exceeds 1% of its
            // samples.
            uint64_t seen = 0;
            for (int i = top - span + 1; i <= top; i++)
            {
                seen += histogram[i];
                if (seen * 100 > upper)
                    return i;
            }
            return top;
        }
    } // namespace merge
} // namespace lightkiln
