// Alignment matrix: brush, linear gradient, radial gradient, SAM, smart region and retouch strokes
// stay aligned with the content, also after the geometry changes.
//
// The 240×160 source encodes each pixel's own coordinates in R and G, so every output pixel tells
// which source pixel it shows. Because 8 bits only give whole pixels, two more images with
// triangle-wave coordinates are rendered, and together they resolve about 1/15 px (`renderShown`).
// Object A is an off-center L shape. Decoy B lies near its point reflection through the center and
// has a different shape.
//
// Geometries: 4 orientations × 4 flips × straighten {0°, 7.5°} × crop {full, off-center} ×
// perspective {none, trapezoid} × lens {none, barrel, pincushion, mustache} = 512. The default run
// is a stratified sample of 96: 32 groups of lens × perspective × orientation, each with 3 rotating
// choices of flip, straighten and crop. LIGHTKILN_FULL_MATRIX=1 runs all 512.
//
// For each geometry G1:
// 1. Create annotations on A through the user's path (display coordinates → ViewTransform →
//    GeometryChain.toCanonical): a brush stroke, a linear gradient anchored at two corners of A, a
//    radial gradient centered on A, a click on A for SAM and for the smart region (with a
//    deterministic fake segmenter), and a clone stroke that copies B onto A. A second document has
//    a retouch stroke unrelated to A, which is part of the guides of SAM and smart region.
// 2. Render maskView or full and check every pixel with the coordinate images.
//    - Brush, SAM, smart region: among samples at least 2 px from the border, coverage > 0.5 agrees
//      with "the content shown is annotated" in ≥ 99%; the coverage centroid is off by ≤ 0.5 px;
//      coverage is 0 on decoy B.
//    - Clone: the clicked place shows the content of B (target + offset), within 1.5 px.
//    - Linear gradient: the t = 0.5 contour is a straight line in the output (residual < 0.5 px)
//      through the midpoint of the forward-mapped anchors.
//    - Radial gradient: the axis ratio of the fitted ellipse equals the stored value (within 2%)
//      and its center is at the forward-mapped anchor (≤ 0.5 px).
// 3. Leave the annotations alone, switch to a geometry G2 with another lens, orientation, flip and
//    perspective, and check again: annotations follow the content.

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/geometry/view_transform.dart';
import 'package:lightkiln/core/models/lens_correction_params.dart';
import 'package:lightkiln/core/models/perspective_params.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';

import '../../helpers/alignment_v2_helpers.dart';
import '../../helpers/render_helpers.dart';

const lenses = <String, LensCorrectionParams>{
  'no lens': LensCorrectionParams(),
  'barrel': LensCorrectionParams(distortionEnabled: true, distortionK1: -0.08),
  'pincushion': LensCorrectionParams(distortionEnabled: true, distortionK1: 0.05),
  'mustache': LensCorrectionParams(distortionEnabled: true, distortionK1: -0.10, distortionK2: 0.12),
};
const perspectives = <String, PerspectiveParams>{
  'no perspective': PerspectiveParams(),
  'trapezoid': PerspectiveParams(topLeftX: 0.08, topRightX: -0.08),
};

/// Crop boxes that land on whole pixels in both 240×160 and 160×240 oriented space.
const crops = [CropBox.full, CropBox(x: 0.1, y: 0.05, width: 0.8, height: 0.85)];

final class Config {
  final String lens;
  final String persp;
  final OrientGeometry orient;
  final CropBox crop;
  const Config(this.lens, this.persp, this.orient, this.crop);

  DocumentGeometry get geometry =>
      DocumentGeometry(lens: lenses[lens]!, perspective: perspectives[persp]!, orient: orient, crop: crop);

  /// G2: another lens, orientation, flip and perspective.
  Config get g2 {
    final ls = lenses.keys.toList(), ps = perspectives.keys.toList();
    return Config(
      ls[(ls.indexOf(lens) + 1) % ls.length],
      ps[(ps.indexOf(persp) + 1) % ps.length],
      OrientGeometry(
        quarterTurns: (orient.quarterTurns + 1) % 4,
        flipH: !orient.flipH,
        flipV: orient.flipV,
        straighten: orient.straighten == 0 ? 7.5 : 0,
      ),
      crop == CropBox.full ? crops[1] : CropBox.full,
    );
  }

  @override
  String toString() =>
      '$lens/$persp/q${orient.quarterTurns}${orient.flipH ? 'H' : ''}${orient.flipV ? 'V' : ''}'
      '/st${orient.straighten}/${crop == CropBox.full ? 'full' : 'off-center'}';
}

