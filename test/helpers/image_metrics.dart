// Metrics for the consistency of preview and export.
//
// Inputs are 8-bit RGBA with straight alpha. Comparisons skip a frame of [border] pixels and every
// pixel whose alpha is below 255 on either side. ΔE00 goes from sRGB (D65) to CIELAB. Luma PSNR
// applies the Rec. 709 coefficients to sRGB-encoded values.
import 'dart:math' as math;
import 'dart:typed_data';

class Rgba8 {
  final Uint8List px;
  final int w, h;
  Rgba8(this.px, this.w, this.h) : assert(px.length == w * h * 4);

  int at(int x, int y, int c) => px[(y * w + x) * 4 + c];
  bool opaque(int x, int y) => px[(y * w + x) * 4 + 3] == 255;

  /// Copies a subregion.
  Rgba8 crop(int x0, int y0, int cw, int ch) {
    final out = Uint8List(cw * ch * 4);
    for (var y = 0; y < ch; y++) {
      final s = ((y0 + y) * w + x0) * 4;
      out.setRange(y * cw * 4, (y + 1) * cw * 4, px, s);
    }
    return Rgba8(out, cw, ch);
  }
}

/// Box downsampling by the integer factor [f], used to compare an L0 result with LOD k.
///
/// The size is floor(w / f). Alpha is averaged too, so a block that touches transparent pixels is
/// no longer 255 and comparisons skip it.
Rgba8 boxDownsample(Rgba8 a, int f) {
  if (f == 1) return a;
  final w = a.w ~/ f, h = a.h ~/ f;
  final out = Uint8List(w * h * 4);
  final n = f * f;
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      for (var c = 0; c < 4; c++) {
        var s = 0;
        for (var dy = 0; dy < f; dy++) {
          final row = (y * f + dy) * a.w;
          for (var dx = 0; dx < f; dx++) {
            s += a.px[(row + x * f + dx) * 4 + c];
          }
        }
        out[(y * w + x) * 4 + c] = (s + n ~/ 2) ~/ n;
      }
    }
  }
  return Rgba8(out, w, h);
}

/// Resizes to any size by area averaging, for preview proxies whose scale is not a power of 2.
Rgba8 areaResize(Rgba8 a, int w2, int h2) {
  final out = Uint8List(w2 * h2 * 4);
  final sx = a.w / w2, sy = a.h / h2;
  final acc = Float64List(4);
  for (var y = 0; y < h2; y++) {
    final y0 = y * sy, y1 = (y + 1) * sy;
    for (var x = 0; x < w2; x++) {
      final x0 = x * sx, x1 = (x + 1) * sx;
      acc.fillRange(0, 4, 0);
      var wsum = 0.0;
      for (var yy = y0.floor(); yy < y1.ceil() && yy < a.h; yy++) {
        final wy = math.min(y1, yy + 1.0) - math.max(y0, yy.toDouble());
        for (var xx = x0.floor(); xx < x1.ceil() && xx < a.w; xx++) {
          final wx = math.min(x1, xx + 1.0) - math.max(x0, xx.toDouble());
          final wgt = wx * wy;
          final o = (yy * a.w + xx) * 4;
          for (var c = 0; c < 4; c++) {
            acc[c] += a.px[o + c] * wgt;
          }
          wsum += wgt;
        }
      }
      for (var c = 0; c < 4; c++) {
        out[(y * w2 + x) * 4 + c] = (acc[c] / wsum).round().clamp(0, 255);
      }
    }
  }
  return Rgba8(out, w2, h2);
}

/// Share of pixels with |Δ| ≤ 1 and the largest |Δ|, taking the maximum over RGB and alpha.
({double ratio, int maxDelta}) sameLodStats(Rgba8 a, Rgba8 b) {
  _sameSize(a, b);
  var ok = 0, maxD = 0;
  final n = a.w * a.h;
  for (var i = 0; i < n; i++) {
    var d = 0;
    for (var c = 0; c < 4; c++) {
      d = math.max(d, (a.px[i * 4 + c] - b.px[i * 4 + c]).abs());
    }
    if (d <= 1) ok++;
    if (d > maxD) maxD = d;
  }
  return (ratio: ok / n, maxDelta: maxD);
}

double _luma(Rgba8 a, int x, int y) {
  final o = (y * a.w + x) * 4;
  return 0.2126 * a.px[o] + 0.7152 * a.px[o + 1] + 0.0722 * a.px[o + 2];
}

