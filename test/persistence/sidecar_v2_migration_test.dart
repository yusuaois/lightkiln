// Migration from v1 to v2, on 28 handwritten v1 fixtures (test/fixtures/sidecar_v1/, source
// 1200×800). sidecar_v2_io_test.dart covers the parts that go through files (backup, unknown
// entries, failed reads).
//
// The migration must keep the positions that the v1 pipeline rendered. Isolines of gradients,
// points and radii of the local brush, pixel marks (with a lens) and the resampling of
// lensCorrected rasters are compared with the positions of the v1 pipeline, taken from a
// GeometryChain built from the v1 geometry parameters. One group compares with the v1 golden
// samples directly.

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show Rect;

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/persistence/codec_v2/codec_v2.dart';
import 'package:lightkiln/persistence/migrations/v1_to_v2.dart';
import 'package:lightkiln/persistence/sidecar_envelope.dart';

import '../helpers/sidecar_v2_helpers.dart';

/// t of a linear gradient in v1, in output uv space (maskAlphaLinear of `develop_mask.frag` without
/// the smoothstep).
double _v1LinearT(Map m, Vec2 uv) {
  final s = Vec2((m['startX'] as num).toDouble(), (m['startY'] as num).toDouble());
  final e = Vec2((m['endX'] as num).toDouble(), (m['endY'] as num).toDouble());
  final d = e - s;
  return (uv - s).dot(d) / d.dot(d);
}

/// d of a radial gradient in v1 (the quadratic form of `maskAlphaRadial`).
double _v1RadialD(Map m, Vec2 uv) {
  final c = Vec2((m['centerX'] as num).toDouble(), (m['centerY'] as num).toDouble());
  final th = (m['rotation'] as num).toDouble();
  final rx = (m['radiusX'] as num).toDouble(), ry = (m['radiusY'] as num).toDouble();
  final l = uv - c;
  final cs = math.cos(-th), sn = math.sin(-th);
  final lx = cs * l.x - sn * l.y, ly = sn * l.x + cs * l.y;
  return lx * lx / (rx * rx) + ly * ly / (ry * ry);
}

/// Evaluation in v2: in output space, with the anchors mapped forward by GeometryChain.
double _v2LinearT(LinearGradientComponent g, GeometryChain chain, Vec2 px) {
  final s = chain.toOutput(g.start)!, e = chain.toOutput(g.end)!;
  final d = e - s;
  return (px - s).dot(d) / d.dot(d);
}

double _v2RadialD(RadialGradientComponent g, GeometryChain chain, Vec2 px) {
  final c = chain.toOutput(g.center)!;
  final sim = chain.similarityAt(g.center)!;
  final rx = sim.scale * g.rx, ry = sim.scale * g.ry;
  final th = sim.mapAngle(g.rotation);
  final l = px - c;
  final cs = math.cos(-th), sn = math.sin(-th);
  final lx = cs * l.x - sn * l.y, ly = sn * l.x + cs * l.y;
  return lx * lx / (rx * rx) + ly * ly / (ry * ry);
}

/// Independent derivation of how the migration converts the tip of the v1 GPU path (see
/// `_blurredTip`): σ = 0.5·r·(1 − h), R' = r + 1.88σ, h' = (r − 1.88σ) / R'. With σ ≤ 0.5 px it is
/// a hard circle.
(double, double) _v1BlurredTip(double r, double h) {
  final sigma = 0.5 * r * (1 - h);
  if (sigma <= 0.5) return (r, 1.0);
  final half = 0.75 * math.sqrt(2 * math.pi) * sigma; // 1.5 / φ(0) / 2 · σ
  return (r + half, (r - half) / (r + half));
}

/// Median distance between neighboring targets of one v1 stroke (consecutive [marks] with this
/// [createdAt]), in S6 pixels of the 1200×800 image.
double? _medianMarkSpacing(List marks, Object? createdAt) {
  final pts = [
    for (final m in marks)
      if ((m as Map)['createdAt'] == createdAt)
        Vec2(((m['target'] as List)[0] as num) * 1200.0, ((m['target'] as List)[1] as num) * 800.0),
  ];
  if (pts.length < 2) return null;
  final d = [for (var i = 1; i < pts.length; i++) pts[i].distanceTo(pts[i - 1])]..sort();
  return d[d.length ~/ 2];
}

/// Falloff of the v2 brush tip.
double _v2Tip(double d, double radius, double hardness) {
  final a = radius * hardness;
  if (d <= a) return 1;
  if (d >= radius) return 0;
  final t = (d - a) / (radius - a);
  return 1 - t * t * (3 - 2 * t);
}

/// Standard normal distribution function, from a rational approximation of the error function
/// (error < 1.5e-7).
double _phi(double x) {
  final z = x.abs() / math.sqrt2;
  final t = 1 / (1 + 0.3275911 * z);
  final y = 1 -
      (((((1.061405429 * t - 1.453152027) * t) + 1.421413741) * t - 0.284496736) * t + 0.254829592) *
          t *
          math.exp(-z * z);
  return x >= 0 ? 0.5 * (1 + y) : 0.5 * (1 - y);
}

Iterable<Vec2> _grid(double w, double h, {int n = 9}) sync* {
  for (var i = 0; i <= n; i++) {
    for (var j = 0; j <= n; j++) {
      yield Vec2(w * (0.03 + 0.94 * i / n), h * (0.03 + 0.94 * j / n));
    }
  }
}

