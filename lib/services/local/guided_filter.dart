import 'dart:math' as math;
import 'dart:typed_data';

/// Aligns a selection by color similarity to the image edges with a fast guided filter, for smart
/// select. Coefficients are computed at reduced size and upsampled bilinearly.
///
/// [mask] is the selection, [w]×[h], 0–1, changed in place. [guide] is RGBA of the same size, [r]
/// the window radius, [eps] the regularization.
void refineMaskEdges(
  Float32List mask,
  Uint8List guide,
  int w,
  int h,
  int r,
  double eps,
) {
  _fastGuidedRefineBuf(mask, guide, w, 0, 0, w, h, r, eps);
}

void _fastGuidedRefineBuf(
  Float32List p,
  Uint8List guide,
  int w,
  int ox,
  int oy,
  int bw,
  int bh,
  int r,
  double eps,
) {
  final area = bw * bh;
  int s = 1;
  if (area > 1200000) {
    s = math.sqrt(area / 1200000).ceil();
    if (s > 8) s = 8;
  }

  final iFull = Float32List(area);
  for (int j = 0; j < bh; j++) {
    final gy = oy + j;
    final rb = j * bw;
    for (int i = 0; i < bw; i++) {
      final gi = (gy * w + (ox + i)) * 4;
      iFull[rb + i] =
          (0.299 * guide[gi] + 0.587 * guide[gi + 1] + 0.114 * guide[gi + 2]) /
          255.0;
    }
  }

  final dbw = (bw + s - 1) ~/ s;
  final dbh = (bh + s - 1) ~/ s;
  final dn = dbw * dbh;
  final id = Float32List(dn);
  final pd = Float32List(dn);
  for (int dj = 0; dj < dbh; dj++) {
    final sj = math.min(dj * s, bh - 1);
    for (int di = 0; di < dbw; di++) {
      final si = math.min(di * s, bw - 1);
      id[dj * dbw + di] = iFull[sj * bw + si];
      pd[dj * dbw + di] = p[sj * bw + si];
    }
  }

  final rd = (r ~/ s) < 1 ? 1 : (r ~/ s);
  final meanI = _boxMean(id, dbw, dbh, rd);
  final meanP = _boxMean(pd, dbw, dbh, rd);
  final ii = Float32List(dn);
  final ip = Float32List(dn);
  for (int k = 0; k < dn; k++) {
    ii[k] = id[k] * id[k];
    ip[k] = id[k] * pd[k];
  }
  final meanII = _boxMean(ii, dbw, dbh, rd);
  final meanIp = _boxMean(ip, dbw, dbh, rd);

  final a = Float32List(dn);
  final b = Float32List(dn);
  for (int k = 0; k < dn; k++) {
    final varI = meanII[k] - meanI[k] * meanI[k];
    final covIp = meanIp[k] - meanI[k] * meanP[k];
    final ak = covIp / (varI + eps);
    a[k] = ak;
    b[k] = meanP[k] - ak * meanI[k];
  }
  final meanA = _boxMean(a, dbw, dbh, rd);
  final meanB = _boxMean(b, dbw, dbh, rd);

  for (int j = 0; j < bh; j++) {
    final fy = j / s;
    int ly0 = fy.floor();
    final wy = fy - ly0;
    int ly1 = ly0 + 1;
    if (ly0 > dbh - 1) ly0 = dbh - 1;
    if (ly1 > dbh - 1) ly1 = dbh - 1;
    final rb = j * bw;
    for (int i = 0; i < bw; i++) {
      final fx = i / s;
      int lx0 = fx.floor();
      final wx = fx - lx0;
      int lx1 = lx0 + 1;
      if (lx0 > dbw - 1) lx0 = dbw - 1;
      if (lx1 > dbw - 1) lx1 = dbw - 1;
      final aa = _bilerp(meanA, dbw, lx0, lx1, ly0, ly1, wx, wy);
      final bb = _bilerp(meanB, dbw, lx0, lx1, ly0, ly1, wx, wy);
      double q = aa * iFull[rb + i] + bb;
      if (q < 0) q = 0;
      if (q > 1) q = 1;
      p[rb + i] = q;
    }
  }
}

double _bilerp(
  Float32List m,
  int dbw,
  int x0,
  int x1,
  int y0,
  int y1,
  double wx,
  double wy,
) {
  final v00 = m[y0 * dbw + x0];
  final v01 = m[y0 * dbw + x1];
  final v10 = m[y1 * dbw + x0];
  final v11 = m[y1 * dbw + x1];
  final top = v00 + (v01 - v00) * wx;
  final bot = v10 + (v11 - v10) * wx;
  return top + (bot - top) * wy;
}

Float32List _boxMean(Float32List src, int bw, int bh, int r) {
  final stride = bw + 1;
  final sat = Float64List(stride * (bh + 1));
  for (int j = 0; j < bh; j++) {
    double rowsum = 0;
    final rb = j * bw;
    final sr = (j + 1) * stride;
    final sp = j * stride;
    for (int i = 0; i < bw; i++) {
      rowsum += src[rb + i];
      sat[sr + i + 1] = sat[sp + i + 1] + rowsum;
    }
  }
  final out = Float32List(bw * bh);
  for (int j = 0; j < bh; j++) {
    final y1 = j - r < 0 ? 0 : j - r;
    final y2 = j + r >= bh ? bh - 1 : j + r;
    for (int i = 0; i < bw; i++) {
      final x1 = i - r < 0 ? 0 : i - r;
      final x2 = i + r >= bw ? bw - 1 : i + r;
      final ssum =
          sat[(y2 + 1) * stride + (x2 + 1)] -
          sat[y1 * stride + (x2 + 1)] -
          sat[(y2 + 1) * stride + x1] +
          sat[y1 * stride + x1];
      out[j * bw + i] = ssum / ((y2 - y1 + 1) * (x2 - x1 + 1));
    }
  }
  return out;
}