/// Luma PSNR in dB. Infinity when the images are identical.
double psnrLuma(Rgba8 a, Rgba8 b, {int border = 2}) {
  _sameSize(a, b);
  var se = 0.0;
  var n = 0;
  for (var y = border; y < a.h - border; y++) {
    for (var x = border; x < a.w - border; x++) {
      if (!a.opaque(x, y) || !b.opaque(x, y)) continue;
      final d = _luma(a, x, y) - _luma(b, x, y);
      se += d * d;
      n++;
    }
  }
  if (n == 0) return double.nan;
  final mse = se / n;
  return mse == 0 ? double.infinity : 10 * math.log(255 * 255 / mse) / math.ln10;
}

// ---- sRGB → CIELAB (D65) ----
final Float64List _lin = Float64List.fromList([
  for (var i = 0; i < 256; i++)
    () {
      final v = i / 255;
      return v <= 0.04045 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
    }(),
]);

double _f(double t) => t > 216 / 24389 ? math.pow(t, 1 / 3).toDouble() : (24389 / 27 * t + 16) / 116;

(double, double, double) srgbToLab(int r8, int g8, int b8) {
  final r = _lin[r8], g = _lin[g8], b = _lin[b8];
  final x = (0.4124564 * r + 0.3575761 * g + 0.1804375 * b) / 0.95047;
  final y = 0.2126729 * r + 0.7151522 * g + 0.0721750 * b;
  final z = (0.0193339 * r + 0.1191920 * g + 0.9503041 * b) / 1.08883;
  final fx = _f(x), fy = _f(y), fz = _f(z);
  return (116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz));
}

/// CIEDE2000 (Sharma, Wu, Dalal 2005) with kL = kC = kH = 1.
double deltaE00(double l1, double a1, double b1, double l2, double a2, double b2) {
  const p25 = 6103515625.0; // 25^7
  final c1 = math.sqrt(a1 * a1 + b1 * b1), c2 = math.sqrt(a2 * a2 + b2 * b2);
  final cBar = (c1 + c2) / 2;
  final cBar7 = math.pow(cBar, 7);
  final g = 0.5 * (1 - math.sqrt(cBar7 / (cBar7 + p25)));
  final a1p = (1 + g) * a1, a2p = (1 + g) * a2;
  final c1p = math.sqrt(a1p * a1p + b1 * b1), c2p = math.sqrt(a2p * a2p + b2 * b2);
  double hp(double b, double ap) {
    if (b == 0 && ap == 0) return 0;
    final h = math.atan2(b, ap) * 180 / math.pi;
    return h < 0 ? h + 360 : h;
  }

  final h1p = hp(b1, a1p), h2p = hp(b2, a2p);
  final dLp = l2 - l1, dCp = c2p - c1p;
  double dhp;
  if (c1p * c2p == 0) {
    dhp = 0;
  } else if ((h2p - h1p).abs() <= 180) {
    dhp = h2p - h1p;
  } else if (h2p - h1p > 180) {
    dhp = h2p - h1p - 360;
  } else {
    dhp = h2p - h1p + 360;
  }
  final dHp = 2 * math.sqrt(c1p * c2p) * math.sin(dhp * math.pi / 360);
  final lBarp = (l1 + l2) / 2, cBarp = (c1p + c2p) / 2;
  double hBarp;
  if (c1p * c2p == 0) {
    hBarp = h1p + h2p;
  } else if ((h1p - h2p).abs() <= 180) {
    hBarp = (h1p + h2p) / 2;
  } else if (h1p + h2p < 360) {
    hBarp = (h1p + h2p + 360) / 2;
  } else {
    hBarp = (h1p + h2p - 360) / 2;
  }
  double rad(double d) => d * math.pi / 180;
  final t = 1 -
      0.17 * math.cos(rad(hBarp - 30)) +
      0.24 * math.cos(rad(2 * hBarp)) +
      0.32 * math.cos(rad(3 * hBarp + 6)) -
      0.20 * math.cos(rad(4 * hBarp - 63));
  final dTheta = 30 * math.exp(-math.pow((hBarp - 275) / 25, 2));
  final cBarp7 = math.pow(cBarp, 7);
  final rc = 2 * math.sqrt(cBarp7 / (cBarp7 + p25));
  final l50 = (lBarp - 50) * (lBarp - 50);
  final sl = 1 + 0.015 * l50 / math.sqrt(20 + l50);
  final sc = 1 + 0.045 * cBarp;
  final sh = 1 + 0.015 * cBarp * t;
  final rt = -math.sin(rad(2 * dTheta)) * rc;
  final dl = dLp / sl, dc = dCp / sc, dh = dHp / sh;
  return math.sqrt(dl * dl + dc * dc + dh * dh + rt * dc * dh);
}