void main() {
  final names = v1FixtureNames();

  test('all 28 fixtures are there', () => expect(names, hasLength(28)));

  // ── M1 ──
  group('idempotent codec: encode(migrate(v1)) decoded and encoded again gives identical bytes', () {
    for (final name in names) {
      test(name, () {
        final bytes1 = SidecarV2Codec.toBytes(migrateFixture(name));
        final f2 = decodeV2Bytes(bytes1);
        final bytes2 = encodeV2Bytes(f2);
        expect(bytes2, bytes1);
        // Model round trip: decode(encode(doc)) == doc, with the same fingerprint.
        final f3 = decodeV2Bytes(bytes2);
        expect(f3.document, f2.document);
        expect(f3.document.fp, f2.document.fp);
        // The model returned by the migration equals the decoded one, and the migration is
        // deterministic.
        final model = migrateFixtureModel(name);
        expect(model.document, f2.document);
        expect(SidecarV2Codec.toBytes(migrateFixture(name)), bytes1);
        expect(f2.document.source, kFixtureSource);
        expect(jsonDecode(utf8.decode(bytes1))['version'], kSidecarV2Version);
      });
    }
  });

  // ---- Migrated content, kind by kind ----
  group('migrated content', () {
    test('global parameters, geometry, rating and flag are copied, and v1 orientation becomes quarterTurns', () {
      final f = migrateFixtureModel('global_tone');
      final v1 = v1FixtureJson('global_tone')['params'] as Map;
      expect(f.document.develop.exposure, v1['exposure']);
      expect(f.document.develop.temperature, v1['temperature']);
      expect(f.document.develop.curves.master.points.length, 4);
      expect(f.document.develop.hsl.hues[4], 20.0);

      final g = migrateFixtureModel('geom_flip_rot270').document.geometry;
      expect(g.orient, const OrientGeometry(quarterTurns: 3, straighten: -4, flipH: true));
      expect(g.crop, const CropBox(x: 0.05, y: 0.1, width: 0.8, height: 0.8));

      final lk = migrateFixtureModel('geom_lens_barrel_keystone').document.geometry;
      expect(lk.lens.distortionK1, -0.08);
      expect(lk.lens.vignettingK1, 0.3);
      expect(lk.perspective.topLeftX, 0.06);

      final m = migrateFixtureModel('minimal_keys');
      expect(m.document.develop.exposure, 0.5);
      expect(m.document.develop.contrast, 10.0);
      expect(m.document.geometry.orient.quarterTurns, 1);

      final t = migrateFixtureModel('tolerant_unknowns');
      expect((t.rating, t.flag.name), (3, 'pick'));
      expect(t.extras.keys['futureTopLevel'], {'note': 'kept verbatim'});
    });

    test('scale of a v1 distortion: positive values are used, 0 and negative count as absent, and the migrated file can be read back', () {
      SidecarV2 withScale(Object? scale) {
        final json = v1FixtureJson('geom_lens_barrel_keystone');
        ((json['params'] as Map)['lensCorrection'] as Map)['distortionScale'] = scale;
        return V1ToV2.toModel(json, kFixtureSource, const {});
      }

      expect(withScale(1.06).document.geometry.lens.distortionScale, 1.06);
      for (final bad in [0, -1.06]) {
        final f = withScale(bad);
        expect(f.document.geometry.lens.distortionScale, 1.0, reason: '$bad');
        expect(decodeV2Bytes(encodeV2Bytes(f)).document, f.document, reason: '$bad');
      }
    });

    test('global blacks change sign (v1 positive = darker, v2 positive = lighter, as in Lightroom), local blacks do not', () {
      // global_tone: v1 blacks of −15, which lightens the shadows in v1 → +15 in v2.
      final v1 = v1FixtureJson('global_tone')['params'] as Map;
      expect(v1['blacks'], -15.0);
      expect(migrateFixtureModel('global_tone').document.develop.blacks, 15.0);

      Map<String, dynamic> withBlacks(Object? global, double local) => {
        'version': 1,
        'params': {
          'blacks': ?global,
          'locals': [
            {
              'id': 'l1',
              'name': '',
              'params': {'blacks': local},
              'mask': {'type': 'linear', 'startX': 0.1, 'startY': 0.1, 'endX': 0.9, 'endY': 0.9},
              'enabled': true,
            },
          ],
        },
      };
      final doc = V1ToV2.toModel(withBlacks(40, 25), kFixtureSource, const {}).document;
      expect(doc.develop.blacks, -40.0);
      expect(doc.locals.single.isPlaceholder, isFalse, reason: '${doc.locals.single.unparsed}');
      final local = doc.locals.single.effect as ParamsEffect;
      expect(local.params.valueOf('blacks', neutral: 0), 25.0);
      // 0 and a missing value stay 0 and are not written as −0.0.
      for (final g in [0, null]) {
        final b = V1ToV2.toModel(withBlacks(g, 0), kFixtureSource, const {}).document.develop.blacks;
        expect(b, 0.0);
        expect(b.isNegative, isFalse);
      }
    });

    test('linear and radial gradients: the same isolines as v1, also with 270°, flip, straighten and crop', () {
      for (final crop in [
        null,
        {'x': 0.05, 'y': 0.1, 'width': 0.8, 'height': 0.8, 'orientation': 3, 'straighten': -4.0, 'flipH': true, 'flipV': false},
        {'x': 0.12, 'y': 0.08, 'width': 0.7, 'height': 0.75, 'orientation': 1, 'straighten': 7.5, 'flipH': false, 'flipV': true},
      ]) {
        final json = v1FixtureJson('local_linear_radial');
        if (crop != null) (json['params'] as Map)['crop'] = crop;
        final doc = V1ToV2.toModel(json, kFixtureSource, const {}).document;
        final chain = doc.chain;
        final ow = chain.outputSize.width.toDouble(), oh = chain.outputSize.height.toDouble();
        final v1Locals = (json['params'] as Map)['locals'] as List;
        for (var i = 0; i < v1Locals.length; i++) {
          final m = v1Locals[i]['mask'] as Map;
          final c = doc.locals[i].components.single;
          for (final px in _grid(ow, oh)) {
            final uv = Vec2(px.x / ow, px.y / oh);
            if (c is LinearGradientComponent) {
              expect(_v2LinearT(c, chain, px), closeTo(_v1LinearT(m, uv), 1e-9), reason: 'crop $crop, $px');
            } else {
              c as RadialGradientComponent;
              expect(c.feather, m['feather']);
              expect(c.inverted, m['inverted']);
              final want = _v1RadialD(m, uv);
              expect(_v2RadialD(c, chain, px), closeTo(want, 1e-9 * (1 + want)), reason: 'crop $crop, $px');
            }
          }
        }
      }
    });

    test('linear gradient under perspective: t at the anchors matches v1 (elsewhere it is an approximation)', () {
      final json = v1FixtureJson('local_gradients_geometry');
      final doc = V1ToV2.toModel(json, kFixtureSource, const {}).document;
      final chain = doc.chain;
      final ow = chain.outputSize.width.toDouble(), oh = chain.outputSize.height.toDouble();
      final m = ((json['params'] as Map)['locals'] as List)[0]['mask'] as Map;
      final g = doc.locals[0].components.single as LinearGradientComponent;
      final s = Vec2((m['startX'] as num) * ow, (m['startY'] as num) * oh);
      expect(chain.toOutput(g.start)!.distanceTo(s), lessThan(1e-6));
      expect(_v2LinearT(g, chain, s), closeTo(0, 1e-9));
    });

    test('local brush: points map through output space to their v1 positions, radius = r·outW, flow → opacity', () {
      for (final name in ['local_brush', 'local_brush_rot90']) {
        final json = v1FixtureJson(name);
        final doc = migrateFixtureModel(name).document;
        final chain = doc.chain;
        final ow = chain.outputSize.width.toDouble(), oh = chain.outputSize.height.toDouble();
        final v1Strokes = ((json['params'] as Map)['locals'] as List)[0]['mask']['strokes'] as List;
        final strokes = [
          for (final c in doc.locals.single.components) ...(c as BrushComponent).strokes,
        ];
        expect(strokes, hasLength(v1Strokes.length));
        for (var k = 0; k < strokes.length; k++) {
          final s = strokes[k], v = v1Strokes[k] as Map;
          final pts = v['points'] as List;
          expect(s.points.length, pts.length);
          for (var i = 0; i < pts.length; i++) {
            final want = Vec2((pts[i][0] as num) * ow, (pts[i][1] as num) * oh);
            // Stored as float32: rounding of about 6e-5 px at 1200 px.
            expect(chain.toOutput(s.points[i])!.distanceTo(want), lessThan(2e-3));
          }
          final sim = chain.similarityAt(s.points[s.points.length ~/ 2])!;
          // A v1 mask with only strokes used the GPU path (blurred circles), so the tip is
          // converted to the v2 falloff curve.
          final (rWant, hWant) = _v1BlurredTip((v['radius'] as num) * ow, (v['hardness'] as num).toDouble());
          expect(s.radius * sim.scale, closeTo(rWant, 1e-6));
          expect(s.hardness, closeTo(hWant, 1e-12));
          expect((s.flow, s.opacity), (1.0, v['flow']));
          expect(s.mode, StrokeMode.values.byName(v['erase'] == true ? 'erase' : 'paint'));
          expect(s.pressure, PressureMapping.none);
        }
      }
    });

    test('converting the tip of the v1 GPU path: the 0.5 isoline is at r, and the edge is within 0.04 of a circle with Gaussian blur', () {
      for (final h in [0.0, 0.2, 0.6, 0.8, 0.95]) {
        const r = 60.0;
        final sigma = 0.5 * r * (1 - h);
        final (rr, hh) = _v1BlurredTip(r, h);
        expect(_v2Tip(r, rr, hh), closeTo(0.5, 1e-12));
        // The v1 edge is about Φ((r − d) / σ) when r ≫ σ.
        for (var d = r - 2 * sigma; d <= r + 2 * sigma; d += sigma / 8) {
          expect(_v2Tip(d, rr, hh), closeTo(_phi((r - d) / sigma), 0.04), reason: 'h $h, d $d');
        }
      }
      // Clone, heal and history brush (smoothstep(h·r, r) in the shader) are converted for the
      // accumulated stroke, whose 0.5 isoline lies farther out than that of one mark.
      final clone = migrateFixtureModel('pixel_clone').document.retouch.layers.single.strokes.first as RetouchStroke;
      final v1Marks = ((v1FixtureJson('pixel_clone')['params'] as Map)['brushMarks'] as Map)['spot_removal'] as List;
      final v1 = v1Marks[0] as Map;
      final r1200 = (v1['radius'] as num) * 1200, h1 = (v1['hardness'] as num).toDouble();
      final (rWant, hWant, _) = v1StampStrokeTip(r1200.toDouble(), h1, _medianMarkSpacing(v1Marks, v1['createdAt']));
      expect(clone.stroke.radius, closeTo(rWant, 1e-9));
      expect(clone.stroke.hardness, closeTo(hWant, 1e-9));
      expect(rWant * (1 + hWant) / 2, greaterThan(r1200 * (1 + h1) / 2 + 0.5));
      // The tip of the CPU path (autoMask or a raster base) is not converted either.
      final auto = migrateFixtureModel('local_brush_automask').document.locals.single;
      final v1Auto = ((v1FixtureJson('local_brush_automask')['params'] as Map)['locals'] as List)[0]['mask']['strokes'][0] as Map;
      expect((auto.components.first as BrushComponent).strokes.single.hardness, v1Auto['hardness']);
    });

    test('a dodge or sponge stroke: the v2 tip matches the accumulated row of blurred v1 circles in the 0.5 position and slope of its cross section, with the ends trimmed', () {
      // Independent derivation of v1: a circle of radius r with a Gaussian blur of σ, integrated in
      // two dimensions on a 0.25 px grid.
      for (final (r, h, spacing) in [(20.0, 0.6, 3.0), (30.0, 0.4, 4.5), (12.0, 0.8, 1.8)]) {
        final sigma = 0.5 * r * (1 - h);
        final reach = r + 7 * sigma;
        const step = 0.25, table = 0.1;
        final g = <double>[];
        for (var rho = 0.0; rho <= reach + 1; rho += table) {
          var sum = 0.0;
          for (var y = -r + step / 2; y < r; y += step) {
            for (var x = -r + step / 2; x < r; x += step) {
              if (x * x + y * y > r * r) continue;
              final dx = x - rho;
              sum += math.exp(-(dx * dx + y * y) / (2 * sigma * sigma));
            }
          }
          g.add(sum * step * step / (2 * math.pi * sigma * sigma));
        }
        double gAt(double rho) {
          final i = rho / table;
          if (i >= g.length - 1) return 0;
          final k = i.floor();
          return g[k] + (g[k + 1] - g[k]) * (i - k);
        }

        double acc(double d) {
          var sum = 0.0;
          for (var k = 0; k < 16; k++) {
            var keep = 1.0;
            for (var t = (k + 0.5) / 16 * spacing - 40 * spacing; t < 40 * spacing; t += spacing) {
              keep *= 1 - gAt(math.sqrt(d * d + t * t));
            }
            sum += 1 - keep;
          }
          return sum / 16;
        }

        var d50 = 0.0;
        for (var d = 0.0; d < reach; d += 0.01) {
          if (acc(d) <= 0.5) {
            d50 = d;
            break;
          }
        }
        final slope = (acc(d50 - 0.2) - acc(d50 + 0.2)) / 0.4;
        // End: the 0.5 position beyond the last mark along the stroke, with marks on one side only.
        var e50 = 0.0;
        for (var x = 0.0; x < reach; x += 0.01) {
          var keep = 1.0;
          for (var t = 0.0; t < reach; t += spacing) {
            keep *= 1 - gAt(x + t);
          }
          if (1 - keep <= 0.5) {
            e50 = x;
            break;
          }
        }
        final (rr, hh, trim) = v1EffectStrokeTip(r, h, spacing);
        final mid = rr * (1 + hh) / 2;
        final v2Slope = 1.5 / (rr * (1 - hh));
        final why = 'r $r h $h spacing $spacing: v1 d50 $d50 slope $slope end $e50, v2 midpoint $mid slope $v2Slope trim $trim';
        expect(d50, greaterThan(r + 0.1 * sigma), reason: '$why (accumulation should move the 0.5 isoline outward)');
        expect((mid - d50).abs(), lessThan(0.25), reason: why);
        expect(v2Slope / slope, inInclusiveRange(0.9, 1.1), reason: why);
        // The round cap of v2 (radius = midpoint), drawn from the trimmed end, reaches the 0.5
        // position of the v1 end.
        expect((mid - trim - e50).abs(), lessThan(0.3), reason: why);
      }
      // A single mark is converted as one blurred circle, without trimming.
      final (r1, h1, t1) = v1EffectStrokeTip(20, 0.6, null);
      expect(t1, 0);
      final (rw, hw) = _v1BlurredTip(20, 0.6);
      expect(r1, closeTo(rw, 1e-9));
      expect(h1, closeTo(hw, 1e-9));
    });

    test('a clone, heal or history brush stroke: the v2 tip matches the accumulated row of v1 smoothstep marks in the 0.5 position and slope of its cross section, with the ends trimmed', () {
      // Independent derivation of v1 (spot_remove.frag, healing.frag, history_brush.frag): each
      // mark is mix(color, source, 1 − smoothstep(h·r, r, d)) with the same offset along the
      // stroke, so the original has the weight ∏(1 − gᵢ). The spacing is 0.15·r as in v1, with 16
      // phases and 40 marks on either side.
      double g(double rho, double r, double h) {
        if (h >= 0.999) return rho < r ? 1 : 0;
        if (rho <= h * r) return 1;
        if (rho >= r) return 0;
        final t = (rho - h * r) / (r - h * r);
        return 1 - t * t * (3 - 2 * t);
      }

      for (final (r, h) in [(30.0, 0.8), (21.6, 0.5), (14.4, 0.6), (40.0, 0.0), (24.0, 0.3)]) {
        final spacing = 0.15 * r;
        double acc(double d) {
          var sum = 0.0;
          for (var k = 0; k < 16; k++) {
            var keep = 1.0;
            for (var t = (k + 0.5) / 16 * spacing - 40 * spacing; t < 40 * spacing; t += spacing) {
              keep *= 1 - g(math.sqrt(d * d + t * t), r, h);
            }
            sum += 1 - keep;
          }
          return sum / 16;
        }

        var d50 = 0.0;
        for (var d = 0.0; d < r; d += 0.005) {
          if (acc(d) <= 0.5) {
            d50 = d;
            break;
          }
        }
        final slope = (acc(d50 - 0.2) - acc(d50 + 0.2)) / 0.4;
        var e50 = 0.0;
        for (var x = 0.0; x < r; x += 0.005) {
          var keep = 1.0;
          for (var t = 0.0; t < r; t += spacing) {
            keep *= 1 - g(x + t, r, h);
          }
          if (1 - keep <= 0.5) {
            e50 = x;
            break;
          }
        }
        final (rr, hh, trim) = v1StampStrokeTip(r, h, spacing);
        final mid = rr * (1 + hh) / 2;
        final v2Slope = 1.5 / (rr * (1 - hh));
        final single = r * (1 + h) / 2;
        final why = 'r $r h $h: v1 d50 $d50 slope $slope end $e50, v2 midpoint $mid slope $v2Slope trim $trim, midpoint of one mark $single';
        expect(d50, greaterThan(single + 0.05 * r * (1 - h)), reason: '$why (accumulation should move the 0.5 isoline outward)');
        expect((mid - d50).abs(), lessThan(0.15), reason: why);
        expect(v2Slope / slope, inInclusiveRange(0.85, 1.15), reason: why);
        expect((mid - trim - e50).abs(), lessThan(0.2), reason: why);
      }
      // A hard edge (step, no antialiasing) keeps the 0.5 isoline near r, with h' = 1 and no
      // trimming.
      final (rh, hh, th) = v1StampStrokeTip(30, 1.0, 4.5);
      expect(rh, closeTo(30, 0.3));
      expect((hh, th), (1.0, 0.0));
      // A single mark is unchanged.
      expect(v1StampStrokeTip(30, 0.8, null), (30.0, 0.8, 0.0));
    });

    test('local brush component: the raster base comes first, erasing after the base becomes a subtract component, autoMask → EdgeRefine', () {
      final sam = migrateFixtureModel('local_sam_source').document.locals.single;
      expect(sam.components[0], isA<RasterComponent>());
      final erase = sam.components[1] as BrushComponent;
      expect((erase.op, erase.strokes.single.mode), (MaskOp.subtract, StrokeMode.paint));

      final auto = migrateFixtureModel('local_brush_automask').document.locals.single;
      final refines = [for (final c in auto.components) (c as BrushComponent).refine];
      expect(refines, const [
        EdgeRefine(tolerance: 0.15, edgeStrength: 0.6),
        EdgeRefine(tolerance: 0.3, edgeStrength: 0.9),
        EdgeRefine(tolerance: 0.15, edgeStrength: 0.6),
      ]);
      expect(auto.components.every((c) => c.op == MaskOp.add), isTrue);

      // Strokes only: the erasing ones go directly into the first component, where they erase all
      // coverage before them.
      final brush = migrateFixtureModel('local_brush').document.locals.single;
      final only = brush.components.single as BrushComponent;
      expect(only.strokes.map((s) => s.mode).toList(), [
        StrokeMode.paint, StrokeMode.paint, StrokeMode.paint, StrokeMode.erase, StrokeMode.paint,
      ]);
      expect((brush.effect as ParamsEffect).params.values, {'exposure': 1.0, 'saturation': -30.0});
    });

    test('pixel marks with lens, keystone and 270° flip: points in C render to their v1 positions through the new chain', () {
      for (final name in ['pixel_clone', 'pixel_rot90', 'pixel_lens_keystone', 'pixel_mixed_order', 'everything']) {
        final json = v1FixtureJson(name);
        final doc = migrateFixtureModel(name).document;
        final chain = doc.chain;
        // Every v1 stroke (consecutive marks of a brush with the same createdAt), sorted by
        // createdAt.
        final marks = (json['params'] as Map)['brushMarks'] as Map;
        final v1Targets = <String, List<List<double>>>{};
        for (final id in ['spot_removal', 'healing', 'spot_heal', 'history_brush']) {
          for (final m in (marks[id] as List?) ?? const []) {
            final t = m['target'] as List? ?? [m['targetX'], m['targetY']];
            (v1Targets[m['createdAt'] as String] ??= []).add([
              (t[0] as num).toDouble(),
              (t[1] as num).toDouble(),
            ]);
          }
        }
        final layer = doc.retouch.layers.single;
        final keys = v1Targets.keys.toList()..sort();
        expect(layer.strokes, hasLength(keys.length), reason: name);
        for (var k = 0; k < keys.length; k++) {
          final rs = layer.strokes[k] as RetouchStroke;
          final s = rs.stroke;
          final want = [
            for (final t in v1Targets[keys[k]]!)
              chain.map(Vec2(t[0] * 1200, t[1] * 800), from: GeoSpace.lensCorrected, to: GeoSpace.output)!,
          ];
          final got = [for (final p in s.points.points) chain.toOutput(p)!];
          if (rs.toolId == 'spotHeal' || want.length < 3) {
            // Strokes without trimming: the points match one by one.
            expect(got.length, want.length, reason: '$name ${keys[k]}');
            for (var i = 0; i < want.length; i++) {
              expect(got[i].distanceTo(want[i]), lessThan(5e-3), reason: '$name ${keys[k]} #$i');
            }
            continue;
          }
          // Clone, heal and history brush are trimmed at both ends for the accumulated stroke
          // (v1StampStrokeTip): the points in between are a run of the v1 points, both ends lie on
          // the v1 polyline, and the trim is at most half the v1 radius.
          double toLine(Vec2 p) {
            var best = double.infinity;
            for (var i = 0; i + 1 < want.length; i++) {
              final a = want[i], ab = want[i + 1] - a;
              final l2 = ab.dot(ab);
              final t = l2 == 0 ? 0.0 : ((p - a).dot(ab) / l2).clamp(0.0, 1.0);
              best = math.min(best, (p - (a + ab * t)).length);
            }
            return best;
          }

          for (final p in got) {
            expect(toLine(p), lessThan(5e-3), reason: '$name ${keys[k]}: an end is not on the v1 polyline');
          }
          expect(got.length, greaterThanOrEqualTo(2), reason: '$name ${keys[k]}: shrunk to a point');
          if (got.length > 2) {
            final first = want.indexWhere((p) => p.distanceTo(got[1]) < 5e-3);
            expect(first, greaterThanOrEqualTo(1), reason: '$name ${keys[k]}');
            for (var i = 1; i < got.length - 1; i++) {
              expect(got[i].distanceTo(want[first + i - 1]), lessThan(5e-3), reason: '$name ${keys[k]} #$i');
            }
          }
          final rOut = s.radius * (chain.similarityAt(s.points[s.points.length ~/ 2])?.scale ?? 1);
          expect(got.first.distanceTo(want.first), lessThan(0.5 * rOut), reason: '$name ${keys[k]}: trim at the start');
          expect(got.last.distanceTo(want.last), lessThan(0.5 * rOut), reason: '$name ${keys[k]}: trim at the end');
        }
      }
    });

    test('clone and heal: offset = L⁻¹(source) − L⁻¹(target), and the radius is converted by the local scale of the lens', () {
      final json = v1FixtureJson('pixel_lens_keystone');
      final doc = migrateFixtureModel('pixel_lens_keystone').document;
      final chain = doc.chain;
      final first = (((json['params'] as Map)['brushMarks'] as Map)['spot_removal'] as List).first as Map;
      final rs = doc.retouch.layers.single.strokes.first as RetouchStroke;
      expect(rs.toolId, 'clone');
      Vec2 c(List l) => chain.map(
        Vec2((l[0] as num) * 1200, (l[1] as num) * 800),
        from: GeoSpace.lensCorrected,
        to: GeoSpace.canonical,
      )!;
      final want = c(first['source'] as List) - c(first['target'] as List);
      expect((rs.data as OffsetToolData).offset.distanceTo(want), lessThan(1e-9));
      final sim = chain.similarityAt(
        rs.stroke.points[rs.stroke.points.length ~/ 2],
        from: GeoSpace.canonical,
        to: GeoSpace.lensCorrected,
      )!;
      // The radius in S6 is converted for the accumulated stroke (v1StampStrokeTip) and then
      // divided by the local scale of the lens.
      final marks = ((json['params'] as Map)['brushMarks'] as Map)['spot_removal'] as List;
      final (rWant, _, _) = v1StampStrokeTip(
        (first['radius'] as num) * 1200.0,
        (first['hardness'] as num).toDouble(),
        _medianMarkSpacing(marks, first['createdAt']),
      );
      expect(rs.stroke.radius * sim.scale, closeTo(rWant, 1e-6));
      expect((rs.stroke.flow, rs.stroke.opacity), (1.0, 1.0));
    });

    test('spot heal: autoSource = pending; history brush: snapshotId = null (missing snapshot)', () {
      final spot = migrateFixtureModel('pixel_spot_heal').document.retouch.layers.single;
      // Two clicks, each with its own createdAt, and one stroke.
      expect(spot.strokes, hasLength(3));
      for (final s in spot.strokes.cast<RetouchStroke>()) {
        expect((s.toolId, s.data), ('spotHeal', SpotHealData.pending));
      }
      final hist = migrateFixtureModel('pixel_history_no_snapshot').document;
      final h = hist.retouch.layers.single.strokes.single as RetouchStroke;
      expect((h.toolId, (h.data as HistoryToolData).snapshotId), ('history', null));
      expect(hist.snapshots, isEmpty);
    });

    test('dodge and burn: grouped by (mode, range, strength) into local adjustments with a range component and an EV equivalent at middle gray; sponge → saturation', () {
      final db = migrateFixtureModel('pixel_dodge_burn').document.locals;
      expect([for (final l in db) l.presetId], ['dodge', 'burn', 'dodge']);
      // First group: two strokes of dodge / midtones / 0.5.
      final first = db[0];
      expect((first.components[0] as BrushComponent).strokes, hasLength(2));
      final range = first.components[1] as LuminanceRangeComponent;
      expect((range.op, range.curve), (MaskOp.intersect, const LumPresetCurve(LumPreset.midtones)));
      double lin(double c) => c <= 0.04045 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4).toDouble();
      double ev(LocalAdjustment l) => (l.effect as ParamsEffect).params.values['exposure']!;
      // Middle gray: dodge gives 0.5 + 0.5·s with s = 0.5 · 0.7.
      expect(math.pow(2, ev(first)) * lin(0.5), closeTo(lin(0.5 + 0.5 * 0.35), 1e-12));
      // burn / shadows / 0.4: 0.5 · (1 − 0.28).
      expect(math.pow(2, ev(db[1])) * lin(0.5), closeTo(lin(0.5 * 0.72), 1e-12));
      expect((db[1].components[1] as LuminanceRangeComponent).curve, const LumPresetCurve(LumPreset.shadows));
      expect(ev(db[2]), greaterThan(0));

      final sp = migrateFixtureModel('pixel_sponge').document.locals;
      expect([for (final l in sp) l.presetId], ['sponge', 'sponge']);
      expect([for (final l in sp) (l.effect as ParamsEffect).params.values], [
        {'saturation': 100.0},
        {'saturation': -100.0},
      ]);
      expect(sp.every((l) => l.components.single is BrushComponent), isTrue);
    });

    test('local adjustments from pixel brushes come before the v1 local adjustments, as v1 composited them first', () {
      final doc = migrateFixtureModel('everything').document;
      expect([for (final l in doc.locals) l.presetId], [
        'dodge', 'burn', 'dodge', 'sponge', 'sponge', null, null, null, null,
      ]);
    });

    test('a lensCorrected raster is resampled to C through L⁻¹, and the coverage of object A follows the content', () {
      final doc = migrateFixtureModel('local_sam_lenscorrected').document;
      final r = doc.locals.single.components.single as RasterComponent;
      expect(r.provenance!.guideTap, 'v1:lensCorrected');
      final chain = doc.chain;
      // Raster of the fixture: in S6, A = [180, 270) × [150, 420) ∪ [180, 420) × [340, 420).
      bool inA(Vec2 q) =>
          (q.x >= 180 && q.x < 270 && q.y >= 150 && q.y < 420) ||
          (q.x >= 180 && q.x < 420 && q.y >= 340 && q.y < 420);
      bool nearEdge(Vec2 q) => {
        for (var dx = -5; dx <= 5; dx += 5)
          for (var dy = -5; dy <= 5; dy += 5) inA(q + Vec2(dx.toDouble(), dy.toDouble())),
      }.length > 1;
      var checked = 0;
      for (var j = 0; j < r.frame.height; j += 3) {
        for (var i = 0; i < r.frame.width; i += 3) {
          final c = r.frame.centerOf(i, j);
          final s6 = chain.map(c, from: GeoSpace.canonical, to: GeoSpace.lensCorrected)!;
          if (nearEdge(s6)) continue;
          expect(r.asset.pixels[j * r.frame.width + i], inA(s6) ? 255 : 0, reason: '$c → $s6');
          checked++;
        }
      }
      expect(checked, greaterThan(20000));
      // The asset id is the content hash of the new raster and differs from the v1 id.
      final v1Id = (v1FixtureJson('local_sam_lenscorrected')['assets'] as Map).keys.single;
      expect(r.asset.id, isNot(v1Id));
      // A raster in source space is not resampled and keeps its asset.
      final src = migrateFixtureModel('local_sam_source').document.locals.single.components.first as RasterComponent;
      expect(src.asset.id, v1Id);
      expect(src.frame.extent, const Rect.fromLTWH(0, 0, 1200, 800));
    });
  });

  // ── M4 ──
  group('unknown entries in the model (sidecar_v2_io_test.dart covers writing them back)', () {
    test('unknown components, unknown effects and newer components in v2 are byte-identical after a round trip', () {
      final base = SidecarV2Codec.encodeEmbedded(migrateFixtureModel('local_linear_radial'), writer: kTestWriter);
      final locals = (base['document'] as Map)['locals'] as List;
      final future = {'id': 'c_future1', 'type': 'depthRange', 'v': 1, 'op': 'intersect', 'enabled': true, 'opacity': 0.5, 'hue': 0.3, 'nested': {'a': [1, 2, 3]}};
      final newer = {...(locals[0]['components'] as List)[0] as Map, 'v': 9, 'newField': true};
      (locals[0]['components'] as List).addAll([future, newer]);
      locals[1]['effect'] = {'type': 'curvesEffect', 'v': 1, 'curve': [0, 1]};
      final bytes = SidecarV2Codec.toBytes(base);

      final unknowns = <String>[];
      final f = decodeV2Bytes(bytes, unknowns: unknowns);
      final comps = f.document.locals[0].components;
      expect(comps[0], isA<LinearGradientComponent>());
      expect(comps[1], isA<UnknownComponent>());
      expect(comps[2], isA<UnknownComponent>());
      expect(f.document.locals[1].effect, isA<UnknownEffect>());
      expect(unknowns, hasLength(3));
      expect(encodeV2Bytes(f, writer: kTestWriter), bytes);
    });
  });

  // ── M5 ──
  test('placeholder for a lost raster: a v1 local adjustment with only a baseRaster exists after the migration and is marked v1RasterNotSaved', () {
    final f = migrateFixtureModel('local_missing_raster');
    final lost = f.document.locals[1];
    expect(lost.isPlaceholder, isFalse);
    expect(lost.name, '阶段 2 之前的 SAM（栅格从未保存）');
    expect((lost.effect as ParamsEffect).params.values, {'exposure': 1.5});
    final u = lost.components.single as UnknownComponent;
    expect(u.type, UnknownComponent.v1RasterNotSaved);
    expect(u.enabled, isFalse);

    // A raster whose asset is missing becomes a placeholder for a v2 raster component. It can be
    // decoded once the asset is found again, and its reference is kept verbatim.
    final missing = f.document.locals[0].components.single as UnknownComponent;
    expect((missing.type, missing.missingAsset), ('raster', true));
    expect(missing.raw['asset'], 'a_00000000000000000000000000000000');

    // The mark is still there after a round trip.
    final again = decodeV2Bytes(encodeV2Bytes(f)).document;
    final u2 = again.locals[1].components.single as UnknownComponent;
    expect(u2.type, UnknownComponent.v1RasterNotSaved);
    final m2 = again.locals[0].components.single as UnknownComponent;
    expect((m2.type, m2.missingAsset), ('raster', true));
  });

  // ── M6 ──
  group('old data renders where it does in the v1 golden samples', () {
    test('pixel marks with orientation = 1 (90°, straightened by 7.5°, off-center crop)', () {
      // pixel_rot90 has the same geometry as geom_rot90_straighten_crop, so the difference of their
      // golden samples is what the v1 pipeline rendered for the marks. The crop removes nearly all
      // of the two clone strokes (only a strip of the second remains), and mostly the dodge stroke
      // is visible.
      final doc = migrateFixtureModel('pixel_rot90').document;
      expect(doc.geometry.orient.quarterTurns, 1);
      _goldenFootprintCheck('pixel_rot90', 'geom_rot90_straighten_crop', doc, mirrorControl: true);
    });

    for (final name in ['pixel_clone', 'pixel_healing', 'pixel_dodge_burn']) {
      test('$name (no geometry; the control pixel_history_no_snapshot equals the neutral render)', () {
        _goldenFootprintCheck(
          name,
          'pixel_history_no_snapshot',
          migrateFixtureModel(name).document,
          // The healing brush keeps the color and brightness of the target, so the center of a dab
          // hardly changes in flat areas.
          centersMustChange: name != 'pixel_healing',
        );
      });
    }
  });

  test('the migration needs the source size, and fails as a whole when params has a wrong structure (invalidContent, as in v1)', () {
    expect(
      () => const V1ToV2().migrate(v1FixtureJson('global_tone'), const MigrationContext()),
      throwsStateError,
    );
    final bad = v1FixtureJson('global_tone')..['params'] = {'locals': 'not-a-list'};
    expect(() => V1ToV2.toModel(bad, kFixtureSource, const {}), throwsFormatException);
  });


}