List<Config> allConfigs() => [
  for (final l in lenses.keys)
    for (final p in perspectives.keys)
      for (var q = 0; q < 4; q++)
        for (final fh in [false, true])
          for (final fv in [false, true])
            for (final st in [0.0, 7.5])
              for (final c in crops)
                Config(l, p, OrientGeometry(quarterTurns: q, flipH: fh, flipV: fv, straighten: st), c),
];

/// Stratified sample: 32 groups of lens × perspective × orientation, each with 3 rotating choices
/// of flip, straighten and crop.
List<Config> dailyConfigs() {
  final out = <Config>[];
  var g = 0;
  for (final l in lenses.keys) {
    for (final p in perspectives.keys) {
      for (var q = 0; q < 4; q++) {
        for (var k = 0; k < 3; k++) {
          final v = (g * 3 + k) % 16;
          out.add(
            Config(
              l,
              p,
              OrientGeometry(quarterTurns: q, flipH: v & 1 == 1, flipV: v & 2 == 2, straighten: v & 4 == 4 ? 7.5 : 0),
              crops[(v >> 3) & 1],
            ),
          );
        }
        g++;
      }
    }
  }
  return out;
}

/// Tip falloff as in dab_coverage.frag, without the 1 px antialiasing.
double tip(double d, double r, double h) {
  final inner = r * h;
  if (d <= inner) return 1;
  if (d >= r) return 0;
  final t = (d - inner) / (r - inner);
  return 1 - t * t * (3 - 2 * t);
}

double distToPolyline(Vec2 p, List<Vec2> pts) {
  var best = double.infinity;
  for (var i = 0; i + 1 < pts.length; i++) {
    final a = pts[i], ab = pts[i + 1] - a;
    final l2 = ab.dot(ab);
    final t = l2 == 0 ? 0.0 : ((p - a).dot(ab) / l2).clamp(0.0, 1.0);
    best = math.min(best, (p - (a + ab * t)).length);
  }
  return best;
}

/// Points of the coverage = 0.5 contour in the output, by linear interpolation along rows and
/// columns.
List<Vec2> isoPoints(Uint8List cov, int w, int h) {
  double c(int x, int y) => cov[(y * w + x) * 4 + 3] / 255;
  final out = <Vec2>[];
  for (var y = 0; y < h; y++) {
    for (var x = 0; x + 1 < w; x++) {
      final a = c(x, y), b = c(x + 1, y);
      if ((a - 0.5) * (b - 0.5) < 0) out.add(Vec2(x + 0.5 + (0.5 - a) / (b - a), y + 0.5));
    }
  }
  for (var x = 0; x < w; x++) {
    for (var y = 0; y + 1 < h; y++) {
      final a = c(x, y), b = c(x, y + 1);
      if ((a - 0.5) * (b - 0.5) < 0) out.add(Vec2(x + 0.5, y + 0.5 + (0.5 - a) / (b - a)));
    }
  }
  return out;
}

/// Least-squares line along the principal direction, as (point, unit direction, largest residual).
(Vec2, Vec2, double) fitLine(List<Vec2> pts) {
  final m = pts.fold(Vec2.zero, (s, p) => s + p) * (1 / pts.length);
  var sxx = 0.0, sxy = 0.0, syy = 0.0;
  for (final p in pts) {
    final d = p - m;
    sxx += d.x * d.x;
    sxy += d.x * d.y;
    syy += d.y * d.y;
  }
  final th = 0.5 * math.atan2(2 * sxy, sxx - syy);
  final dir = Vec2(math.cos(th), math.sin(th));
  var worst = 0.0;
  for (final p in pts) {
    final d = p - m;
    worst = math.max(worst, (d.x * dir.y - d.y * dir.x).abs());
  }
  return (m, dir, worst);
}