/// Mean, 99th percentile and maximum of ΔE00 per pixel. With [stride] > 1 only every stride-th row
/// and column is used, for large images.
({double mean, double p99, double max}) deltaE00Stats(Rgba8 a, Rgba8 b, {int border = 2, int stride = 1}) {
  _sameSize(a, b);
  final values = <double>[];
  final cache = <int, (double, double, double)>{};
  (double, double, double) lab(Rgba8 im, int o) {
    final key = (im.px[o] << 16) | (im.px[o + 1] << 8) | im.px[o + 2];
    return cache[key] ??= srgbToLab(im.px[o], im.px[o + 1], im.px[o + 2]);
  }

  for (var y = border; y < a.h - border; y += stride) {
    for (var x = border; x < a.w - border; x += stride) {
      if (!a.opaque(x, y) || !b.opaque(x, y)) continue;
      final o = (y * a.w + x) * 4;
      if (a.px[o] == b.px[o] && a.px[o + 1] == b.px[o + 1] && a.px[o + 2] == b.px[o + 2]) {
        values.add(0);
        continue;
      }
      final (l1, a1, b1) = lab(a, o);
      final (l2, a2, b2) = lab(b, o);
      values.add(deltaE00(l1, a1, b1, l2, a2, b2));
    }
  }
  if (values.isEmpty) return (mean: double.nan, p99: double.nan, max: double.nan);
  values.sort();
  final mean = values.fold(0.0, (s, v) => s + v) / values.length;
  return (mean: mean, p99: values[((values.length - 1) * 0.99).round()], max: values.last);
}

// ---- Phase correlation ----

void _fft(Float64List re, Float64List im, {bool inverse = false}) {
  final n = re.length;
  for (var i = 1, j = 0; i < n; i++) {
    var bit = n >> 1;
    for (; j & bit != 0; bit >>= 1) {
      j ^= bit;
    }
    j ^= bit;
    if (i < j) {
      var t = re[i];
      re[i] = re[j];
      re[j] = t;
      t = im[i];
      im[i] = im[j];
      im[j] = t;
    }
  }
  for (var len = 2; len <= n; len <<= 1) {
    final ang = 2 * math.pi / len * (inverse ? 1 : -1);
    final wr = math.cos(ang), wi = math.sin(ang);
    for (var i = 0; i < n; i += len) {
      var cr = 1.0, ci = 0.0;
      for (var k = 0; k < len ~/ 2; k++) {
        final ur = re[i + k], ui = im[i + k];
        final xr = re[i + k + len ~/ 2], xi = im[i + k + len ~/ 2];
        final vr = xr * cr - xi * ci, vi = xr * ci + xi * cr;
        re[i + k] = ur + vr;
        im[i + k] = ui + vi;
        re[i + k + len ~/ 2] = ur - vr;
        im[i + k + len ~/ 2] = ui - vi;
        final ncr = cr * wr - ci * wi;
        ci = cr * wi + ci * wr;
        cr = ncr;
      }
    }
  }
  if (inverse) {
    for (var i = 0; i < n; i++) {
      re[i] /= n;
      im[i] /= n;
    }
  }
}

void _fft2(Float64List re, Float64List im, int s, {bool inverse = false}) {
  final rr = Float64List(s), ri = Float64List(s);
  for (var y = 0; y < s; y++) {
    for (var x = 0; x < s; x++) {
      rr[x] = re[y * s + x];
      ri[x] = im[y * s + x];
    }
    _fft(rr, ri, inverse: inverse);
    for (var x = 0; x < s; x++) {
      re[y * s + x] = rr[x];
      im[y * s + x] = ri[x];
    }
  }
  for (var x = 0; x < s; x++) {
    for (var y = 0; y < s; y++) {
      rr[y] = re[y * s + x];
      ri[y] = im[y * s + x];
    }
    _fft(rr, ri, inverse: inverse);
    for (var y = 0; y < s; y++) {
      re[y * s + x] = rr[y];
      im[y * s + x] = ri[y];
    }
  }
}

