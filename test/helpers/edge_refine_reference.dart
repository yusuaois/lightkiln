// Dart reference for edge-aware refinement (`edge_refine_*.frag`) and synthetic inputs for its
// tests.
//
// Each step has a function that follows the shader statement by statement, in double: the codes of
// the coefficients, their integer mean, the application. [EdgeRefineRef.float64] is an end-to-end
// reference that does not quantize a and b, to measure the error of the packing.
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:lightkiln/render/graph/v2/edge_refine.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';

/// Codes of a and b on [rect], a block of the coarse grid in cells.
final class RefineCodes {
  final TileRect rect;
  final Int32List a, b;
  RefineCodes(this.rect, this.a, this.b);

  int get width => rect.width;
  int index(int x, int y) => (y - rect.top) * width + (x - rect.left);

  /// Unpacks the shader's RGBA output (R, G = high 8 bits, B = both low nibbles).
  factory RefineCodes.unpack(TileRect rect, Uint8List rgba) {
    final n = rect.area;
    final a = Int32List(n), b = Int32List(n);
    for (var i = 0; i < n; i++) {
      a[i] = rgba[4 * i] * 16 + (rgba[4 * i + 2] >> 4);
      b[i] = rgba[4 * i + 1] * 16 + (rgba[4 * i + 2] & 15);
    }
    return RefineCodes(rect, a, b);
  }
}

/// Reference on the guide of a [width]×[height] canonical layer (RGBA, whole layer) and a coverage
/// (RGBA, premultiplied white) that occupies [covRect] on the layer's pixel grid.
final class EdgeRefineRef {
  final Uint8List guide;
  final int width, height;
  final Uint8List cov;
  final TileRect covRect;
  final EdgeRefineGrid grid;
  final EdgeRefineParams params;

  EdgeRefineRef({
    required this.guide,
    required this.width,
    required this.height,
    required this.cov,
    TileRect? covRect,
    required this.grid,
    required this.params,
  }) : covRect = covRect ?? TileRect(0, 0, width, height);

  int get f => grid.cell;
  int get r => grid.radius;
  int get gw => (width + f - 1) ~/ f;
  int get gh => (height + f - 1) ~/ f;

  double lumaAt(int x, int y) {
    final i = (y * width + x) * 4;
    return (0.2126 * guide[i] + 0.7152 * guide[i + 1] + 0.0722 * guide[i + 2]) / 255;
  }

  double covAt(int x, int y) => cov[((y - covRect.top) * covRect.width + (x - covRect.left)) * 4 + 3] / 255;

  /// (a, b) of cell (jx, jy), not quantized.
  (double, double) coeffAt(int jx, int jy) {
    var n = 0, sI = 0.0, sP = 0.0, sII = 0.0, sIP = 0.0;
    for (var y = math.max(0, f * (jy - r)); y < math.min(height, f * (jy + r + 1)); y++) {
      for (var x = math.max(0, f * (jx - r)); x < math.min(width, f * (jx + r + 1)); x++) {
        final i = lumaAt(x, y), p = covAt(x, y);
        n++;
        sI += i;
        sP += p;
        sII += i * i;
        sIP += i * p;
      }
    }
    if (n == 0) return (0, 0);
    final mI = sI / n, mP = sP / n;
    final v = math.max(sII / n - mI * mI, 0.0), cv = sIP / n - mI * mP;
    final a = cv / (v + math.max(params.eps, 1e-6));
    return (a, mP - a * mI);
  }

  /// Codes of the coefficients (`edge_refine_coeff.frag`) on the block [cells] of the coarse grid.
  RefineCodes coeffCodes(TileRect cells) {
    final out = RefineCodes(cells, Int32List(cells.area), Int32List(cells.area));
    for (var y = cells.top; y < cells.bottom; y++) {
      for (var x = cells.left; x < cells.right; x++) {
        final (a, b) = coeffAt(x, y);
        out.a[out.index(x, y)] = (a * params.aScale + 2048.5).floor().clamp(1, 4095);
        out.b[out.index(x, y)] = (b * params.bScale + params.bZero + 0.5).floor().clamp(0, 4095);
      }
    }
    return out;
  }