/// Least-squares conic a x² + b xy + c y² + d x + e y = 1 around an origin near the center, as
/// (center, minor / major axis ratio).
(Vec2, double) fitEllipse(List<Vec2> pts, Vec2 origin) {
  final rows = [
    for (final p in pts)
      () {
        final x = p.x - origin.x, y = p.y - origin.y;
        return [x * x, x * y, y * y, x, y];
      }(),
  ];
  final ata = List.generate(5, (_) => Float64List(5));
  final atb = Float64List(5);
  for (final r in rows) {
    for (var i = 0; i < 5; i++) {
      atb[i] += r[i];
      for (var j = 0; j < 5; j++) {
        ata[i][j] += r[i] * r[j];
      }
    }
  }
  // Gaussian elimination.
  for (var col = 0; col < 5; col++) {
    var piv = col;
    for (var r = col + 1; r < 5; r++) {
      if (ata[r][col].abs() > ata[piv][col].abs()) piv = r;
    }
    final t = ata[col];
    ata[col] = ata[piv];
    ata[piv] = t;
    final tb = atb[col];
    atb[col] = atb[piv];
    atb[piv] = tb;
    for (var r = col + 1; r < 5; r++) {
      final f = ata[r][col] / ata[col][col];
      for (var j = col; j < 5; j++) {
        ata[r][j] -= f * ata[col][j];
      }
      atb[r] -= f * atb[col];
    }
  }
  final s = Float64List(5);
  for (var i = 4; i >= 0; i--) {
    var v = atb[i];
    for (var j = i + 1; j < 5; j++) {
      v -= ata[i][j] * s[j];
    }
    s[i] = v / ata[i][i];
  }
  final a = s[0], b = s[1], c = s[2], d = s[3], e = s[4];
  // Center: ∇ = 0.
  final det = 4 * a * c - b * b;
  final cx = (b * e - 2 * c * d) / det, cy = (b * d - 2 * a * e) / det;
  // The ratio of the eigenvalues of the quadratic form is (minor / major)².
  final tr = a + c, dd = math.sqrt((a - c) * (a - c) + b * b);
  final l1 = (tr + dd) / 2, l2 = (tr - dd) / 2;
  return (Vec2(cx + origin.x, cy + origin.y), math.sqrt(l2 / l1));
}