/// Draws the migrated strokes (retouch layers and brush components) through the new chain as
/// circles in the output and compares them with the difference of two golden samples. Nearly all
/// changed pixels lie inside the circles, and v1 did change the center of every dab in the picture.
/// A counterexample must fail: with [mirrorControl] the positions mirrored through the center, as
/// v1 misplaced them at 90°, otherwise everything moved down by 3 radii.
void _goldenFootprintCheck(
  String withName,
  String withoutName,
  EditDocument doc, {
  bool mirrorControl = false,
  bool centersMustChange = true,
}) {
  img.Image load(String n) => img.decodePng(File('$kV1FixtureDir/golden/$n.png').readAsBytesSync())!;
  final a = load(withName), b = load(withoutName);
  final chain = doc.chain;
  expect((a.width, a.height), (chain.outputSize.width, chain.outputSize.height));
  final w = a.width, h = a.height;
  final changed = List<bool>.filled(w * h, false);
  var nChanged = 0;
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final p = a.getPixel(x, y), q = b.getPixel(x, y);
      final d = math.max((p.r - q.r).abs(), math.max((p.g - q.g).abs(), (p.b - q.b).abs()));
      if (d > 6) {
        changed[y * w + x] = true;
        nChanged++;
      }
    }
  }
  expect(nChanged, greaterThan(1000), reason: withName);

  final strokes = [
    for (final l in doc.retouch.layers)
      for (final s in l.strokes) (s as RetouchStroke).stroke,
    for (final l in doc.locals) ...(l.components.first as BrushComponent).strokes,
  ];
  final dabs = <(Vec2, double)>[
    for (final s in strokes)
      for (final c in s.points.points) (chain.toOutput(c)!, s.radius * chain.similarityAt(c)!.scale),
  ];

  double coverage(Vec2 Function(Vec2) place) {
    var inside = 0;
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        if (!changed[y * w + x]) continue;
        final q = Vec2(x + 0.5, y + 0.5);
        if (dabs.any((d) => place(d.$1).distanceTo(q) <= d.$2 + 2)) inside++;
      }
    }
    return inside / nChanged;
  }

  expect(coverage((c) => c), greaterThan(0.99), reason: withName);
  final center = Vec2(w / 2, h / 2);
  final rMax = dabs.map((d) => d.$2).reduce(math.max);
  expect(
    coverage((c) => mirrorControl ? center * 2 - c : c + Vec2(0, 3 * rMax)),
    lessThan(0.3),
    reason: '$withName: counterexample',
  );
  if (!centersMustChange) return;

  var visible = 0, hit = 0;
  for (final d in dabs) {
    final x = d.$1.x.floor(), y = d.$1.y.floor();
    if (x < 2 || y < 2 || x >= w - 2 || y >= h - 2) continue;
    visible++;
    if (changed[y * w + x]) hit++;
  }
  expect(visible, greaterThan(10), reason: withName);
  expect(hit / visible, greaterThan(0.9), reason: '$withName: share of dab centers that changed');
}