/// Translation of [b] relative to [a] by phase correlation, in pixels with parabolic subpixel
/// interpolation.
///
/// Uses the luma of the largest centered power-of-two square of at most [maxSize], under a Hann
/// window.
({double dx, double dy, double peak}) phaseCorrelation(Rgba8 a, Rgba8 b, {int maxSize = 512}) {
  _sameSize(a, b);
  var s = 1;
  while (s * 2 <= math.min(math.min(a.w, a.h), maxSize)) {
    s *= 2;
  }
  final x0 = (a.w - s) ~/ 2, y0 = (a.h - s) ~/ 2;
  Float64List win(Rgba8 im) {
    final out = Float64List(s * s);
    var mean = 0.0;
    for (var y = 0; y < s; y++) {
      for (var x = 0; x < s; x++) {
        mean += out[y * s + x] = _luma(im, x0 + x, y0 + y);
      }
    }
    mean /= s * s;
    for (var y = 0; y < s; y++) {
      final wy = 0.5 - 0.5 * math.cos(2 * math.pi * y / (s - 1));
      for (var x = 0; x < s; x++) {
        final wx = 0.5 - 0.5 * math.cos(2 * math.pi * x / (s - 1));
        out[y * s + x] = (out[y * s + x] - mean) * wx * wy;
      }
    }
    return out;
  }

  final ar = win(a), ai = Float64List(s * s);
  final br = win(b), bi = Float64List(s * s);
  _fft2(ar, ai, s);
  _fft2(br, bi, s);
  // R = B · conj(A) / |B · conj(A)|: the peak is at the translation of b relative to a.
  for (var i = 0; i < s * s; i++) {
    final r = br[i] * ar[i] + bi[i] * ai[i];
    final im = bi[i] * ar[i] - br[i] * ai[i];
    final m = math.sqrt(r * r + im * im) + 1e-12;
    ar[i] = r / m;
    ai[i] = im / m;
  }
  _fft2(ar, ai, s, inverse: true);
  var best = -double.infinity;
  var bx = 0, by = 0;
  for (var i = 0; i < s * s; i++) {
    if (ar[i] > best) {
      best = ar[i];
      bx = i % s;
      by = i ~/ s;
    }
  }
  double v(int x, int y) => ar[((y + s) % s) * s + (x + s) % s];
  double sub(double l, double c, double r) {
    final d = l - 2 * c + r;
    return d.abs() < 1e-12 ? 0 : 0.5 * (l - r) / d;
  }

  var dx = bx + sub(v(bx - 1, by), best, v(bx + 1, by));
  var dy = by + sub(v(bx, by - 1), best, v(bx, by + 1));
  if (dx > s / 2) dx -= s;
  if (dy > s / 2) dy -= s;
  return (dx: dx, dy: dy, peak: best);
}

/// Amount of noise or grain: standard deviation of the luma minus its 3×3 mean. [stride] as in
/// [deltaE00Stats].
double highPassStd(Rgba8 a, {int border = 2, int stride = 1}) {
  var s = 0.0, s2 = 0.0;
  var n = 0;
  for (var y = math.max(border, 1); y < a.h - math.max(border, 1); y += stride) {
    for (var x = math.max(border, 1); x < a.w - math.max(border, 1); x += stride) {
      var m = 0.0;
      for (var dy = -1; dy <= 1; dy++) {
        for (var dx = -1; dx <= 1; dx++) {
          m += _luma(a, x + dx, y + dy);
        }
      }
      final d = _luma(a, x, y) - m / 9;
      s += d;
      s2 += d * d;
      n++;
    }
  }
  final mean = s / n;
  return math.sqrt(math.max(0, s2 / n - mean * mean));
}

/// Edge steepness: mean of the largest 1% of luma gradient magnitudes (central differences).
/// [stride] as in [deltaE00Stats].
double edgeSteepness(Rgba8 a, {int border = 2, int stride = 1}) {
  final g = <double>[];
  for (var y = math.max(border, 1); y < a.h - math.max(border, 1); y += stride) {
    for (var x = math.max(border, 1); x < a.w - math.max(border, 1); x += stride) {
      final gx = (_luma(a, x + 1, y) - _luma(a, x - 1, y)) / 2;
      final gy = (_luma(a, x, y + 1) - _luma(a, x, y - 1)) / 2;
      g.add(math.sqrt(gx * gx + gy * gy));
    }
  }
  g.sort();
  final top = g.sublist((g.length * 0.99).floor());
  return top.fold(0.0, (s, v) => s + v) / top.length;
}

void _sameSize(Rgba8 a, Rgba8 b) {
  if (a.w != b.w || a.h != b.h) {
    throw ArgumentError('sizes differ: ${a.w}x${a.h} vs ${b.w}x${b.h}');
  }
}