void main() {
  late ShaderRegistry shaders;
  late CoordImages images;
  final full = Platform.environment['LIGHTKILN_FULL_MATRIX'] == '1';
  final configs = full ? allConfigs() : dailyConfigs();

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    images = await CoordImages.create();
  });

  tearDownAll(() => images.dispose());

  Future<DocRenderResult> render(EditDocument doc, DocPurpose p, {NodeId? mask}) =>
      renderAlign(shaders, images.coarse, doc, p, mask: mask);
  Future<RasterComponent> segment(EditDocument doc, DocPurpose p, Vec2 seed, String id) =>
      fakeSegment(shaders, images.coarse, doc, p, seed, id);

  /// A retouch stroke unrelated to A and B: moves a patch from the top right to the bottom left.
  final unrelatedRetouch = RetouchStack(
    layers: [
      RetouchLayer(
        id: const NodeId('r_x'),
        strokes: [
          RetouchStroke(
            stroke: Stroke(
              id: const NodeId('s_x'),
              radius: 8,
              hardness: 0.8,
              points: StrokePoints.fromVecs(const [Vec2(30, 130), Vec2(60, 135)]),
            ),
            toolId: 'clone',
            toolVersion: 1,
            data: const OffsetToolData(Vec2(150, -110)),
          ),
        ],
      ),
    ],
  );

  /// Checks that the coverage agrees with "the content shown belongs to [f]". When [f] is null,
  /// [expected] gives the coverage per pixel.
  Future<void> checkCoverage(
    String what,
    EditDocument doc,
    NodeId local,
    Vec2 Function(int i) shownAt,
    GeometryChain chain, {
    bool Function(double, double)? f,
    double Function(Vec2 s)? expected,
  }) async {
    final r = await render(doc, DocPurpose.maskView, mask: local);
    final cov = await readRgba(r.image);
    final w = r.image.width, h = r.image.height;
    r.dispose();
    // C coordinates shown by every output pixel, null without a preimage.
    final shown = List<Vec2?>.generate(w * h, (i) {
      final x = i % w, y = i ~/ w;
      return chain.toCanonical(Vec2(x + 0.5, y + 0.5)) == null ? null : shownAt(i);
    });
    // Linear approximation within the pixel: differences between the decoded coordinates of
    // neighbors, from the other side when one has no preimage.
    Vec2 diff(int x, int y, int dx, int dy) {
      final s = shown[y * w + x]!;
      Vec2? at(int u, int v) => (u < 0 || v < 0 || u >= w || v >= h) ? null : shown[v * w + u];
      final p = at(x + dx, y + dy), m = at(x - dx, y - dy);
      if (p != null && m != null) return (p - m) * 0.5;
      if (p != null) return p - s;
      if (m != null) return s - m;
      return Vec2.zero;
    }

    var agree = 0, n = 0;
    var sx = 0.0, sy = 0.0, sw = 0.0, ex = 0.0, ey = 0.0, ew = 0.0, decoy = 0.0;
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        final i = y * w + x;
        final s = shown[i];
        if (s == null) continue;
        final c = cov[i * 4 + 3] / 255;
        final double want;
        if (f != null) {
          final m = robust(f, s);
          if (m != null) {
            n++;
            if ((c > 0.5) == m) agree++;
          }
          // Expected coverage: the share of the pixel area that shows content of f, with 4×4
          // subsamples. Testing only the pixel center would quantize every edge to whole pixels
          // when the geometry is nearly axis-aligned at a scale near 1, and shift the centroid.
          final jx = diff(x, y, 1, 0), jy = diff(x, y, 0, 1);
          var inside = 0;
          for (var a = 0; a < 4; a++) {
            for (var b = 0; b < 4; b++) {
              final p = s + jx * ((a + 0.5) / 4 - 0.5) + jy * ((b + 0.5) / 4 - 0.5);
              if (f(p.x, p.y)) inside++;
            }
          }
          want = inside / 16;
        } else {
          want = expected!(s);
          if ((want - 0.5).abs() > 0.25) {
            n++;
            if ((c > 0.5) == (want > 0.5)) agree++;
          }
        }
        sx += c * (x + 0.5);
        sy += c * (y + 0.5);
        sw += c;
        ex += want * (x + 0.5);
        ey += want * (y + 0.5);
        ew += want;
        if (robust(inB, s) == true) decoy = math.max(decoy, c);
      }
    }
    expect(n, greaterThan(20), reason: '$what: too few samples to compare');
    expect(agree / n, greaterThanOrEqualTo(0.99), reason: '$what: agreement ${agree / n}');
    expect(sw, greaterThan(0), reason: '$what: no coverage');
    final centroidErr = math.sqrt(math.pow(sx / sw - ex / ew, 2) + math.pow(sy / sw - ey / ew, 2));
    expect(centroidErr, lessThanOrEqualTo(0.5), reason: '$what: centroid error $centroidErr');
    expect(decoy, lessThan(1 / 255), reason: '$what: coverage on decoy B $decoy');
  }

  for (final g1 in configs) {
    test('$g1 → G2', () async {
      final chain1 = GeometryChain.of(kAlignSource, g1.geometry.params);
      final out1 = chain1.outputSize;
      final view = ViewTransform(
        outputSize: ui.Size(out1.width * 1.0, out1.height * 1.0),
        displaySize: ui.Size(out1.width * 2.0, out1.height * 2.0),
      );
      // The user's path: content point in C → click position on the display → ViewTransform →
      // toCanonical.
      Vec2 click(Vec2 content) {
        final d = view.outputToDisplay(chain1.toOutput(content)!);
        return chain1.toCanonical(view.displayToOutput(d))!;
      }

      // Brush: drag straight along the vertical bar of A on the display, screen radius 10 px.
      final d0 = view.outputToDisplay(chain1.toOutput(const Vec2(48, 36))!);
      final d1 = view.outputToDisplay(chain1.toOutput(const Vec2(48, 74))!);
      final brushPts = [
        for (var i = 0; i <= 20; i++) chain1.toCanonical(view.displayToOutput(ui.Offset.lerp(d0, d1, i / 20)!))!,
      ];
      final sim = chain1.similarityAt(brushPts[10])!;
      final radius = 10 / (view.outputLengthToDisplay(1) * sim.scale);
      final brush = BrushComponent(
        id: const NodeId('c_brush'),
        strokes: [
          Stroke(id: const NodeId('s_brush'), radius: radius, hardness: 0.6, points: StrokePoints.fromVecs(brushPts)),
        ],
      );
      // Linear gradient: anchors at the top left and bottom left corner of A.
      final lin = LinearGradientComponent(
        id: const NodeId('c_lin'),
        start: click(const Vec2(40, 30)),
        end: click(const Vec2(40, 80)),
      );
      // Radial gradient centered on A, with radii and angle in C.
      final rad = RadialGradientComponent(
        id: const NodeId('c_rad'),
        center: click(const Vec2(52, 50)),
        rx: 18,
        ry: 9,
        rotation: 0.3,
        feather: 0.4,
      );
      // SAM and smart region: a click on A, in a document without retouch and in one with an
      // unrelated retouch stroke.
      final seed = click(const Vec2(47, 55));
      final docPlain = EditDocument(source: kAlignSource, geometry: g1.geometry);
      final docRetouch = docPlain.copyWith(retouch: unrelatedRetouch);
      final sam = await segment(docPlain, DocPurpose.samGuide, seed, 'c_sam');
      final smart = await segment(docPlain, DocPurpose.smartRegionGuide, seed, 'c_smart');
      final samR = await segment(docRetouch, DocPurpose.samGuide, seed, 'c_samR');
      final smartR = await segment(docRetouch, DocPurpose.smartRegionGuide, seed, 'c_smartR');
      // Clone: copy the center of B onto the clicked place on the horizontal bar of A.
      final target = click(const Vec2(66, 38));
      final clone = RetouchStack(
        layers: [
          RetouchLayer(
            id: const NodeId('r_clone'),
            strokes: [
              RetouchStroke(
                stroke: Stroke(
                  id: const NodeId('s_clone'),
                  radius: 5,
                  hardness: 0.9,
                  points: StrokePoints.fromVecs([target]),
                ),
                toolId: 'clone',
                toolVersion: 1,
                data: OffsetToolData(const Vec2(188, 110) - target),
              ),
            ],
          ),
        ],
      );

      LocalAdjustment local(String id, MaskComponent c) => LocalAdjustment(
        id: NodeId(id),
        components: [c],
        effect: ParamsEffect(LocalParamValues(const {'exposure': 1.0})),
      );
      final locals = [
        local('l_brush', brush),
        local('l_lin', lin),
        local('l_rad', rad),
        local('l_sam', sam),
        local('l_smart', smart),
      ];

      for (final (label, cfg) in [('G1', g1), ('G2', g1.g2)]) {
        final chain = GeometryChain.of(kAlignSource, cfg.geometry.params);
        final doc = EditDocument(source: kAlignSource, geometry: cfg.geometry, locals: locals);
        final docR = EditDocument(
          source: kAlignSource,
          geometry: cfg.geometry,
          retouch: unrelatedRetouch,
          locals: [local('l_samR', samR), local('l_smartR', smartR)],
        );
        final shownAt = await renderShown(shaders, images, EditDocument(source: kAlignSource, geometry: cfg.geometry));
        final where = '$cfg ($label)';

        await checkCoverage(
          'brush $where',
          doc,
          const NodeId('l_brush'),
          shownAt,
          chain,
          expected: (s) => tip(distToPolyline(s, brushPts), radius, 0.6),
        );
        for (final (id, d) in [('l_sam', doc), ('l_smart', doc), ('l_samR', docR), ('l_smartR', docR)]) {
          await checkCoverage('$id $where', d, NodeId(id), shownAt, chain, f: inA);
        }

        // Linear gradient: the t = 0.5 contour is a straight line through the midpoint of the
        // forward-mapped anchors.
        {
          final r = await render(doc, DocPurpose.maskView, mask: const NodeId('l_lin'));
          final cov = await readRgba(r.image);
          final pts = isoPoints(cov, r.image.width, r.image.height);
          r.dispose();
          expect(pts.length, greaterThan(10), reason: 'linear $where');
          final (m, dir, resid) = fitLine(pts);
          expect(resid, lessThan(0.5), reason: 'linear $where: line residual $resid');
          final mid = (chain.toOutput(lin.start)! + chain.toOutput(lin.end)!) * 0.5;
          final off = mid - m;
          final dist = (off.x * dir.y - off.y * dir.x).abs();
          expect(dist, lessThan(0.5), reason: 'linear $where: midpoint is $dist from the contour');
        }

        // Radial gradient: the axis ratio equals the stored value and the center is at the
        // forward-mapped place.
        {
          final r = await render(doc, DocPurpose.maskView, mask: const NodeId('l_rad'));
          final cov = await readRgba(r.image);
          final pts = isoPoints(cov, r.image.width, r.image.height);
          r.dispose();
          final c = chain.toOutput(rad.center)!;
          final (center, ratio) = fitEllipse(pts, c);
          expect(center.distanceTo(c), lessThanOrEqualTo(0.5), reason: 'radial $where: center');
          expect(
            (ratio - rad.ry / rad.rx).abs() / (rad.ry / rad.rx),
            lessThanOrEqualTo(0.02),
            reason: 'radial $where: axis ratio $ratio',
          );
        }

        // Clone: the clicked place shows the content of B.
        {
          final r = await render(
            EditDocument(source: kAlignSource, geometry: cfg.geometry, retouch: clone),
            DocPurpose.viewport,
          );
          final px = await readRgba(r.image);
          final o = chain.toOutput(target)!;
          final i = o.y.floor() * r.image.width + o.x.floor();
          r.dispose();
          final shown = decode(px, i);
          final want = const Vec2(188, 110) + (chain.toCanonical(Vec2(o.x.floor() + 0.5, o.y.floor() + 0.5))! - target);
          expect(shown.distanceTo(want), lessThanOrEqualTo(1.5), reason: 'clone $where: shows $shown, expected $want');
        }
      }
    }, timeout: const Timeout(Duration(minutes: 2)));
  }
}
