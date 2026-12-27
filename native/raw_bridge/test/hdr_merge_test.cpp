// Tests of the merge core with synthetic scenes, whose true values are known.
#include "check.h"
#include "hdr_merge.h"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <deque>
#include <functional>
#include <vector>

using namespace lightkiln::merge;

namespace
{
    // Pixel value at saturation, full well and read noise (in electrons).
    constexpr double kWhite = 60000, kFullWell = 50000, kReadNoise = 3;
    constexpr double kPi = 3.14159265358979323846;
    // In camera color, gray does not have three equal channels.
    const float kWb[3] = {1.9f, 1.0f, 1.45f};

    // Random numbers with the same sequence on every platform.
    struct Rng
    {
        uint64_t s;
        explicit Rng(uint64_t seed) : s(seed * 2685821657736338717ULL + 1442695040888963407ULL) {}
        uint64_t next()
        {
            s ^= s >> 12;
            s ^= s << 25;
            s ^= s >> 27;
            return s * 2685821657736338717ULL;
        }
        double uniform() { return static_cast<double>(next() >> 11) * (1.0 / 9007199254740992.0); }
        double normal() { return std::sqrt(-2 * std::log(1 - uniform())) * std::cos(2 * kPi * uniform()); }
        double poisson(double mean)
        {
            if (mean > 40)
                return std::max(0.0, std::round(mean + std::sqrt(mean) * normal()));
            const double limit = std::exp(-mean);
            double p = uniform();
            int k = 0;
            while (p > limit)
            {
                p *= uniform();
                k++;
            }
            return k;
        }
    };

    // Scene: linear brightness, where the full scale of the reference is 1.
    using Scene = std::function<void(double x, double y, double *rgb)>;

    struct Matrix
    {
        double m[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1};
        bool identity = true;
        void apply(double x, double y, double &ox, double &oy) const
        {
            const double w = m[6] * x + m[7] * y + m[8];
            ox = (m[0] * x + m[1] * y + m[2]) / w;
            oy = (m[3] * x + m[4] * y + m[5]) / w;
        }
    };
    Matrix shift(double dx, double dy)
    {
        Matrix r;
        r.m[2] = dx;
        r.m[5] = dy;
        r.identity = false;
        return r;
    }
    Matrix rotation(double degrees, double cx, double cy)
    {
        const double a = degrees * kPi / 180, c = std::cos(a), s = std::sin(a);
        Matrix r;
        r.m[0] = c;
        r.m[1] = -s;
        r.m[2] = cx - c * cx + s * cy;
        r.m[3] = s;
        r.m[4] = c;
        r.m[5] = cy - s * cx - c * cy;
        r.identity = false;
        return r;
    }

    struct Memory : PixelSource
    {
        const std::vector<uint16_t> *px = nullptr;
        int w = 0, h = 0;
        // Number of reads and of reads out of bounds. Not asserted here, because several threads
        // call it.
        std::atomic<int> reads{0}, outside{0};
        // Read from which on it fails (−1: never).
        int fail_from = -1;
        bool read(int x, int y, int rw, int rh, uint16_t *dst) override
        {
            if (!(x >= 0 && y >= 0 && rw > 0 && rh > 0 && x + rw <= w && y + rh <= h))
            {
                outside++;
                return false;
            }
            if (fail_from >= 0 && reads.fetch_add(1) >= fail_from)
                return false;
            for (int j = 0; j < rh; j++)
                std::memcpy(dst + static_cast<size_t>(j) * static_cast<size_t>(rw) * 3,
                            px->data() + (static_cast<size_t>(y + j) * static_cast<size_t>(w) + static_cast<size_t>(x)) * 3,
                            static_cast<size_t>(rw) * 3 * sizeof(uint16_t));
            return true;
        }
    };

    // A frame: pixels and both small images.
    struct Shot
    {
        std::vector<uint16_t> px, thumb, peak;
        Memory source;
        double t = 1;
        Matrix matrix;
        float sat[3] = {1, 1, 1};
    };

    struct Stack
    {
        int w = 0, h = 0, reference = 0;
        std::deque<Shot> shots;

        // Takes a photo whose point p shows matrix · p of the scene. told is the exposure given to
        // the merge, by default the real one.
        Shot &add(const Scene &scene, double t, const Matrix &matrix = Matrix(), Rng *noise = nullptr,
                  const float *sat = nullptr, double told = 0)
        {
            shots.emplace_back();
            Shot &s = shots.back();
            s.t = told > 0 ? told : t;
            s.matrix = matrix;
            if (sat)
                std::copy(sat, sat + 3, s.sat);
            const size_t n = static_cast<size_t>(w) * static_cast<size_t>(h);
            s.px.resize(n * 3);
            for (int y = 0; y < h; y++)
                for (int x = 0; x < w; x++)
                {
                    double sx = x, sy = y, rgb[3];
                    if (!matrix.identity)
                        matrix.apply(x, y, sx, sy);
                    scene(sx, sy, rgb);
                    uint16_t *o = s.px.data() + (static_cast<size_t>(y) * static_cast<size_t>(w) + static_cast<size_t>(x)) * 3;
                    for (int c = 0; c < 3; c++)
                    {
                        double electrons = rgb[c] * t * kFullWell;
                        if (noise)
                            electrons = noise->poisson(electrons) + kReadNoise * noise->normal();
                        const double v = std::round(electrons / kFullWell * kWhite);
                        o[c] = static_cast<uint16_t>(std::min(std::max(v, 0.0), std::floor(s.sat[c] * kWhite)));
                    }
                }
            const int cw = cells(w), ch = cells(h);
            s.thumb.resize(static_cast<size_t>(cw) * static_cast<size_t>(ch) * 3);
            s.peak.resize(s.thumb.size());
            for (int cy = 0; cy < ch; cy++)
                for (int cx = 0; cx < cw; cx++)
                    for (int c = 0; c < 3; c++)
                    {
                        uint32_t sum = 0, count = 0;
                        uint16_t top = 0;
                        for (int y = cy * kCell; y < std::min(h, (cy + 1) * kCell); y++)
                            for (int x = cx * kCell; x < std::min(w, (cx + 1) * kCell); x++)
                            {
                                const uint16_t v = s.px[(static_cast<size_t>(y) * static_cast<size_t>(w) + static_cast<size_t>(x)) * 3 +
                                                        static_cast<size_t>(c)];
                                sum += v;
                                count++;
                                top = std::max(top, v);
                            }
                        const size_t at = (static_cast<size_t>(cy) * static_cast<size_t>(cw) + static_cast<size_t>(cx)) * 3 +
                                          static_cast<size_t>(c);
                        s.thumb[at] = static_cast<uint16_t>((sum + count / 2) / count);
                        s.peak[at] = top;
                    }
            s.source.px = &s.px;
            s.source.w = w;
            s.source.h = h;
            return s;
        }

