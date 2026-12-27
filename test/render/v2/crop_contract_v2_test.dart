// Crop contract, rendered: annotations are stored in canonical space C and rendered by
// DocRenderExecutor (geometry_warp).
// - Pixel brush: screen click → ViewTransform → GeometryChain.toCanonical → retouch stroke (clone)
//   → viewport render. The dab lands on the click (≤ 1 px), and the forward mapping of the preview
//   returns to it. Covers orientations 0–3 × straighten {0°, 7.5°}, plus one case each with lens
//   and perspective.
// - Seed of SAM and smart region: the content clicked on screen is the content the seed points at
//   on the canonical guide (samGuide).
// - Raster selection: a half-resolution raster component in C covers the same content in the output
//   after the coverage warp.
// - Combined: a click on object A (fake segmenter) gives a mask that covers A and not the decoy B
//   at the mirrored place.
// - Half pixel: a raster of a single column stays a single column of value 255 in the output at
//   180°.
//
// The source is the 240×160 coordinate image of the alignment matrix.

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/geometry/view_transform.dart';
import 'package:lightkiln/core/models/lens_correction_params.dart';
import 'package:lightkiln/core/models/perspective_params.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/persistence/asset_store.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';

import '../../helpers/alignment_v2_helpers.dart';
import '../../helpers/render_helpers.dart';

const _barrel = LensCorrectionParams(distortionEnabled: true, distortionK1: -0.08);
const _keystone = PerspectiveParams(topLeftX: 0.08, topRightX: -0.08);

final class _Geo {
  final String name;
  final DocumentGeometry geometry;
  const _Geo(this.name, this.geometry);

  @override
  String toString() => name;
}

_Geo _orient(
  int q,
  double st, {
  LensCorrectionParams lens = LensCorrectionParams.neutral,
  PerspectiveParams persp = const PerspectiveParams(),
  String tag = '',
}) => _Geo(
  'o=$q${st != 0 ? ' st=$st' : ''}$tag',
  DocumentGeometry(
    lens: lens,
    perspective: persp,
    orient: OrientGeometry(quarterTurns: q, straighten: st),
  ),
);

/// Orientation 0–3 × straighten {0°, 7.5°}.
final _orientConfigs = [
  for (var q = 0; q < 4; q++)
    for (final st in [0.0, 7.5]) _orient(q, st),
];

/// One case each with lens and perspective, at orientations 1 and 3.
final _extraConfigs = [_orient(1, 7.5, lens: _barrel, tag: ' barrel'), _orient(3, 7.5, persp: _keystone, tag: ' trapezoid')];

const _clicks = [ui.Offset(0.25, 0.30), ui.Offset(0.70, 0.62)];

ViewTransform _viewOf(GeometryChain chain) {
  final out = chain.outputSize;
  return ViewTransform(
    outputSize: ui.Size(out.width * 1.0, out.height * 1.0),
    displaySize: ui.Size(out.width * 2.0, out.height * 2.0),
  );
}

RasterComponent _raster(String id, Uint8List mask, int w, int h, RasterFrame frame) => RasterComponent(
  id: NodeId(id),
  asset: AssetRef(MaskAsset(mask, w, h).id, w, h, mask),
  frame: frame,
  provenance: RasterProvenance(producer: 'test', seeds: const [], guideTap: 'retouched', guideMaxEdge: math.max(w, h)),
);

LocalAdjustment _local(String id, MaskComponent c) =>
    LocalAdjustment(id: NodeId(id), components: [c], effect: ParamsEffect(LocalParamValues(const {'exposure': 1.0})));