  /// Integer mean of the codes (`edge_refine_mean.frag`) on [cells]. [coeff] must contain the part
  /// of the window that lies inside the layer.
  RefineCodes meanCodes(TileRect cells, RefineCodes coeff) {
    final out = RefineCodes(cells, Int32List(cells.area), Int32List(cells.area));
    for (var y = cells.top; y < cells.bottom; y++) {
      for (var x = cells.left; x < cells.right; x++) {
        var sa = 0, sb = 0, n = 0;
        for (var yy = math.max(0, y - r); yy <= math.min(gh - 1, y + r); yy++) {
          for (var xx = math.max(0, x - r); xx <= math.min(gw - 1, x + r); xx++) {
            sa += coeff.a[coeff.index(xx, yy)];
            sb += coeff.b[coeff.index(xx, yy)];
            n++;
          }
        }
        out.a[out.index(x, y)] = (sa + n ~/ 2) ~/ n;
        out.b[out.index(x, y)] = (sb + n ~/ 2) ~/ n;
      }
    }
    return out;
  }

  /// Values of the application (`edge_refine_apply.frag`) before rounding, 0..255, for every pixel
  /// of [out]. Reads [mean].
  Float64List apply(TileRect out, RefineCodes mean) {
    final res = Float64List(out.area);
    final aStep = params.aStep, bStep = params.bStep;
    for (var y = out.top; y < out.bottom; y++) {
      for (var x = out.left; x < out.right; x++) {
        final ux = (x + 0.5) / f - 0.5, uy = (y + 0.5) / f - 0.5;
        final x0 = ux.floor(), y0 = uy.floor();
        final wx = ux - x0, wy = uy - y0;
        (double, double) at(int cx, int cy) {
          final i = mean.index(cx.clamp(0, gw - 1), cy.clamp(0, gh - 1));
          return (mean.a[i].toDouble(), mean.b[i].toDouble());
        }

        final c00 = at(x0, y0), c10 = at(x0 + 1, y0), c01 = at(x0, y0 + 1), c11 = at(x0 + 1, y0 + 1);
        double bil(double v00, double v10, double v01, double v11) {
          final top = v00 + (v10 - v00) * wx, bot = v01 + (v11 - v01) * wx;
          return top + (bot - top) * wy;
        }

        final a = (bil(c00.$1, c10.$1, c01.$1, c11.$1) - 2048) * aStep;
        final b = (bil(c00.$2, c10.$2, c01.$2, c11.$2) - params.bZero) * bStep;
        final i = lumaAt(x.clamp(0, width - 1), y.clamp(0, height - 1)), p = covAt(x, y);
        final q = (a * i + b).clamp(0.0, 1.0);
        res[(y - out.top) * out.width + (x - out.left)] = (p + (q - p) * params.strength).clamp(0.0, 1.0) * 255;
      }
    }
    return res;
  }

  /// End-to-end float64 reference over the whole layer, 0..255: a and b are not quantized and the
  /// mean is not rounded.
  Float64List float64() {
    final a = Float64List(gw * gh), b = Float64List(gw * gh);
    for (var y = 0; y < gh; y++) {
      for (var x = 0; x < gw; x++) {
        final (ca, cb) = coeffAt(x, y);
        a[y * gw + x] = ca;
        b[y * gw + x] = cb;
      }
    }
    final ma = Float64List(gw * gh), mb = Float64List(gw * gh);
    for (var y = 0; y < gh; y++) {
      for (var x = 0; x < gw; x++) {
        var n = 0, sa = 0.0, sb = 0.0;
        for (var yy = math.max(0, y - r); yy <= math.min(gh - 1, y + r); yy++) {
          for (var xx = math.max(0, x - r); xx <= math.min(gw - 1, x + r); xx++) {
            n++;
            sa += a[yy * gw + xx];
            sb += b[yy * gw + xx];
          }
        }
        ma[y * gw + x] = sa / n;
        mb[y * gw + x] = sb / n;
      }
    }
    final res = Float64List(width * height);
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        final ux = (x + 0.5) / f - 0.5, uy = (y + 0.5) / f - 0.5;
        final x0 = ux.floor(), y0 = uy.floor();
        final wx = ux - x0, wy = uy - y0;
        double at(Float64List m, int cx, int cy) => m[cy.clamp(0, gh - 1) * gw + cx.clamp(0, gw - 1)];
        double bil(Float64List m) =>
            (at(m, x0, y0) * (1 - wx) + at(m, x0 + 1, y0) * wx) * (1 - wy) +
            (at(m, x0, y0 + 1) * (1 - wx) + at(m, x0 + 1, y0 + 1) * wx) * wy;
        final p = covAt(x, y);
        final q = (bil(ma) * lumaAt(x, y) + bil(mb)).clamp(0.0, 1.0);
        res[y * width + x] = (p + (q - p) * params.strength).clamp(0.0, 1.0) * 255;
      }
    }
    return res;
  }
}

