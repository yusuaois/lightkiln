// Visual comparison of migrated documents. The v1 fixtures (test/fixtures/sidecar_v1/) are migrated
// to v2 documents, rendered with DocRenderExecutor (viewport, output LOD 0) and compared with
// golden images of the v1 renderer. That renderer is gone, so the values that the checks need from
// variant renders (differences, coverage, centroids, strength) are stored in
// test/fixtures/sidecar_v1/m2_reference/ (m2_reference.dart).
//
// Checks by content:
// - Global and geometry: mean ΔE00 ≤ 0.5 outside the edited areas (pixels changed by the items
//   below, dilated by 3 px).
// - Local brush, gradients, SAM raster: replace the effect with exposure +3, take the difference Δ
//   from the render without it and divide by the Δ of full coverage to get the coverage c. Pixels
//   with a small Δ or clipped highlights do not count. IoU of {c > 0.5} ≥ 0.98. A fixed threshold
//   on Δ would not work: for soft strokes with low opacity it falls on a flat part of the profile,
//   where ±1 moves the edge by several pixels.
// - Clone, heal, spot heal: with random noise as the source and every stroke rendered alone, the
//   centroids of the changed pixels differ by at most 1 px. Strokes cut by the crop frame are
//   measured without it.
// - Dodge / burn / sponge (migrated to local adjustments): IoU of the areas ≥ 0.9, and the peak
//   perceptual strength (|ΔL*| / |ΔC*|) at the calibration point is not above v1.
//
// Differences that are expected:
// - Defects of the v1 renderer that v2 must not show: colored patches from heal (95th percentile of
//   the Lab (a*, b*) distance to the colors around ≤ 15) and radial streaks from spot heal (at most
//   4 dark minima on a circle). The golden images themselves fail both checks (last test).
// - Auto Mask: v2 has only the color gate, so the rim differs. IoU ≥ 0.85, recall ≥ 0.95.
// - Grain: with a crop the noise field is on global output coordinates, so compare colors without
//   grain, and the grain strength as a ratio in [0.9, 1.35].
// - Corrected develop formulas (HSL weights, tone curve) change the global color. For fixtures that
//   use them (_auditChanges, from the document parameters) the color difference is only reported,
//   and the IoU limit is 0.96, because the base of the measurement changes too.
// - Lens vignetting is corrected in linear light. Both sides are compared without it
//   (removeEncodedVignette), so the geometry fixtures keep the global check.
//
// LIGHTKILN_M2_ONLY=<name,name> runs only these fixtures. LIGHTKILN_M2_OUT=<directory> writes a PNG "golden
// | new | difference ×4" for each fixture.

import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart' show CropBox, OrientGeometry;
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/models/grain_params.dart';
import 'package:lightkiln/core/registry/registry.dart' show BrushToolPreset;
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/services/export/sidecar_service.dart';

import '../../fixtures/sidecar_v1/golden_source.dart';
import '../../helpers/image_metrics.dart';
import '../../helpers/m2_helpers.dart';
import '../../helpers/m2_reference.dart';
import '../../helpers/render_helpers.dart';
import '../../helpers/sidecar_v2_helpers.dart';
import '../../helpers/vignette_reference.dart';

/// Limit for colored patches from heal: 95th percentile of the Lab (a*, b*) distance. Heal
/// transfers color from the source, so some distance is normal.
const double _g1Limit = 15;

/// Corrected develop formulas that change the global color of [doc] (see the file header). Unless
/// empty, the global color difference is reported and not checked.
List<String> _auditChanges(EditDocument doc) {
  final d = doc.develop;
  return [
    if (!d.hsl.isNeutral) 'HSL weighted by saturation',
    if (d.contrast != 0 || d.highlights != 0 || d.shadows != 0 || d.whites != 0 || d.blacks != 0)
      'tone curve',
  ];
}

/// Changes of sharpen and denoise that affect only high frequencies: the global color difference is
/// still checked, and the report mentions them.
List<String> _detailChanges(EditDocument doc) {
  final d = doc.develop;
  return [
    if (d.sharpenAmount > 0) 'sharpen',
    if (d.denoiseLuma > 0 || d.denoiseColor > 0) 'denoise',
  ];
}