        std::vector<Frame> frames()
        {
            std::vector<Frame> out;
            for (Shot &s : shots)
            {
                Frame f;
                f.pixels = &s.source;
                f.exposure = s.t;
                f.full_well = kFullWell;
                f.identity = s.matrix.identity;
                std::copy(s.matrix.m, s.matrix.m + 9, f.matrix);
                for (int c = 0; c < 3; c++)
                {
                    f.scale[c] = f.cell_scale[c] = static_cast<float>(1 / kWhite);
                    f.sat[c] = s.sat[c];
                }
                f.thumb = s.thumb.data();
                f.cell_max = s.peak.data();
                out.push_back(f);
            }
            return out;
        }
    };

    // Collects the result and checks the order and that every strip is given back.
    struct Collect : StripSink
    {
        int w = 0;
        std::vector<float> rgb;
        int next_row = 0, commits = 0;
        std::atomic<int> live{0};
        bool ordered = true;
        // Number of strips after which it requests cancellation or starts to fail (−1: never).
        int cancel_after = -1, fail_after = -1;
        std::atomic<int> *cancel = nullptr;

        void *encode(int y0, int y1, const float *data) override
        {
            live++;
            return new std::vector<float>(data, data + static_cast<size_t>(y1 - y0) * static_cast<size_t>(w) * 3);
        }
        bool commit(int y0, int y1, void *encoded) override
        {
            std::vector<float> *strip = static_cast<std::vector<float> *>(encoded);
            ordered = ordered && y0 == next_row && strip->size() == static_cast<size_t>(y1 - y0) * static_cast<size_t>(w) * 3;
            next_row = y1;
            std::copy(strip->begin(), strip->end(), rgb.begin() + static_cast<std::ptrdiff_t>(y0) * w * 3);
            delete strip;
            live--;
            commits++;
            if (commits == cancel_after)
                cancel->store(1);
            return fail_after < 0 || commits <= fail_after;
        }
        void discard(void *encoded) override
        {
            delete static_cast<std::vector<float> *>(encoded);
            live--;
        }
    };

    struct Output
    {
        Status status = Status::ok;
        std::vector<float> rgb;
        Result result;
        int rows_done = 0;
    };

    Options options_for(const Stack &stack, Deghost deghost = Deghost::off)
    {
        Options o;
        o.width = stack.w;
        o.height = stack.h;
        o.reference = stack.reference;
        o.deghost = deghost;
        std::copy(kWb, kWb + 3, o.wb);
        o.read_noise = kReadNoise;
        o.threads = 2;
        return o;
    }

    Output run(Stack &stack, const Options &options)
    {
        Output out;
        Collect sink;
        sink.w = stack.w;
        sink.rgb.assign(static_cast<size_t>(stack.w) * static_cast<size_t>(stack.h) * 3, -1.0f);
        std::vector<Frame> frames = stack.frames();
        std::atomic<int> rows{0};
        out.status = merge(frames.data(), static_cast<int>(frames.size()), options, sink, nullptr, &rows, &out.result);
        CHECK(sink.live.load() == 0);
        CHECK(sink.ordered);
        for (const Shot &s : stack.shots)
            CHECK_OP(s.source.outside.load(), ==, 0);
        if (out.status == Status::ok)
        {
            CHECK_OP(sink.next_row, ==, stack.h);
            CHECK_OP(rows.load(), ==, stack.h);
            // No NaN, infinity or negative value.
            size_t bad = 0;
            for (float v : sink.rgb)
                bad += !(v >= 0 && std::isfinite(v));
            CHECK_OP(bad, ==, 0);
        }
        out.rows_done = rows.load();
        out.rgb = std::move(sink.rgb);
        return out;
    }

    const float kTint[3] = {0.55f, 1.0f, 0.75f};

    // Diagonal logarithmic gradient from low to high.
    Scene gradient(int w, int h, double low, double high, double degrees)
    {
        const double a = degrees * kPi / 180, dx = std::cos(a), dy = std::sin(a);
        const double length = std::fabs(dx) * (w - 1) + std::fabs(dy) * (h - 1);
        const double stops = std::log2(high / low);
        return [=](double x, double y, double *rgb) {
            const double u = std::min(std::max((x * dx + y * dy) / length, 0.0), 1.0);
            const double level = low * std::exp2(stops * u);
            for (int c = 0; c < 3; c++)
                rgb[c] = level * kTint[c];
        };
    }

    inline double ripple(double x, double y)
    {
        return std::sin(2 * kPi * x / 4.7 + 0.3) * std::sin(2 * kPi * y / 5.3 + 1.1);
    }

    // Gradient with fine texture.
    Scene texture(int w, int h, double low, double high)
    {
        const Scene base = gradient(w, h, low / 1.45, high / 1.45, 20);
        return [=](double x, double y, double *rgb) {
            base(x, y, rgb);
            const double k = 1 + 0.45 * ripple(x, y);
            for (int c = 0; c < 3; c++)
                rgb[c] *= k;
        };
    }

    // A sun: a disc that is clipped in every frame, with a fading glow around it.
    constexpr double kSunRadius = 36;
    Scene sun(int w, int h, double sky)
    {
        const double cx = w * 0.55, cy = h * 0.45;
        return [=](double x, double y, double *rgb) {
            const double r = std::hypot(x - cx, y - cy) - kSunRadius;
            const double disc = 0.5 * (1 - std::tanh(r / 1.2));
            const double glow = sky * (1 + 24 * std::exp(-std::max(r, 0.0) / 22));
            const double tint[3] = {0.8, 1.0, 1.25};
            for (int c = 0; c < 3; c++)
                rgb[c] = glow * tint[c] / kWb[c] * (1 - disc) + 400 * disc;
        };
    }