// ---- Synthetic inputs ----

/// Photo-like guide: smooth shading, a few hard edges and some noise.
Uint8List refinePhotoLike(int w, int h, int seed, {int noise = 3}) {
  final r = math.Random(seed);
  final out = Uint8List(w * h * 4);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      var v = 110 + 50 * math.sin(x / 37.0) * math.cos(y / 53.0);
      if (x > w * 0.45 + 30 * math.sin(y / 40.0)) v += 70;
      if (y > h * 0.7) v -= 45;
      if ((x - w * 0.3) * (x - w * 0.3) + (y - h * 0.35) * (y - h * 0.35) < (h * 0.18) * (h * 0.18)) v += 40;
      final i = (y * w + x) * 4;
      out[i] = (v + r.nextInt(2 * noise + 1) - noise).round().clamp(0, 255);
      out[i + 1] = (v * 0.95 + r.nextInt(2 * noise + 1) - noise).round().clamp(0, 255);
      out[i + 2] = (v * 0.85 + r.nextInt(2 * noise + 1) - noise).round().clamp(0, 255);
      out[i + 3] = 255;
    }
  }
  return out;
}

/// Coverage (premultiplied white) of soft disks (cx, cy, radius, hardness), in layer pixels ×
/// [scale]. The image occupies [rect] on the layer's pixel grid.
Uint8List refineSoftDisks(TileRect rect, List<(double, double, double, double)> disks, {double scale = 1}) {
  final w = rect.width, h = rect.height;
  final out = Uint8List(w * h * 4);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      var c = 0.0;
      for (final (cx, cy, rad, hard) in disks) {
        final dx = (rect.left + x + 0.5) - cx * scale, dy = (rect.top + y + 0.5) - cy * scale;
        final d = math.sqrt(dx * dx + dy * dy);
        final r0 = rad * scale, inner = hard * r0;
        final t = ((d - inner) / math.max(r0 - inner, 1e-6)).clamp(0.0, 1.0);
        final f = 1 - t * t * (3 - 2 * t);
        c = c + f - c * f;
      }
      final v = (c * 255).round().clamp(0, 255);
      final i = (y * w + x) * 4;
      out[i] = out[i + 1] = out[i + 2] = out[i + 3] = v;
    }
  }
  return out;
}

/// 2×2 average, rounded half up. With an odd side the last column or row averages only the pixels
/// inside the layer.
Uint8List refineHalve(Uint8List rgba, int w, int h) {
  final w2 = (w + 1) ~/ 2, h2 = (h + 1) ~/ 2;
  final out = Uint8List(w2 * h2 * 4);
  for (var y = 0; y < h2; y++) {
    for (var x = 0; x < w2; x++) {
      for (var ch = 0; ch < 4; ch++) {
        var s = 0, n = 0;
        for (final (dx, dy) in const [(0, 0), (1, 0), (0, 1), (1, 1)]) {
          final xx = 2 * x + dx, yy = 2 * y + dy;
          if (xx < w && yy < h) {
            s += rgba[(yy * w + xx) * 4 + ch];
            n++;
          }
        }
        out[(y * w2 + x) * 4 + ch] = (s / n).round();
      }
    }
  }
  return out;
}