/// Pixels of [plain], an image without grain, whose tone is between two zones of [grain].
List<bool> _betweenGrainZones(Rgba8 plain, GrainParams grain) => [
  for (var i = 0; i < plain.px.length; i += 4)
    for (final l in [0.299 * plain.px[i] + 0.587 * plain.px[i + 1] + 0.114 * plain.px[i + 2]])
      (l - grain.shadowThreshold).abs() < 11 || (l - grain.highlightThreshold).abs() < 11,
];

/// Puts a mask inside the window [rect] (x0, y0, x1, y1) back into the full image of [w]×[h], false
/// outside the window.
List<bool> _uncrop(List<bool> m, List<double> rect, int w, int h) {
  final x0 = rect[0].toInt(), y0 = rect[1].toInt(), x1 = rect[2].toInt(), y1 = rect[3].toInt();
  final out = List<bool>.filled(w * h, false);
  final rw = x1 - x0;
  for (var y = y0; y < y1; y++) {
    for (var x = x0; x < x1; x++) {
      out[y * w + x] = m[(y - y0) * rw + (x - x0)];
    }
  }
  return out;
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image source;
  late ui.Image noise;
  late ui.Image flat;
  late ui.Image gray;
  final outDir = Platform.environment['LIGHTKILN_M2_OUT'];

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    source = await goldenSourceImage();
    noise = await noiseSource();
    flat = await flatSource();
    gray = await graySource();
  });

  tearDownAll(() {
    source.dispose();
    noise.dispose();
    flat.dispose();
    gray.dispose();
  });

  Future<Rgba8> renderV2(EditDocument doc, {ui.Image? src}) async {
    // Spot heals migrated from v1 have no source yet and would be skipped. Search them first, as
    // SpotHealResolver does in the UI and export does itself, and draw the resolved document.
    final resolved = await DocRenderExecutor(shaders).resolvePendingSpotHeals(
      doc,
      CanonicalSource(src ?? source, kFixtureSource),
    );
    expect(resolved.notFound, isEmpty);
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(
        document: resolved.document,
        purpose: DocPurpose.viewport,
        source: CanonicalSource(src ?? source, kFixtureSource),
        outputLod: 0,
      ),
    );
    final out = await readback(r.image);
    r.dispose();
    return out;
  }

  // LIGHTKILN_M2_ONLY=<name,name> runs only these fixtures. On Windows flutter.bat goes through cmd,
  // where a --name regex cannot use |.
  final only = Platform.environment['LIGHTKILN_M2_ONLY']?.split(',').toSet();
  for (final name in v1FixtureNames()) {
    if (only != null && !only.contains(name)) continue;
    test(name, () async {
      final v1 = (await SidecarService.read(p.join(kV1FixtureDir, name)))!.params;
      final doc = migrateFixtureModel(name).document;
      final golden = loadGolden(name);
      final ref = M2Reference.load(name);
      final mine = await renderV2(doc);
      expect((mine.w, mine.h), (golden.w, golden.h), reason: 'output size');
      expect((ref.w, ref.h), (golden.w, golden.h), reason: 'size of reference data and golden image');
      final failures = <String>[];
      void check(Object? actual, Matcher m, {required String reason}) {
        if (!m.matches(actual, {})) failures.add(reason);
      }

      final w = golden.w, h = golden.h;
      final report = <String>[];
      List<bool>? edited;
      void addEdited(List<bool> m) => edited = edited == null ? m : union(edited!, m);

      // ---- Local brush, gradients, SAM: IoU of {c > 0.5} after recovering the coverage ----
      final v1Locals = m2V1Locals(v1);
      final v2Locals = [
        for (final l in doc.locals)
          if (!l.isPlaceholder && l.presetId == null) l,
      ];
      if (v1Locals.isNotEmpty) {
        // Only local adjustments: remove the pixel brushes on both sides, since heal, dodge and
        // others use different algorithms and would change the denominator of Δ. For v1, the
        // difference d1 between +3 EV and no local adjustments comes from the reference data.
        final plus3v2 = ParamsEffect(LocalParamValues(const {'exposure': 3.0}));
        final docBare = doc.copyWith(retouch: RetouchStack.empty, locals: v2Locals);
        final d1 = ref.u8('local.d1');
        final a2 = await renderV2(docBare.copyWith(locals: [for (final l in v2Locals) l.copyWith(effect: plus3v2)]));
        final b2 = await renderV2(docBare.copyWith(locals: const []));
        // Full coverage: a hard stroke with a very large radius.
        final full = await renderV2(
          docBare.copyWith(
            locals: [
              LocalAdjustment(
                id: const NodeId('l_full'),
                effect: plus3v2,
                components: [
                  BrushComponent(
                    id: const NodeId('c_full'),
                    strokes: [
                      Stroke(
                        id: const NodeId('s_full'),
                        radius: 1e5,
                        hardness: 1,
                        points: StrokePoints.fromVecs(const [Vec2(600, 400)]),
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ),
        );
        final d2 = maxDelta(a2, b2), df = maxDelta(full, b2);
        // Recovering the coverage needs the same base on both sides, so thin lines and textures
        // that are resampled differently (base differs by more than 6, from the reference data) do
        // not count.
        final baseMismatch = ref.mask('local.baseMismatch');
        final valid = [for (var i = 0; i < df.length; i++) df[i] >= 24 && !baseMismatch[i]];
        final m1 = [for (var i = 0; i < d1.length; i++) valid[i] && d1[i] > 0.5 * df[i]];
        final m2 = [for (var i = 0; i < d2.length; i++) valid[i] && d2[i] > 0.5 * df[i]];
        final autoMask = name.contains('automask');
        if (autoMask) {
          final r = recall(m1, m2, valid: valid);
          report.add('Auto Mask: share of the v1 area inside v2 ${r.toStringAsFixed(4)}');
          check(r, greaterThanOrEqualTo(0.95), reason: '$name: recall $r');
        }
        final u = iou(m1, m2, w, h, valid: valid);
        // Looser for Auto Mask and for fixtures whose global color is expected to change (see the
        // file header).
        final limit = autoMask ? 0.85 : (_auditChanges(doc).isEmpty ? 0.98 : 0.96);
        report.add('local coverage IoU ${u.toStringAsFixed(4)} (limit $limit)');
        check(u, greaterThanOrEqualTo(limit), reason: '$name: local coverage IoU $u < $limit');
        addEdited(dilate(union(threshold(d1, 2), threshold(d2, 2)), w, h, 3));
      } else {
        check(ref.has('local'), isFalse, reason: '$name: the reference data has local adjustments but the fixture does not (outdated reference data)');
      }

      // ---- Clone, heal, spot heal: footprint centroid of every stroke on a noise source, and colored patches ----
      final hasRetouch = m2RetouchIds.any((id) => (v1.brushMarks[id] ?? const []).isNotEmpty);
      if (hasRetouch) {
        // Renders every stroke alone, without other pixel brushes and local adjustments, and takes
        // its footprint on the noise source. See m2V1RetouchStrokes for the order. The v1 centroids
        // and the coverage of clone / heal footprints come from the reference data.
        final v1Strokes = m2V1RetouchStrokes(v1);
        final v2Strokes = m2V2RetouchStrokes(doc);
        check(
          v2Strokes.length,
          equals(v1Strokes.length),
          reason: '$name: number of strokes v1 ${v1Strokes.length} / v2 ${v2Strokes.length}',
        );
        final refStrokes = ref.at('retouch.strokes')! as List;
        check(refStrokes.length, equals(math.min(v1Strokes.length, v2Strokes.length)), reason: '$name: number of strokes in the reference data');
        final views = m2RetouchViews(v1, doc);
        final offs = <int, Rgba8>{};
        var worst = 0.0, checked = 0, uncropped = 0, clipped = 0;
        var worstTool = '';
        var worstIou = 1.0, minArea = double.infinity, maxArea = 0.0;
        var worstIouInfo = '';
        for (var i = 0; i < math.min(v1Strokes.length, v2Strokes.length); i++) {
          final (id, _) = v1Strokes[i];
          final (layer, s) = v2Strokes[i];
          if (id == 'history_brush') continue; // The snapshot is missing, so neither side has an effect.
          final sel = m2StrokeView(views, s.stroke);
          if (sel.outside) continue; // Stroke outside the output.
          final view = sel.view;
          if (view == null) {
            clipped++;
            continue;
          }
          final key = 'retouch.strokes.$i';
          if (!ref.has(key) || ref.number('$key.view') != view) {
            failures.add('$name: the reference data of stroke $i uses another geometry (outdated reference data)');
            continue;
          }
          final v2Doc = views[view].$2;
          final off2 = offs[view] ??= await renderV2(v2Doc, src: noise);
          final a2 = await renderV2(
            v2Doc.copyWith(
              retouch: RetouchStack(
                layers: [
                  layer.copyWith(strokes: [s]),
                ],
              ),
            ),
            src: noise,
          );
          final size = ref.numbers('$key.size');
          expect((a2.w, a2.h), (size[0].toInt(), size[1].toInt()), reason: '$name: output size without the crop frame');
          final win = sel.footprint!.inflate(4).intersect(ui.Rect.fromLTWH(0, 0, a2.w * 1.0, a2.h * 1.0));
          final rw = ref.numbers('$key.window');
          if ([win.left, win.top, win.right, win.bottom].indexed.any((e) => (e.$2 - rw[e.$1]).abs() > 1e-6)) {
            failures.add('$name: stroke $i was measured in another window than the reference data (outdated reference data)');
            continue;
          }
          final c = ref.numbers('$key.centroid');
          final c1 = (x: c[0], y: c[1], n: c[2].toInt());
          final c2 = centroid(threshold(maxDelta(a2, off2), 8), a2.w, win);
          checked++;
          if (view > 0) uncropped++;
          final e = math.sqrt(math.pow(c1.x - c2.x, 2) + math.pow(c1.y - c2.y, 2));
          if (e > worst) {
            worst = e;
            worstTool =
                '${s.toolId} n=${c1.n}/${c2.n}, v1 (${c1.x.toStringAsFixed(1)}, ${c1.y.toStringAsFixed(1)}) / v2 (${c2.x.toStringAsFixed(1)}, ${c2.y.toStringAsFixed(1)})';
          }

          // Width: IoU and area ratio of the clone / heal footprints {c > 0.5}. Both sides are
          // rendered as clone. Heal takes its color elsewhere, but the weight of each changed pixel
          // (1 − ∏(1 − gᵢ) accumulated per mark in v1, rasterized coverage in v2) is the same. On
          // the noise source c = ⟨A − T, S − T⟩ / |S − T|², where T is without the stroke, A has
          // the stroke as clone, and S has the same stroke with twice the radius and a hard edge,
          // so every pixel of the footprint shows the source. Pixels with a small |S − T| do not
          // count.
          if (id == 'spot_removal' || id == 'healing') {
            Future<Rgba8> v2Clone(Stroke st) => renderV2(
              v2Doc.copyWith(
                retouch: RetouchStack(
                  layers: [
                    layer.copyWith(
                      strokes: [RetouchStroke(stroke: st, toolId: 'clone', toolVersion: 1, data: s.data)],
                    ),
                  ],
                ),
              ),
              src: noise,
            );
            final rect = ref.numbers('$key.coverage.rect');
            final cov1 = (
              inside: _uncrop(ref.mask('$key.coverage.inside'), rect, a2.w, a2.h),
              valid: _uncrop(ref.mask('$key.coverage.valid'), rect, a2.w, a2.h),
            );
            final cov2 = stampCoverage(
              await v2Clone(s.stroke),
              await v2Clone(s.stroke.copyWith(radius: s.stroke.radius * 2, hardness: 1)),
              off2,
              win,
            );
            final valid = [for (var k = 0; k < cov1.valid.length; k++) cov1.valid[k] && cov2.valid[k]];
            final u = iou(cov1.inside, cov2.inside, a2.w, a2.h, valid: valid);
            var n1 = 0, n2 = 0;
            for (var k = 0; k < valid.length; k++) {
              if (!valid[k]) continue;
              if (cov1.inside[k]) n1++;
              if (cov2.inside[k]) n2++;
            }
            final area = n1 == 0 ? 0.0 : n2 / n1;
            if (u < worstIou) {
              worstIou = u;
              worstIouInfo = '${s.toolId}, area ratio v2 / v1 ${area.toStringAsFixed(3)}';
            }
            minArea = math.min(minArea, area);
            maxArea = math.max(maxArea, area);
          }
        }
        report.add(
          'retouch: $checked strokes, largest error of footprint centroids ${worst.toStringAsFixed(2)} px ($worstTool)'
          '${uncropped > 0 ? '; $uncropped of them cut by the crop frame and measured without it' : ''}'
          '${clipped > 0 ? '; $clipped strokes reach outside the source and are not compared' : ''}',
        );
        check(checked, greaterThan(0), reason: '$name: no retouch strokes to compare');
        check(worst, lessThanOrEqualTo(1.0), reason: '$name: retouch centroid error $worst px');
        if (maxArea > 0) {
          report.add(
            'clone / heal footprint {c > 0.5} IoU (smallest) ${worstIou.toStringAsFixed(3)} ($worstIouInfo),'
            ' area ratio ${minArea.toStringAsFixed(3)}–${maxArea.toStringAsFixed(3)}',
          );
          check(worstIou, greaterThanOrEqualTo(0.9), reason: '$name: clone / heal footprint IoU $worstIou');
          check(minArea, greaterThanOrEqualTo(0.9), reason: '$name: clone / heal footprint area ratio $minArea');
          check(maxArea, lessThanOrEqualTo(1.1), reason: '$name: clone / heal footprint area ratio $maxArea');
        }

        // Colored patches: look at the colors of healed areas on real content.
        final r2 = await renderV2(doc.copyWith(retouch: RetouchStack.empty));
        final changed = threshold(maxDelta(mine, r2), 6);
        var worstFc = 0.0;
        for (final (rect, s) in retouchWindows(doc)) {
          if (s.toolId != 'heal') continue;
          worstFc = math.max(worstFc, falseColor(mine, changed, rect));
        }
        if (worstFc > 0) report.add('largest color distance of healed areas from their surroundings (95th percentile) ${worstFc.toStringAsFixed(1)}');
        check(worstFc, lessThanOrEqualTo(_g1Limit), reason: '$name: colored patches $worstFc');
        // Difference between the golden image with and without retouch (reference data).
        final dr1 = ref.u8('retouch.goldenVsNoRetouch');
        addEdited(dilate(union(threshold(dr1, 2), threshold(maxDelta(mine, r2), 2)), w, h, 3));
      }

      // ---- Dodge / burn / sponge: expected changes ----
      final hasEffect = m2EffectIds.any((id) => (v1.brushMarks[id] ?? const []).isNotEmpty);
      if (hasEffect) {
        // The area is the footprint of the brush. It depends only on positions, radius and
        // hardness, not on strength or content, so compare the coverage directly.
        // - v1: the mask uses only target / radius / hardness, and the strength goes into the
        //   shader, whose effect is linear in the mask. The footprint is measured with a fixed
        //   strength on a flat source that does not clip: coverage = difference ÷ difference at
        //   full coverage (reference data: {c > 0.5}).
        // - v2: keep only the brush component of the preset local adjustment and read the coverage
        //   from maskView.
        //
        // Develop is neutral on both sides (only geometry stays), so that no tone curve bends the
        // linear relation. A v1 group has marks with the same mode, range and strength, which the
        // migration merges into one local adjustment. It is paired with the v2 local adjustment
        // that overlaps it most, and the IoU of {c > 0.5} is compared.
        final geom2 = EditDocument(source: doc.source, geometry: doc.geometry);
        final groups = m2EffectGroups(v1);
        final refGroups = ref.at('effects.groups')! as List;
        check(refGroups.length, equals(groups.length), reason: '$name: number of dodge / sponge groups in the reference data');
        final v2Masks = <List<bool>>[];
        for (final l in doc.locals.where((l) => l.presetId != null)) {
          final brushOnly = l.copyWith(
            components: [
              for (final c in l.components)
                if (c is BrushComponent) c,
            ],
          );
          final r = await DocRenderExecutor(shaders).render(
            DocRenderRequest(
              document: geom2.copyWith(locals: [brushOnly]),
              purpose: DocPurpose.maskView,
              source: CanonicalSource(flat, kFixtureSource),
              outputLod: 0,
              maskLocal: l.id,
            ),
          );
          final cov = await readback(r.image);
          r.dispose();
          v2Masks.add([for (var i = 0; i < w * h; i++) cov.px[i * 4 + 3] > 127]);
        }
        var u = 1.0;
        final perGroup = <String>[];
        for (var g = 0; g < math.min(groups.length, refGroups.length); g++) {
          final (id, marks) = groups[g];
          final key = 'effects.groups.$g';
          if (ref.at('$key.id') != id || ref.number('$key.marks') != marks.length) {
            failures.add('$name: dodge / sponge group $g does not match the reference data (outdated reference data)');
            continue;
          }
          final df = ref.number('$key.df').toInt();
          final m1 = ref.mask('$key.m1');
          var best = 0.0, bestK = -1;
          for (var k = 0; k < v2Masks.length; k++) {
            final v = iou(m1, v2Masks[k], w, h);
            if (v > best) (best, bestK) = (v, k);
          }
          u = math.min(u, best);
          perGroup.add('${best.toStringAsFixed(3)} (${marks.length} marks, difference at full coverage $df)');
          final dbg = Platform.environment['LIGHTKILN_M2_FOOTPRINT'];
          if (dbg != null) {
            final o = img.Image(width: w, height: h);
            for (var i = 0; i < w * h; i++) {
              final b = bestK >= 0 && v2Masks[bestK][i];
              o.setPixelRgba(i % w, i ~/ w, m1[i] ? 255 : 0, b ? 255 : 0, 0, 255);
            }
            Directory(dbg).createSync(recursive: true);
            File('$dbg/${name}_g${perGroup.length}.png').writeAsBytesSync(img.encodePng(o));
          }
        }
        // Strength, which must not exceed v1. Compared at the calibration points of the migration:
        // middle gray (sRGB 0.5) for dodge / burn and flat color with HSL saturation 0.5 for
        // sponge, with the original parameters of the document. Where strokes overlap, v1
        // accumulates and v2 is capped. The mean and the peak (99th percentile) in the area are
        // compared, with the perceptual change of v1 from the reference data.
        //
        // On real content it is only reported: the EV that matches at middle gray is stronger than
        // the screen / multiply of v1 in highlights and weaker in shadows, so the mean depends on
        // the content.
        final strength = <String>[];
        for (final id in m2EffectIds) {
          if ((v1.brushMarks[id] ?? const []).isEmpty) continue;
          final src = id == 'dodge_burn' ? gray : flat;
          final presets = id == 'dodge_burn'
              ? {BrushToolPreset.dodgeId, BrushToolPreset.burnId}
              : {BrushToolPreset.spongeId};
          final o2 = await renderV2(geom2, src: src);
          final r2 = await renderV2(
            geom2.copyWith(
              locals: [
                for (final l in doc.locals)
                  if (presets.contains(l.presetId)) l,
              ],
            ),
            src: src,
          );
          final changed1 = ref.mask('effects.strength.$id.changed');
          final e2 = maxDelta(r2, o2);
          final region = [for (var k = 0; k < e2.length; k++) changed1[k] || e2[k] > 2];
          final chroma = id == 'sponge';
          final (mean1, peak1) = m2StatsOf(ref.u16('effects.strength.$id.perceptual'), region);
          final (mean2, peak2) = perceptualStats(r2, o2, region, chroma: chroma);
          final unit = chroma ? '|ΔC*|' : '|ΔL*|';
          strength.add(
            '$id $unit peak v1 ${peak1.toStringAsFixed(1)} / v2 ${peak2.toStringAsFixed(1)},'
            ' mean ${mean1.toStringAsFixed(1)} / ${mean2.toStringAsFixed(1)}',
          );
          check(peak2, lessThanOrEqualTo(peak1 + 1), reason: '$name: $id peak strength $peak2 exceeds $peak1 of v1');
        }
        // Real content (report only).
        final noPreset = doc.copyWith(
          locals: [
            for (final l in doc.locals)
              if (l.presetId == null) l,
          ],
        );
        final dd1 = ref.u8('effects.goldenVsNoEffects');
        final dd2 = maxDelta(mine, await renderV2(noPreset));
        final (real1, _) = deltaStats(dd1, dd2, dd1);
        final (real2, _) = deltaStats(dd1, dd2, dd2);
        report.add(
          'dodge / burn / sponge (expected change): ${groups.length} groups, area IoU (smallest) ${u.toStringAsFixed(3)}'
          ' (${perGroup.join(', ')}); strength at the calibration points: ${strength.join('; ')}; mean difference on real content'
          ' v1 ${real1.toStringAsFixed(1)} / v2 ${real2.toStringAsFixed(1)} (report only)',
        );
        check(u, greaterThanOrEqualTo(0.9), reason: '$name: area IoU $u');
        addEdited(dilate(union(threshold(dd1, 2), threshold(dd2, 2)), w, h, 3));
      }

      // ---- Global and geometry ----
      if (v1.grain.amount > 0) {
        // Without a crop both sides generate the noise on the same L0 coordinates with the same
        // algorithm, so pixels can be compared. The v1 side is a whole image stored in
        // m2_reference. Tones between two grain zones do not count: v1 changed the size of the noise
        // from pixel to pixel there, and v2 mixes the noise of both zones.
        final uncropped1 = loadM2ReferenceImage(name, 'uncropped');
        final uncropped = doc.copyWith(
          geometry: doc.geometry.copyWith(orient: OrientGeometry.none, crop: CropBox.full),
        );
        final uncropped2 = await renderV2(uncropped);
        expect((uncropped2.w, uncropped2.h), (uncropped1.w, uncropped1.h), reason: 'output size without a crop');
        final between = _betweenGrainZones(
          await renderV2(uncropped.copyWith(develop: doc.develop.copyWith(grain: GrainParams.neutral))),
          doc.develop.grain,
        );
        expect(between.where((b) => b).length, lessThan(between.length ~/ 2), reason: '$name: pixels between two grain zones');
        final (_, deUncropped) = deltaEOutside(uncropped1, uncropped2, between);
        // With a crop the noise field is on output coordinates, so the pattern differs. The v1 crop
        // pass also softened the grain with FilterQuality.high (cubic). Only compare statistics.
        final ratio = highPassStd(mine) / highPassStd(golden);
        final off1 = loadM2ReferenceImage(name, 'no_grain');
        final off2 = await renderV2(
          doc.copyWith(develop: doc.develop.copyWith(grain: GrainParams.neutral)),
        );
        expect((off2.w, off2.h), (off1.w, off1.h), reason: 'output size without grain');
        final (deOffFull, deOff) = deltaEOutside(off1, off2, edited);
        report.add(
          'grain: ΔE00 without a crop ${deUncropped.toStringAsFixed(3)}; with a crop (expected change) ΔE00 without grain'
          ' ${deOff.toStringAsFixed(3)} (full resolution ${deOffFull.toStringAsFixed(3)}),'
          ' ratio of high-pass standard deviations ${ratio.toStringAsFixed(3)} (the cubic crop of v1 softened the grain)',
        );
        if (_auditChanges(doc).isEmpty) {
          check(deUncropped, lessThanOrEqualTo(0.5), reason: '$name: ΔE00 without a crop $deUncropped');
          check(deOff, lessThanOrEqualTo(0.5), reason: '$name: ΔE00 without grain $deOff');
        } else {
          report.add('(expected change: ${_auditChanges(doc).join(', ')}; both ΔE00 above are only reported)');
        }
        check(ratio, inInclusiveRange(0.9, 1.35), reason: '$name: grain strength ratio $ratio');
      } else {
        // Vignetting: compare both sides without it. Clipped pixels, which cannot be recovered from
        // the golden image, do not count.
        var reference = golden, compared = mine;
        var compareMask = edited;
        var vignette = '';
        final lens = doc.geometry.lens;
        if (lens.vignettingEnabled) {
          final (removed, clipped) = removeEncodedVignette(golden, doc);
          reference = removed;
          compared = await renderV2(
            doc.copyWith(geometry: doc.geometry.copyWith(lens: lens.copyWith(vignettingEnabled: false))),
          );
          compareMask = compareMask == null ? clipped : union(compareMask, clipped);
          vignette = 'without vignetting on both sides:';
        }
        final (deFull, de) = deltaEOutside(reference, compared, compareMask);
        final why = _auditChanges(doc);
        final values = '$vignette mean ΔE00 outside the edited areas ${de.toStringAsFixed(3)} (full resolution ${deFull.toStringAsFixed(3)})';
        if (why.isEmpty) {
          final detail = _detailChanges(doc);
          report.add("global / geometry${detail.isEmpty ? '' : ' (${detail.join(', ')}: only high frequencies, still checked)'}: $values");
          check(de, lessThanOrEqualTo(0.5), reason: '$name: mean ΔE00 $de');
        } else {
          report.add('global (expected change: ${why.join(', ')}; report only): $values');
        }
      }

      // ignore: avoid_print
      print('migration $name: ${report.join('; ')}');

      expect(failures, isEmpty, reason: failures.join('\n'));

      if (outDir != null) {
        // Golden image | new pipeline | difference ×4.
        final o = img.Image(width: w * 3, height: h);
        for (var y = 0; y < h; y++) {
          for (var x = 0; x < w; x++) {
            final i = (y * w + x) * 4;
            o.setPixelRgba(x, y, golden.px[i], golden.px[i + 1], golden.px[i + 2], 255);
            o.setPixelRgba(x + w, y, mine.px[i], mine.px[i + 1], mine.px[i + 2], 255);
            int d(int c) => math.min(255, (golden.px[i + c] - mine.px[i + c]).abs() * 4);
            o.setPixelRgba(x + 2 * w, y, d(0), d(1), d(2), 255);
          }
        }
        Directory(outDir).createSync(recursive: true);
        File('$outDir/$name.png').writeAsBytesSync(img.encodePng(o));
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  }

  test('the checks for colored patches and streaks detect the defects of the v1 renderer (the golden images fail them); the new pipeline has no streaks', () async {
    // Colored patches: golden image of pixel_healing. Changed pixels are those where the golden
    // image differs by more than 6 from the one without any brushes (reference data).
    final doc = migrateFixtureModel('pixel_healing').document;
    final golden = loadGolden('pixel_healing');
    final changed = threshold(M2Reference.load('pixel_healing').u8('goldenVsNoMarks'), 6);
    var g1 = 0.0;
    for (final (rect, _) in retouchWindows(doc)) {
      g1 = math.max(g1, falseColor(golden, changed, rect));
    }
    // ignore: avoid_print
    print('colored patches in the golden image: $g1');
    expect(g1, greaterThan(_g1Limit), reason: 'the golden image should have colored patches');

    // Streaks: pixel_spot_heal, where V-shaped strokes cross grid lines.
    final sdoc = migrateFixtureModel('pixel_spot_heal').document;
    final sGolden = loadGolden('pixel_spot_heal');
    final sMine = await renderV2(sdoc);
    final sChanged1 = threshold(M2Reference.load('pixel_spot_heal').u8('goldenVsNoMarks'), 6);
    final sChanged2 = threshold(maxDelta(sMine, await renderV2(sdoc.copyWith(retouch: RetouchStack.empty))), 6);
    var goldenMax = 0.0, mineMax = 0.0;
    for (final (rect, s) in retouchWindows(sdoc)) {
      if (s.toolId != 'spotHeal') continue;
      goldenMax = math.max(goldenMax, diagonalEnergy(sGolden, sChanged1, rect));
      mineMax = math.max(mineMax, diagonalEnergy(sMine, sChanged2, rect));
    }
    // ignore: avoid_print
    print('diagonal gradient energy: golden image ${goldenMax.toStringAsFixed(1)}, new pipeline ${mineMax.toStringAsFixed(1)}');
    expect(goldenMax, greaterThan(2 * mineMax), reason: 'the golden image should have radial streaks');
  }, timeout: const Timeout(Duration(minutes: 10)));
}