void main() {
  late ShaderRegistry shaders;
  late CoordImages images;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    images = await CoordImages.create();
  });

  tearDownAll(() => images.dispose());

  Future<Uint8List> rgba(EditDocument doc, DocPurpose p, {NodeId? mask}) async {
    final r = await renderAlign(shaders, images.coarse, doc, p, mask: mask);
    try {
      return await readRgba(r.image);
    } finally {
      r.dispose();
    }
  }

  /// C coordinates shown by every output pixel, decoded to subpixel precision.
  Future<Vec2 Function(int x, int y)> shownOf(EditDocument doc, int w) async {
    final at = await renderShown(shaders, images, doc);
    return (x, y) => at(y * w + x);
  }

  group('pixel brush: screen → ViewTransform → toCanonical → retouch stroke → viewport', () {
    for (final g in [..._orientConfigs, ..._extraConfigs]) {
      test('the dab lands on the click after release ($g)', () async {
        final chain = GeometryChain.of(kAlignSource, g.geometry.params);
        final view = _viewOf(chain);
        final out = chain.outputSize;
        final plain = EditDocument(source: kAlignSource, geometry: g.geometry);
        final before = await rgba(plain, DocPurpose.viewport);
        final bad = <String>[];
        for (final click in _clicks) {
          final screen = view.outputNormToDisplay(click);
          final c = chain.toCanonical(view.displayToOutput(screen))!;
          // Preview: the forward mapping of the landing point returns to the click.
          final preview = view.outputToDisplay(chain.toOutput(c)!);
          // Clone: the offset points toward the image center, so source and target both lie in the
          // linear region of the coordinate image and the difference is offset × coverage.
          final off = (const Vec2(kAlignW / 2, kAlignH / 2) - c) * 0.4;
          final doc = plain.copyWith(
            retouch: RetouchStack(
              layers: [
                RetouchLayer(
                  id: const NodeId('r'),
                  strokes: [
                    RetouchStroke(
                      stroke: Stroke(
                        id: const NodeId('s'),
                        radius: 3,
                        hardness: 0.9,
                        points: StrokePoints.fromVecs([c]),
                      ),
                      toolId: 'clone',
                      toolVersion: 1,
                      data: OffsetToolData(off),
                    ),
                  ],
                ),
              ],
            ),
          );
          final after = await rgba(doc, DocPurpose.viewport);
          var sx = 0.0, sy = 0.0, sw = 0.0;
          for (var y = 0; y < out.height; y++) {
            for (var x = 0; x < out.width; x++) {
              final i = (y * out.width + x) * 4;
              final d = ((after[i] - before[i]).abs() + (after[i + 1] - before[i + 1]).abs()).toDouble();
              sx += d * (x + 0.5);
              sy += d * (y + 0.5);
              sw += d;
            }
          }
          final want = view.displayToOutput(screen);
          final landed = sw == 0 ? null : Vec2(sx / sw, sy / sw);
          final err = landed == null ? double.infinity : landed.distanceTo(want);
          if (err > 1.0 || (preview - screen).distance > 1e-6) {
            bad.add('click $screen (output $want) → preview $preview, dab landed at $landed, error $err');
          }
        }
        expect(bad, isEmpty, reason: bad.join('\n'));
      });
    }
  });

  group('SAM and smart region', () {
    for (final g in [..._orientConfigs, ..._extraConfigs]) {
      test('seed: the content clicked on screen is the content the seed points at on the canonical guide ($g)', () async {
        final chain = GeometryChain.of(kAlignSource, g.geometry.params);
        final view = _viewOf(chain);
        final out = chain.outputSize;
        final doc = EditDocument(source: kAlignSource, geometry: g.geometry);
        final shown = await shownOf(doc, out.width);
        final gr = await renderAlign(shaders, images.coarse, doc, DocPurpose.samGuide);
        final guideFrame = gr.canonicalFrame!;
        final guide = await readRgba(gr.image);
        gr.dispose();
        final bad = <String>[];
        for (final click in _clicks) {
          // Click on the center of an output pixel, which shows exactly the coordinates decoded
          // there.
          final o = view.displayToOutput(view.outputNormToDisplay(click));
          final ox = o.x.floor(), oy = o.y.floor();
          final center = Vec2(ox + 0.5, oy + 0.5);
          final seed = chain.toCanonical(center)!;
          final displayed = shown(ox, oy);
          final (gx, gy) = guideFrame.pixelAt(seed)!;
          final atSeed = decode(guide, gy * guideFrame.width + gx);
          final want = Vec2(pixelCenter(seed.x.floor()), pixelCenter(seed.y.floor()));
          if (displayed.distanceTo(seed) > 0.25 || atSeed != want) {
            bad.add('output pixel ($ox, $oy) shows $displayed, seed $seed, the guide has $atSeed');
          }
        }
        expect(bad, isEmpty, reason: bad.join('\n'));
      });

      test('a raster selection covers the same content in the output after the coverage warp ($g)', () async {
        final chain = GeometryChain.of(kAlignSource, g.geometry.params);
        final out = chain.outputSize;
        // Half-resolution raster in C, covering C pixels [20, 80)×[16, 60).
        const bw = kAlignW ~/ 2, bh = kAlignH ~/ 2;
        bool inSel(double x, double y) => x >= 20 && x < 80 && y >= 16 && y < 60;
        final frame = RasterFrame.covering(kAlignW * 1.0, kAlignH * 1.0, bw, bh);
        final mask = Uint8List(bw * bh);
        for (var y = 0; y < bh; y++) {
          for (var x = 0; x < bw; x++) {
            final p = frame.centerOf(x, y);
            if (inSel(p.x, p.y)) mask[y * bw + x] = 255;
          }
        }
        final plain = EditDocument(source: kAlignSource, geometry: g.geometry);
        final doc = plain.copyWith(locals: [_local('l', _raster('c', mask, bw, bh, frame))]);
        final cov = await rgba(doc, DocPurpose.maskView, mask: const NodeId('l'));
        final shown = await shownOf(plain, out.width);
        var agree = 0, total = 0;
        for (var y = 0; y < out.height; y++) {
          for (var x = 0; x < out.width; x++) {
            if (chain.toCanonical(Vec2(x + 0.5, y + 0.5)) == null) continue;
            final m = robust(inSel, shown(x, y));
            if (m == null) continue;
            total++;
            if ((cov[(y * out.width + x) * 4 + 3] > 127) == m) agree++;
          }
        }
        expect(total, greaterThan(100));
        expect(agree / total, greaterThanOrEqualTo(0.99), reason: 'agreement $agree/$total');
      });
    }
  });

  group('combined: seed + fake segmenter, clicking A selects A and not the mirrored B', () {
    for (var q = 0; q < 4; q++) {
      final g = _orient(q, 0);
      test('the mask covers A after a click on A ($g)', () async {
        final chain = GeometryChain.of(kAlignSource, g.geometry.params);
        final view = _viewOf(chain);
        final out = chain.outputSize;
        final plain = EditDocument(source: kAlignSource, geometry: g.geometry);
        // The user clicks the middle of the vertical bar of A on screen.
        final screen = view.outputToDisplay(chain.toOutput(const Vec2(47.5, 60.5))!);
        final seed = chain.toCanonical(view.displayToOutput(screen))!;
        final seedOn = inA(seed.x, seed.y) ? 'A' : (inB(seed.x, seed.y) ? 'B' : 'background');
        final sam = await fakeSegment(shaders, images.coarse, plain, DocPurpose.samGuide, seed, 'c_sam');
        final cov = await rgba(
          plain.copyWith(locals: [_local('l', sam)]),
          DocPurpose.maskView,
          mask: const NodeId('l'),
        );
        final shown = await shownOf(plain, out.width);
        var aCovered = 0, aTotal = 0, outsideMasked = 0;
        for (var y = 0; y < out.height; y++) {
          for (var x = 0; x < out.width; x++) {
            final s = shown(x, y);
            final m = cov[(y * out.width + x) * 4 + 3] > 127;
            final a = robust(inA, s);
            if (a == true) {
              aTotal++;
              if (m) aCovered++;
            } else if (a == false && m) {
              outsideMasked++;
            }
          }
        }
        expect(
          seedOn == 'A' && aTotal > 100 && aCovered == aTotal && outsideMasked == 0,
          isTrue,
          reason: 'seed on $seedOn; covered inside A $aCovered/$aTotal; wrongly covered outside A $outsideMasked',
        );
      });
    }
  });

  group('pixel centers of raster selections', () {
    test('a raster of a single column stays a single column of value 255 when rotated by 180°', () async {
      const g = DocumentGeometry(orient: OrientGeometry(quarterTurns: 2));
      final mask = Uint8List(kAlignW * kAlignH);
      for (var y = 0; y < kAlignH; y++) {
        mask[y * kAlignW + 40] = 255;
      }
      final frame = RasterFrame.covering(kAlignW * 1.0, kAlignH * 1.0, kAlignW, kAlignH);
      final doc = EditDocument(
        source: kAlignSource,
        geometry: g,
        locals: [_local('l', _raster('c', mask, kAlignW, kAlignH, frame))],
      );
      final cov = await rgba(doc, DocPurpose.maskView, mask: const NodeId('l'));
      const y = kAlignH ~/ 2;
      // C column 40 → output column 240 − 1 − 40 = 199.
      final row = [for (var x = 197; x <= 201; x++) cov[(y * kAlignW + x) * 4 + 3]];
      // Allow ±1 / 255 per value: GPU bilinear sampling has fixed-point subtexel precision, so a
      // neighbor gets a weight of 1/256 when the coordinate is slightly below the texel center. A
      // real half-pixel error would split the column into about 128 / 127 and still fail.
      const want = [0, 0, 255, 0, 0];
      for (var i = 0; i < want.length; i++) {
        expect((row[i] - want[i]).abs(), lessThanOrEqualTo(1), reason: 'coverage of output columns 197..201: $row');
      }
    });
  });
}