    // A row of flat patches.
    constexpr int kPatch = 192;
    Scene patches(const std::vector<double> &levels)
    {
        return [=](double x, double, double *rgb) {
            const size_t i = std::min(static_cast<size_t>(std::max(x, 0.0) / kPatch), levels.size() - 1);
            for (int c = 0; c < 3; c++)
                rgb[c] = levels[i] * kTint[c];
        };
    }

    std::vector<double> bracket(int frames, double step)
    {
        std::vector<double> t;
        for (int i = 0; i < frames; i++)
            t.push_back(std::pow(step, i - frames / 2));
        return t;
    }

    // Largest value within radius around every pixel.
    std::vector<float> grow_max(const std::vector<float> &in, int w, int h, int radius)
    {
        std::vector<float> rows(in.size()), out(in.size());
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++)
            {
                float m = 0;
                for (int k = std::max(0, x - radius); k <= std::min(w - 1, x + radius); k++)
                    m = std::max(m, in[static_cast<size_t>(y) * static_cast<size_t>(w) + static_cast<size_t>(k)]);
                rows[static_cast<size_t>(y) * static_cast<size_t>(w) + static_cast<size_t>(x)] = m;
            }
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++)
            {
                float m = 0;
                for (int k = std::max(0, y - radius); k <= std::min(h - 1, y + radius); k++)
                    m = std::max(m, rows[static_cast<size_t>(k) * static_cast<size_t>(w) + static_cast<size_t>(x)]);
                out[static_cast<size_t>(y) * static_cast<size_t>(w) + static_cast<size_t>(x)] = m;
            }
        return out;
    }

    // Share of the saturation level at every pixel of a frame (largest of the three channels).
    std::vector<float> fullness(const Shot &s)
    {
        std::vector<float> out(s.px.size() / 3);
        for (size_t i = 0; i < out.size(); i++)
        {
            float m = 0;
            for (size_t c = 0; c < 3; c++)
                m = std::max(m, static_cast<float>(s.px[i * 3 + c] / kWhite) / s.sat[c]);
            out[i] = m;
        }
        return out;
    }

    // Farthest reach in pixels of a clipped cell with its margin and feather.
    constexpr int kReach = 4 * (2 + 6 + 2);

    // Without noise the difference to the true value is at most 1/1000 plus the rounding to 16
    // bits. Returns how many pixels were checked.
    size_t check_truth(Stack &stack, const Scene &scene, const Output &out)
    {
        const int w = stack.w, h = stack.h;
        const size_t n = static_cast<size_t>(w) * static_cast<size_t>(h);
        // For every pixel: sum of the exposures of frames that certainly have full weight, and
        // number of frames that may have weight.
        std::vector<double> sure(n, 0.0);
        std::vector<int> possible(n, 0);
        for (const Shot &s : stack.shots)
        {
            const std::vector<float> own = fullness(s), around = grow_max(own, w, h, kReach);
            for (size_t i = 0; i < n; i++)
            {
                if (around[i] < 0.9f)
                    sure[i] += s.t;
                if (own[i] < 1)
                    possible[i]++;
            }
        }
        size_t checked = 0, bad = 0;
        double worst = 0;
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++)
            {
                const size_t i = static_cast<size_t>(y) * static_cast<size_t>(w) + static_cast<size_t>(x);
                if (sure[i] <= 0)
                    continue;
                double rgb[3];
                scene(x, y, rgb);
                checked++;
                for (size_t c = 0; c < 3; c++)
                {
                    const double rounding = 0.5 / kWhite * possible[i] / sure[i];
                    const double error = std::fabs(out.rgb[i * 3 + c] - rgb[c]);
                    worst = std::max(worst, (error - rounding) / rgb[c]);
                    bad += error > 1e-3 * rgb[c] + rounding;
                }
            }
        CHECK_OP(bad, ==, 0);
        std::printf("   checked %zu of %zu pixels, worst error beyond rounding %.5f %%\n", checked, n, 100 * std::max(worst, 0.0));
        return checked;
    }

    void test_truth()
    {
        for (int count : {3, 5})
        {
            const std::vector<double> t = bracket(count, 4);
            const double top = 0.85 / t.front();
            struct Case
            {
                const char *name;
                int w, h;
                Scene scene;
                double covered;
            };
            const int w = 768, h = 320;
            const Case cases[] = {
                {"gradient", w, h, gradient(w, h, 1.0 / 4096, top / 1.0, 0), 1.0},
                {"gradient, slanted", w, h, gradient(w, h, 1.0 / 4096, top, 35), 1.0},
                {"texture", w, h, texture(w, h, 1.0 / 2048, top), 1.0},
                {"sun", 512, 384, sun(512, 384, 0.02), 0.8},
            };
            for (const Case &c : cases)
            {
                std::printf("== truth, %d frames, %s\n", count, c.name);
                Stack stack;
                stack.w = c.w;
                stack.h = c.h;
                stack.reference = count / 2;
                for (double e : t)
                    stack.add(c.scene, e);
                const Output out = run(stack, options_for(stack, Deghost::medium));
                CHECK(out.status == Status::ok);
                CHECK_OP(out.result.moved_share, ==, 0);
                const size_t checked = check_truth(stack, c.scene, out);
                CHECK_OP(static_cast<double>(checked), >=, c.covered * c.w * c.h);
            }
        }
    }

    // Flat patches with noise: no overall bias, and less noise in the shadows than the reference,
    // by the computed factor.
    void test_noise()
    {
        for (int count : {3, 5})
        {
            std::printf("== noise, %d frames\n", count);
            const std::vector<double> t = bracket(count, 4);
            std::vector<double> levels;
            for (double level = 1.0 / 2048; level < 0.8 / t.front(); level *= 4)
                levels.push_back(level * 1.3);
            Stack stack;
            stack.w = kPatch * static_cast<int>(levels.size());
            stack.h = kPatch;
            stack.reference = count / 2;
            const Scene scene = patches(levels);
            Rng rng(7);
            for (double e : t)
                stack.add(scene, e, Matrix(), &rng);
            const Output out = run(stack, options_for(stack));
            CHECK(out.status == Status::ok);
            const Shot &ref = stack.shots[static_cast<size_t>(stack.reference)];
            const int inset = 48, side = kPatch - 2 * inset;
            const double n = static_cast<double>(side) * side;
            for (size_t p = 0; p < levels.size(); p++)
                for (size_t c = 0; c < 3; c++)
                {
                    const double truth = levels[p] * kTint[c];
                    double sum = 0, sum2 = 0, ref_sum = 0, ref_sum2 = 0;
                    for (int y = inset; y < inset + side; y++)
                        for (int x = static_cast<int>(p) * kPatch + inset; x < static_cast<int>(p) * kPatch + inset + side; x++)
                        {
                            const size_t i = (static_cast<size_t>(y) * static_cast<size_t>(stack.w) + static_cast<size_t>(x)) * 3 + c;
                            const double v = out.rgb[i], r = ref.px[i] / kWhite;
                            sum += v;
                            sum2 += v * v;
                            ref_sum += r;
                            ref_sum2 += r * r;
                        }
                    const double mean = sum / n, sigma = std::sqrt(std::max(sum2 / n - mean * mean, 0.0));
                    const double ref_mean = ref_sum / n, ref_sigma = std::sqrt(std::max(ref_sum2 / n - ref_mean * ref_mean, 0.0));
                    // Average: within the statistical limit (4 standard errors) plus 1/1000.
                    CHECK_OP(std::fabs(mean - truth), <=, 4 * sigma / std::sqrt(n) + 1e-3 * truth);
                    // Dark patches where every frame has full weight: variance = Σ(tᵢ·L·F + r²) /
                    // F² / (Σtᵢ)².
                    const double brightest = levels[p] * t.back();
                    if (brightest < 0.8)
                    {
                        double variance = 0, total = 0;
                        for (double e : t)
                        {
                            variance += e * truth * kFullWell + kReadNoise * kReadNoise;
                            total += e;
                        }
                        const double expected = std::sqrt(variance) / kFullWell / total;
                        const double alone = std::sqrt(truth * kFullWell + kReadNoise * kReadNoise) / kFullWell;
                        const double factor = ref_sigma / sigma, computed = alone / expected;
                        CHECK_OP(std::fabs(factor / computed - 1), <=, 0.1);
                        CHECK_OP(factor, >, 1.5);
                        if (c == 1)
                            std::printf("   level %.5f: noise %.2f times lower than the reference (computed %.2f)\n", levels[p], factor,
                                        computed);
                    }
                }
        }
    }

    // No color shift at clipped edges. Areas clipped in every frame are white and continue
    // smoothly.
    void test_clip_edges()
    {
        SECTION("clip edges");
        // The three channels saturate at different levels.
        const float sat[3] = {0.8f, 1.0f, 0.9f};
        const int w = 1024, h = 96;
        const std::vector<double> t = bracket(3, 4);
        const Scene scene = gradient(w, h, 1.0 / 64, 16, 0);
        Stack stack;
        stack.w = w;
        stack.h = h;
        stack.reference = 1;
        for (double e : t)
            stack.add(scene, e, Matrix(), nullptr, sat);
        const Output out = run(stack, options_for(stack));
        CHECK(out.status == Status::ok);
        const std::vector<float> shortest = fullness(stack.shots[0]);
        size_t tinted = 0, colored = 0, not_white = 0, whites = 0, drops = 0;
        double worst = 0;
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++)
            {
                const size_t i = static_cast<size_t>(y) * static_cast<size_t>(w) + static_cast<size_t>(x);
                const float *o = out.rgb.data() + i * 3;
                double rgb[3];
                scene(x, y, rgb);
                if (shortest[i] < 0.9f)
                {
                    // The shortest frame is below saturation: the color ratios match the true ones.
                    colored++;
                    for (int c = 0; c < 3; c += 2)
                    {
                        const double ratio = (o[c] / o[1]) / (rgb[c] / rgb[1]);
                        worst = std::max(worst, std::fabs(ratio - 1));
                        tinted += std::fabs(ratio - 1) > 1e-3;
                    }
                }
                const uint16_t *p = stack.shots[0].px.data() + i * 3;
                if (p[0] >= std::floor(sat[0] * kWhite) && p[1] >= std::floor(sat[1] * kWhite) && p[2] >= std::floor(sat[2] * kWhite))
                {
                    // All channels are at the top: white after white balance.
                    whites++;
                    const float a = o[0] * kWb[0], b = o[1] * kWb[1], c = o[2] * kWb[2];
                    not_white += std::fabs(a / b - 1) > 1e-4f || std::fabs(c / b - 1) > 1e-4f;
                }
                // Along the gradient, the brightest channel after white balance never decreases.
                if (x > 0)
                {
                    const float *l = o - 3;
                    const float now = std::max(std::max(o[0] * kWb[0], o[1] * kWb[1]), o[2] * kWb[2]);
                    const float before = std::max(std::max(l[0] * kWb[0], l[1] * kWb[1]), l[2] * kWb[2]);
                    drops += now < before * 0.999f;
                }
            }
        CHECK_OP(tinted, ==, 0);
        CHECK_OP(not_white, ==, 0);
        CHECK_OP(drops, ==, 0);
        CHECK_OP(colored, >, static_cast<size_t>(w) * static_cast<size_t>(h) / 2);
        CHECK_OP(whites, >, static_cast<size_t>(w) * static_cast<size_t>(h) / 20);
        std::printf("   worst colour ratio error %.5f %%\n", 100 * worst);
    }

    // With the exposure ratio wrong by 2% there is no step in a gradient: result ÷ true value
    // changes slowly between neighbors.
    void test_ratio_error()
    {
        struct Case
        {
            const char *name;
            int w, h;
            Scene scene;
        };
        const Case cases[] = {
            {"gradient", 768, 256, gradient(768, 256, 1.0 / 1024, 3.3, 0)},
            {"gradient, slanted", 768, 256, gradient(768, 256, 1.0 / 1024, 3.3, 35)},
            {"sun", 512, 384, sun(512, 384, 0.02)},
        };
        for (const Case &c : cases)
        {
            std::printf("== exposure ratio off by 2 %%, %s\n", c.name);
            Stack stack;
            stack.w = c.w;
            stack.h = c.h;
            stack.reference = 1;
            stack.add(c.scene, 0.25 / 1.02, Matrix(), nullptr, nullptr, 0.25);
            stack.add(c.scene, 1);
            stack.add(c.scene, 4 * 1.02, Matrix(), nullptr, nullptr, 4);
            const Output out = run(stack, options_for(stack));
            CHECK(out.status == Status::ok);
            const std::vector<float> shortest = grow_max(fullness(stack.shots[0]), c.w, c.h, 2);
            std::vector<float> ratio(static_cast<size_t>(c.w) * static_cast<size_t>(c.h), 0.0f);
            for (int y = 0; y < c.h; y++)
                for (int x = 0; x < c.w; x++)
                {
                    const size_t i = static_cast<size_t>(y) * static_cast<size_t>(c.w) + static_cast<size_t>(x);
                    double rgb[3];
                    c.scene(x, y, rgb);
                    // Look only at pixels bright enough, since rounding errors are larger than the
                    // effect in the shadows, and not where the shortest frame is clipped.
                    if (rgb[1] > 0.02 && shortest[i] < 0.9f)
                        ratio[i] = static_cast<float>(out.rgb[i * 3 + 1] / rgb[1]);
                }
            double steepest = 0, farthest = 0;
            size_t pairs = 0;
            for (int y = 0; y + 1 < c.h; y++)
                for (int x = 0; x + 1 < c.w; x++)
                {
                    const size_t i = static_cast<size_t>(y) * static_cast<size_t>(c.w) + static_cast<size_t>(x);
                    const float a = ratio[i], right = ratio[i + 1], below = ratio[i + static_cast<size_t>(c.w)];
                    if (a == 0 || right == 0 || below == 0)
                        continue;
                    pairs++;
                    farthest = std::max(farthest, std::fabs(static_cast<double>(a) - 1));
                    steepest = std::max(steepest, std::fabs(static_cast<double>(right - a)));
                    steepest = std::max(steepest, std::fabs(static_cast<double>(below - a)));
                }
            std::printf("   %zu pairs, farthest from the truth %.3f %%, steepest change %.4f %% per pixel\n", pairs, 100 * farthest,
                        100 * steepest);
            CHECK_OP(pairs, >, static_cast<size_t>(c.w) * static_cast<size_t>(c.h) / 4);
            CHECK_OP(farthest, <=, 0.021);
            // An abrupt change would be a step of 1.5%.
            CHECK_OP(steepest, <=, 0.003);
        }
    }

    // Frames shifted by 0.3 and 0.5 pixels and rotated by 1°: highlights (only the shortest frame)
    // and shadows (mostly the longest) are equally sharp.
    void test_shifted_sharpness()
    {
        const int w = 640, h = 320;
        // The left half is dark and the right one bright, both with fine texture.
        const Scene scene = [=](double x, double y, double *rgb) {
            const double level = x < w / 2 ? 0.04 : 2.2;
            for (int c = 0; c < 3; c++)
                rgb[c] = level * kTint[c] * (1 + 0.4 * ripple(x, y));
        };
        struct Case
        {
            const char *name;
            Matrix a, b;
        };
        const Case cases[] = {
            {"0.3 px", shift(0.3, 0.3), shift(-0.3, 0.3)},
            {"0.5 px", shift(0.5, 0.5), shift(-0.5, 0.5)},
            {"1 degree", rotation(1, w / 2.0, h / 2.0), rotation(-1, w / 2.0, h / 2.0)},
        };
        for (const Case &c : cases)
        {
            std::printf("== shifted frames, %s\n", c.name);
            Stack stack;
            stack.w = w;
            stack.h = h;
            stack.reference = 1;
            stack.add(scene, 0.25, c.a);
            stack.add(scene, 1);
            stack.add(scene, 4, c.b);
            const Output out = run(stack, options_for(stack, Deghost::medium));
            CHECK(out.status == Status::ok);
            CHECK_OP(out.result.moved_share, <, 0.01);
            // How much of the texture is left: (result ÷ base − 1) projected onto the texture.
            double kept[2];
            for (int side = 0; side < 2; side++)
            {
                const int x0 = side == 0 ? 64 : w / 2 + 64, x1 = side == 0 ? w / 2 - 64 : w - 64;
                double dot = 0, norm = 0;
                for (int y = 48; y < h - 48; y++)
                    for (int x = x0; x < x1; x++)
                    {
                        const size_t i = (static_cast<size_t>(y) * static_cast<size_t>(w) + static_cast<size_t>(x)) * 3 + 1;
                        const double level = (side == 0 ? 0.04 : 2.2) * kTint[1], r = ripple(x, y);
                        dot += (out.rgb[i] / level - 1) * r;
                        norm += 0.4 * r * r;
                    }
                kept[side] = dot / norm;
            }
            std::printf("   texture kept: shadows %.3f, highlights %.3f\n", kept[0], kept[1]);
            CHECK_OP(kept[0], >, 0.8);
            CHECK_OP(kept[1], >, 0.8);
            CHECK_OP(std::fabs(kept[0] - kept[1]), <, 0.05);
        }
    }

    // No dark ring around the sun: going outwards from its edge, no ring is darker than the true
    // value one pixel further out.
    void test_sun_ring()
    {
        const int w = 512, h = 384;
        const Scene scene = sun(w, h, 0.02);
        const double cx = w * 0.55, cy = h * 0.45;
        struct Case
        {
            const char *name;
            Matrix a, b;
        };
        const Case cases[] = {
            {"aligned", Matrix(), Matrix()},
            {"0.3 px", shift(0.3, 0.3), shift(-0.3, 0.3)},
            {"0.5 px", shift(0.5, 0.5), shift(-0.5, 0.5)},
            {"1 degree", rotation(1, w / 2.0, h / 2.0), rotation(-1, w / 2.0, h / 2.0)},
        };
        for (const Case &c : cases)
        {
            std::printf("== sun edge, %s\n", c.name);
            Stack stack;
            stack.w = w;
            stack.h = h;
            stack.reference = 1;
            Rng rng(11);
            stack.add(scene, 0.25, c.a, &rng);
            stack.add(scene, 1, Matrix(), &rng);
            stack.add(scene, 4, c.b, &rng);
            const Output out = run(stack, options_for(stack, Deghost::medium));
            CHECK(out.status == Status::ok);
            // Ring k is first + k pixels from the edge of the sun. Closer in, the shortest frame is
            // clipped too.
            const int rings = 90, first = 3;
            std::vector<double> got(rings, 0.0), truth(rings, 0.0), count(rings, 0.0);
            for (int y = 0; y < h; y++)
                for (int x = 0; x < w; x++)
                {
                    const double r = std::hypot(x - cx, y - cy) - kSunRadius - first;
                    if (r < 0 || r >= rings)
                        continue;
                    double rgb[3];
                    scene(x, y, rgb);
                    const size_t i = (static_cast<size_t>(y) * static_cast<size_t>(w) + static_cast<size_t>(x)) * 3;
                    const size_t k = static_cast<size_t>(r);
                    for (size_t ch = 0; ch < 3; ch++)
                    {
                        got[k] += out.rgb[i + ch] * kWb[ch];
                        truth[k] += rgb[ch] * kWb[ch];
                    }
                    count[k]++;
                }
            size_t dark = 0, bright = 0, off = 0;
            for (size_t k = 1; k + 1 < static_cast<size_t>(rings); k++)
            {
                const double mean = got[k] / count[k];
                dark += mean < 0.99 * truth[k + 1] / count[k + 1];
                bright += mean > 1.01 * truth[k - 1] / count[k - 1];
                // Away from the steep edge it is the true value.
                off += k >= 5 && std::fabs(mean / (truth[k] / count[k]) - 1) > 0.005;
            }
            CHECK_OP(dark, ==, 0);
            CHECK_OP(bright, ==, 0);
            CHECK_OP(off, ==, 0);
        }
    }

    // Ghost removal: still areas are not detected, and moved areas contain only the reference.
    void test_deghost()
    {
        const int w = 640, h = 384;
        const Scene still = texture(w, h, 1.0 / 256, 3.0);
        for (Deghost level : {Deghost::low, Deghost::medium, Deghost::high})
        {
            std::printf("== deghost level %d, nothing moved\n", static_cast<int>(level));
            for (int count : {3, 5})
            {
                Stack stack;
                stack.w = w;
                stack.h = h;
                stack.reference = count / 2;
                Rng rng(static_cast<uint64_t>(23 + count));
                for (double e : bracket(count, count == 3 ? 4 : 2))
                    stack.add(still, e, Matrix(), &rng);
                const Output out = run(stack, options_for(stack, level));
                CHECK(out.status == Status::ok);
                CHECK(!out.result.deghost_dropped);
                CHECK_OP(out.result.moved_share, <, 0.01);
                std::printf("   %d frames: %.3f %% judged as moved\n", count, 100 * out.result.moved_share);
            }
        }

        // A bright patch at a different position in every frame.
        const int size = 56;
        const int where[3][2] = {{90, 60}, {300, 200}, {470, 110}};
        auto with_object = [&](int k) {
            return Scene([=](double x, double y, double *rgb) {
                still(x, y, rgb);
                if (x >= where[k][0] && x < where[k][0] + size && y >= where[k][1] && y < where[k][1] + size)
                    for (int c = 0; c < 3; c++)
                        rgb[c] = rgb[c] * 2.5 + 0.01;
            });
        };
        for (bool noisy : {false, true})
            for (Deghost level : {Deghost::low, Deghost::medium, Deghost::high})
            {
                std::printf("== deghost level %d, a moving block%s\n", static_cast<int>(level), noisy ? ", with noise" : "");
                Stack stack;
                stack.w = w;
                stack.h = h;
                stack.reference = 1;
                Rng rng(31);
                const double t[3] = {0.25, 1, 4};
                for (int k = 0; k < 3; k++)
                    stack.add(with_object(k), t[k], Matrix(), noisy ? &rng : nullptr);
                const Output out = run(stack, options_for(stack, level));
                CHECK(out.status == Status::ok);
                CHECK(!out.result.deghost_dropped);
                CHECK_OP(out.result.moved_share, >, 0);
                CHECK_OP(out.result.moved_share, <, 0.2);
                // At all three positions, where the reference has usable pixels, the result is what
                // the reference shows. Other frames may contribute where they show the same.
                const Scene seen = with_object(1);
                const Shot &ref = stack.shots[1];
                const std::vector<float> around = grow_max(fullness(ref), w, h, kReach);
                size_t checked = 0, other = 0;
                double sum = 0;
                for (int k = 0; k < 3; k++)
                    for (int y = where[k][1]; y < where[k][1] + size; y++)
                        for (int x = where[k][0]; x < where[k][0] + size; x++)
                        {
                            const size_t i = static_cast<size_t>(y) * static_cast<size_t>(w) + static_cast<size_t>(x);
                            if (around[i] >= 0.9f)
                                continue;
                            checked++;
                            double rgb[3];
                            seen(x, y, rgb);
                            for (size_t c = 0; c < 3; c++)
                            {
                                // Without noise 1/1000 plus rounding, with noise within 6 standard
                                // deviations of the reference.
                                const double sigma = std::sqrt(rgb[c] * kFullWell + kReadNoise * kReadNoise) / kFullWell;
                                const double allowed = noisy ? 6 * sigma : 1e-3 * rgb[c] + 1 / kWhite;
                                other += std::fabs(out.rgb[i * 3 + c] - rgb[c]) > allowed;
                                sum += out.rgb[i * 3 + c] / rgb[c];
                            }
                        }
                CHECK_OP(other, ==, 0);
                CHECK_OP(checked, >, static_cast<size_t>(size) * static_cast<size_t>(size) * 2);
                // The patch is 2.5 times as bright in the other frames, so a small leak already
                // shifts the average.
                CHECK_OP(std::fabs(sum / (3.0 * static_cast<double>(checked)) - 1), <, 0.002);
            }

        // Small and faint: 12 × 12 pixels, 1.5 times as bright. Placed at the edge of a ghost
        // block, across four blocks, and anywhere. Only the reference remains in all three.
        const Scene dim = texture(w, h, 1.0 / 64, 0.5);
        const int spots[3][3][2] = {
            {{96, 64}, {304, 200}, {472, 112}}, {{98, 66}, {306, 202}, {474, 114}}, {{93, 61}, {301, 203}, {471, 113}}};
        for (int placing = 0; placing < 3; placing++)
            for (Deghost level : {Deghost::medium, Deghost::high})
            {
                std::printf("== deghost level %d, a small faint block, placing %d\n", static_cast<int>(level), placing);
                const int small = 12;
                auto with_small = [&](int k) {
                    const int left = spots[placing][k][0], top = spots[placing][k][1];
                    return Scene([=](double x, double y, double *rgb) {
                        dim(x, y, rgb);
                        if (x >= left && x < left + small && y >= top && y < top + small)
                            for (int c = 0; c < 3; c++)
                                rgb[c] *= 1.5;
                    });
                };
                Stack stack;
                stack.w = w;
                stack.h = h;
                stack.reference = 1;
                Rng rng(31);
                const double t[3] = {0.25, 1, 4};
                for (int k = 0; k < 3; k++)
                    stack.add(with_small(k), t[k], Matrix(), &rng);
                const Output out = run(stack, options_for(stack, level));
                CHECK(out.status == Status::ok);
                const Scene seen = with_small(1);
                for (int k = 0; k < 3; k++)
                {
                    double sum = 0;
                    for (int y = spots[placing][k][1]; y < spots[placing][k][1] + small; y++)
                        for (int x = spots[placing][k][0]; x < spots[placing][k][0] + small; x++)
                        {
                            double rgb[3];
                            seen(x, y, rgb);
                            const size_t i = (static_cast<size_t>(y) * static_cast<size_t>(w) + static_cast<size_t>(x)) * 3;
                            for (size_t c = 0; c < 3; c++)
                                sum += out.rgb[i + c] / rgb[c];
                        }
                    CHECK_OP(std::fabs(sum / (3.0 * small * small) - 1), <, 0.01);
                }
            }

        // Nothing matches (no alignment): the detection is ignored.
        {
            SECTION("deghost, everything differs");
            Stack stack;
            stack.w = w;
            stack.h = h;
            stack.reference = 1;
            const Scene other = texture(w, h, 3.0, 1.0 / 256);
            stack.add(other, 0.25);
            stack.add(still, 1);
            stack.add(other, 4);
            const Output out = run(stack, options_for(stack, Deghost::medium));
            CHECK(out.status == Status::ok);
            CHECK(out.result.deghost_dropped);
            CHECK_OP(out.result.moved_share, >, 0.5);
        }
    }

    Stack mixed_stack(int w, int h)
    {
        Stack stack;
        stack.w = w;
        stack.h = h;
        stack.reference = 2;
        const Scene scene = sun(w, h, 0.03);
        const Scene moved = [=](double x, double y, double *rgb) {
            scene(x, y, rgb);
            if (x > 40 && x < 90 && y > 200 && y < 260)
                for (int c = 0; c < 3; c++)
                    rgb[c] *= 3;
        };
        Rng rng(5);
        stack.add(scene, 1.0 / 16, shift(0.4, -0.7), &rng);
        stack.add(scene, 0.25, rotation(0.6, 100, 80), &rng);
        stack.add(scene, 1, Matrix(), &rng);
        stack.add(moved, 4, Matrix(), &rng);
        Matrix tilt = shift(-1.3, 0.2);
        tilt.m[6] = 2e-6;
        tilt.m[7] = -1e-6;
        stack.add(scene, 16, tilt, &rng);
        return stack;
    }

    // Strip heights of 1, 7, 256 and the whole image with 1, 2 and 4 threads: bit-identical.
    void test_strips_and_threads()
    {
        SECTION("strip heights and thread counts");
        const int w = 331, h = 301;
        Stack stack = mixed_stack(w, h);
        std::vector<float> first;
        Result first_result;
        for (int rows : {1, 7, 256, h})
            for (int threads : {1, 2, 4})
            {
                Options o = options_for(stack, Deghost::medium);
                o.strip_rows = rows;
                o.threads = threads;
                const Output out = run(stack, o);
                CHECK(out.status == Status::ok);
                if (first.empty())
                {
                    first = out.rgb;
                    first_result = out.result;
                    CHECK_OP(out.result.moved_share, >, 0);
                    uint64_t counted = 0;
                    for (uint64_t v : out.result.histogram)
                        counted += v;
                    CHECK_OP(counted, ==, static_cast<uint64_t>((w + 1) / 2) * static_cast<uint64_t>((h + 1) / 2));
                    continue;
                }
                CHECK(out.rgb.size() == first.size() && std::memcmp(out.rgb.data(), first.data(), first.size() * sizeof(float)) == 0);
                CHECK(std::memcmp(out.result.histogram, first_result.histogram, sizeof first_result.histogram) == 0);
                CHECK(out.result.moved_share == first_result.moved_share);
            }
    }

    // A single frame without alignment is copied bit for bit.
    void test_single_frame()
    {
        SECTION("single frame");
        const int w = 203, h = 99;
        Stack stack;
        stack.w = w;
        stack.h = h;
        const Scene scene = texture(w, h, 1.0 / 512, 0.8);
        Rng rng(3);
        stack.add(scene, 1, Matrix(), &rng);
        const Output out = run(stack, options_for(stack, Deghost::high));
        CHECK(out.status == Status::ok);
        size_t differ = 0;
        for (size_t i = 0; i < out.rgb.size(); i++)
            differ += out.rgb[i] != static_cast<float>(stack.shots[0].px[i]) * static_cast<float>(1 / kWhite);
        CHECK_OP(differ, ==, 0);
    }

    // Cancellation and read or write errors stop the merge, and every strip is given back.
    void test_stops()
    {
        SECTION("cancel and failures");
        const int w = 331, h = 301;
        Stack stack = mixed_stack(w, h);
        std::vector<Frame> frames = stack.frames();
        for (int threads : {1, 4})
        {
            Options o = options_for(stack, Deghost::medium);
            o.strip_rows = 16;
            o.threads = threads;
            {
                Collect sink;
                sink.w = w;
                sink.rgb.resize(static_cast<size_t>(w) * static_cast<size_t>(h) * 3);
                std::atomic<int> cancel{0}, rows{0};
                sink.cancel = &cancel;
                sink.cancel_after = 5;
                const Status status = merge(frames.data(), 5, o, sink, &cancel, &rows, nullptr);
                CHECK(status == Status::cancelled);
                CHECK_OP(sink.live.load(), ==, 0);
                CHECK_OP(sink.commits, <, h / 16);
                CHECK_OP(rows.load(), <, h);
            }
            {
                Collect sink;
                sink.w = w;
                sink.rgb.resize(static_cast<size_t>(w) * static_cast<size_t>(h) * 3);
                std::atomic<int> cancel{1};
                CHECK(merge(frames.data(), 5, o, sink, &cancel, nullptr, nullptr) == Status::cancelled);
                CHECK_OP(sink.commits, ==, 0);
            }
            {
                Collect sink;
                sink.w = w;
                sink.rgb.resize(static_cast<size_t>(w) * static_cast<size_t>(h) * 3);
                sink.fail_after = 3;
                CHECK(merge(frames.data(), 5, o, sink, nullptr, nullptr, nullptr) == Status::write_failed);
                CHECK_OP(sink.live.load(), ==, 0);
            }
            {
                Collect sink;
                sink.w = w;
                sink.rgb.resize(static_cast<size_t>(w) * static_cast<size_t>(h) * 3);
                stack.shots[3].source.reads = 0;
                stack.shots[3].source.fail_from = 6;
                CHECK(merge(frames.data(), 5, o, sink, nullptr, nullptr, nullptr) == Status::read_failed);
                CHECK_OP(sink.live.load(), ==, 0);
                stack.shots[3].source.fail_from = -1;
            }
        }
        // Invalid argument.
        Collect sink;
        sink.w = w;
        Options o = options_for(stack);
        CHECK(merge(frames.data(), 0, o, sink, nullptr, nullptr, nullptr) == Status::bad_argument);
        CHECK(merge(frames.data(), kMaxFrames + 1, o, sink, nullptr, nullptr, nullptr) == Status::bad_argument);
        o.reference = 0;
        CHECK(merge(frames.data(), 5, o, sink, nullptr, nullptr, nullptr) == Status::bad_argument);
        o = options_for(stack);
        frames[4].matrix[0] = frames[4].matrix[1] = frames[4].matrix[3] = frames[4].matrix[4] = 0;
        CHECK(merge(frames.data(), 5, o, sink, nullptr, nullptr, nullptr) == Status::bad_argument);
    }

    // Exposure ratio.
    void test_exposure_ratio()
    {
        SECTION("exposure ratio");
        const int w = 640, h = 384;
        const Scene scene = sun(w, h, 0.03);
        for (bool noisy : {false, true})
            for (double true_ratio : {2.0, 4.13, 8.3})
            {
                Stack stack;
                stack.w = w;
                stack.h = h;
                Rng rng(41);
                stack.add(scene, 1, Matrix(), noisy ? &rng : nullptr);
                stack.add(scene, true_ratio, Matrix(), noisy ? &rng : nullptr);
                std::vector<Frame> frames = stack.frames();
                const Ratio r = exposure_ratio(frames[0], frames[1], w, h);
                std::printf("   true %.3f, measured %.4f from %.1f %% of the samples%s\n", true_ratio, r.ratio, 100 * r.share,
                            noisy ? " (noisy)" : "");
                CHECK_OP(std::fabs(r.ratio / true_ratio - 1), <, 0.003);
                CHECK_OP(r.share, >, 0.001);
                const Ratio back = exposure_ratio(frames[1], frames[0], w, h);
                CHECK_OP(std::fabs(back.ratio * true_ratio - 1), <, 0.003);
            }
        // An aligned frame.
        {
            Stack stack;
            stack.w = w;
            stack.h = h;
            stack.add(scene, 1);
            stack.add(scene, 4.13, rotation(0.8, 300, 200));
            std::vector<Frame> frames = stack.frames();
            const Ratio r = exposure_ratio(frames[0], frames[1], w, h);
            CHECK_OP(std::fabs(r.ratio / 4.13 - 1), <, 0.003);
        }
        // Nothing to compare: a black frame.
        {
            Stack stack;
            stack.w = 64;
            stack.h = 64;
            stack.add([](double, double, double *rgb) { rgb[0] = rgb[1] = rgb[2] = 0; }, 1);
            stack.add(gradient(64, 64, 0.1, 0.5, 0), 1);
            std::vector<Frame> frames = stack.frames();
            CHECK_OP(exposure_ratio(frames[0], frames[1], 64, 64).ratio, ==, 0);
        }
    }

    // Saturation pile-up.
    void test_pile_up()
    {
        SECTION("pile-up");
        const int nominal = 16383 - 512;
        Rng rng(13);
        // Pile-up 3% below the nominal full scale.
        std::vector<uint32_t> piled(static_cast<size_t>(nominal) + 1, 0), smooth(piled.size(), 0);
        const int real = static_cast<int>(nominal * 0.97);
        for (int i = 0; i < 2000000; i++)
        {
            const double v = std::exp2(-12 * rng.uniform()) * 4 * nominal;
            const int clipped = static_cast<int>(std::min(v, real + 12 * rng.normal()));
            piled[static_cast<size_t>(std::min(std::max(clipped, 0), nominal))]++;
            smooth[static_cast<size_t>(std::min(v / 8, static_cast<double>(nominal)))]++;
        }
        const int found = pile_up(piled.data(), static_cast<int>(piled.size()), nominal);
        std::printf("   pile-up at %d, found %d (nominal %d)\n", real, found, nominal);
        CHECK_OP(found, >, real - 60);
        CHECK_OP(found, <=, real);
        // Nothing clipped: no pile-up.
        CHECK_OP(pile_up(smooth.data(), static_cast<int>(smooth.size()), nominal), ==, -1);
        // Pile-up at the nominal full scale.
        std::vector<uint32_t> full(piled.size(), 0);
        for (int i = 0; i < 1000000; i++)
            full[static_cast<size_t>(std::min(std::exp2(-10 * rng.uniform()) * 3 * nominal, static_cast<double>(nominal)))]++;
        CHECK_OP(pile_up(full.data(), static_cast<int>(full.size()), nominal), ==, nominal);
        CHECK_OP(pile_up(nullptr, 0, nominal), ==, -1);
    }
} // namespace

int main()
{
    test_truth();
    test_noise();
    test_clip_edges();
    test_ratio_error();
    test_shifted_sharpness();
    test_sun_ring();
    test_deghost();
    test_strips_and_threads();
    test_single_frame();
    test_stops();
    test_exposure_ratio();
    test_pile_up();
    return check_summary();
}
