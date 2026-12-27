// Consistency of preview and export. Also runs on Windows and Android:
//   flutter run test/render/v2/consistency_test.dart -d windows
//   flutter run test/render/v2/consistency_test.dart -d <android device>
//
// - Structure: the manifests of one document for viewport, export, thumbnail, histogram,
//   colorPicker and aiInput are identical except for the LOD, the executed nodes match the
//   manifest, and a tap only cuts off the end. A missing shader fails the whole render with
//   ShaderNotReady and does not skip a pass. All tests here include the two sample documents with
//   history restore (historyRestoreDocs).
// - Same LOD: with the same source (including demosaic quality), document and LOD, 8-bit pixels of
//   export and viewport have |Δ| ≤ 1 in ≥ 99.99% and max |Δ| ≤ 2. Render nodes sample only with
//   none / low, so this holds on Impeller too.
// - Across LODs: the viewport at LOD k (1..3) against the L0 export after box downsampling by 2^k.
//   Without grain, sharpen and denoise: luma PSNR ≥ 38 dB, ΔE00 mean ≤ 1.0 and p99 ≤ 5.0, phase
//   correlation shift ≤ 0.25 LOD pixels (the crop is rounded only at L0). With them, statistics are
//   compared: noise within ±20% and edge steepness within ±10% for denoise, both within ±10% for
//   sharpen (radius scaled by LOD) and grain (footprint average of the L0 noise field).

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/image_metrics.dart';
import '../../helpers/render_helpers.dart';

const int kW = 768, kH = 512;

Future<Rgba8> readback(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
  return Rgba8(bd!.buffer.asUint8List(), image.width, image.height);
}

(double, int) sameLod(Rgba8 a, Rgba8 b) {
  expect((a.w, a.h), (b.w, b.h));
  var ok = 0, maxD = 0;
  final n = a.w * a.h;
  for (var i = 0; i < n; i++) {
    var d = 0;
    for (var c = 0; c < 4; c++) {
      d = math.max(d, (a.px[i * 4 + c] - b.px[i * 4 + c]).abs());
    }
    if (d <= 1) ok++;
    maxD = math.max(maxD, d);
  }
  return (ok / n, maxD);
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  late ui.Image noisyImage;
  late CanonicalSource source;
  final docs = sampleDocs(kW, kH);
  // Add the two documents with history restore.
  final all = {...docs, ...historyRestoreDocs(kW, kH)};

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(kW, kH);
    noisyImage = await photoLikeSource(kW, kH, sensorNoise: 8);
    source = CanonicalSource(image, sourceOf(kW, kH));
    // Test the sample document that uses refine with edge-aware refinement on. The app keeps it
    // off.
    DocGraphBuilder.debugEdgeRefine = true;
  });

  tearDownAll(() {
    image.dispose();
    noisyImage.dispose();
    DocGraphBuilder.debugEdgeRefine = false;
  });

  Future<DocRenderResult> render(
    EditDocument doc,
    DocPurpose purpose, {
    int? lod,
    int? debugLod,
    NodeId? mask,
    ShaderRegistry? registry,
    CanonicalSource? src,
  }) => DocRenderExecutor(registry ?? shaders).render(
    DocRenderRequest(
      document: doc,
      purpose: purpose,
      source: src ?? source,
      outputLod: lod,
      debugOutputLod: debugLod,
      maskLocal: mask,
    ),
  );

  group('structure', () {
    const fullPurposes = [
      DocPurpose.viewport,
      DocPurpose.export,
      DocPurpose.thumbnail,
      DocPurpose.histogram,
      DocPurpose.colorPicker,
      DocPurpose.aiInput,
    ];

    test('manifests of one document for the 6 full purposes are identical except for the LOD', () {
      for (final e in all.entries) {
        final base = DocRenderExecutor.plan(e.value, DocPurpose.viewport);
        for (final p in fullPurposes) {
          expect(DocRenderExecutor.plan(e.value, p).sameGraphAs(base), isTrue, reason: '${e.key} / $p');
        }
      }
    });

    test('every node kind occurs in some document', () {
      final kinds = {
        for (final d in docs.values)
          for (final n in DocRenderExecutor.plan(d, DocPurpose.viewport).nodes) n.kind,
      };
      // The sample documents have no history restore: add one.
      expect(kinds, DocNodeKind.values.toSet().difference({DocNodeKind.historyApply}));
      final everything = docs['everything']!;
      final restore = LocalAdjustment(
        id: const NodeId('l_restore'),
        components: everything.locals.firstWhere((l) => l.components.isNotEmpty).components,
        effect: HistoryRestoreEffect(everything.snapshots.keys.first),
      );
      final plan = DocRenderExecutor.plan(everything.copyWith(locals: [...everything.locals, restore]), DocPurpose.viewport);
      expect(plan.nodes.map((n) => n.kind), contains(DocNodeKind.historyApply));
    });

    test('executed nodes match the manifest, and all purposes render the same manifest', () async {
      for (final name in ['everything', 'denoise', 'sharpen', 'restore', 'nested']) {
        final doc = all[name]!;
        final v = await render(doc, DocPurpose.viewport, lod: 2);
        final x = await render(doc, DocPurpose.export, debugLod: 2);
        final hst = await render(doc, DocPurpose.histogram);
        expect(v.manifest.sameGraphAs(DocRenderExecutor.plan(doc, DocPurpose.viewport)), isTrue);
        expect(x.manifest.sameGraphAs(v.manifest), isTrue, reason: name);
        expect(hst.manifest.sameGraphAs(v.manifest), isTrue, reason: name);
        expect(hst.manifest.outputLod, greaterThan(0));
        for (final r in [v, x, hst]) {
          r.dispose();
        }
      }
    });

    test('a tap only cuts off the end: the nodes of maskView and samGuide are a prefix of those of full', () {
      final doc = docs['everything']!;
      final full = DocRenderExecutor.plan(doc, DocPurpose.viewport).nodes;
      for (final l in doc.locals) {
        final m = DocRenderExecutor.plan(doc, DocPurpose.maskView, maskLocal: l.id).nodes;
        expect(full.sublist(0, m.length), m, reason: l.id.value);
        expect(m.last.kind, DocNodeKind.maskCompose);
      }
      final g = DocRenderExecutor.plan(doc, DocPurpose.samGuide).nodes;
      expect(full.sublist(0, g.length), g);
      expect(g.last.kind, DocNodeKind.retouchSegment);
      expect(g.any((n) => n.kind == DocNodeKind.geometryWarp), isFalse);
      // The mask view of a history restore also only cuts off the end.
      for (final name in ['restore', 'nested']) {
        final d = all[name]!;
        final f = DocRenderExecutor.plan(d, DocPurpose.viewport).nodes;
        for (final l in d.locals) {
          final m = DocRenderExecutor.plan(d, DocPurpose.maskView, maskLocal: l.id).nodes;
          expect(f.sublist(0, m.length), m, reason: '$name / ${l.id.value}');
          expect(m.last.kind, DocNodeKind.maskCompose);
        }
      }
    });

    test('a missing shader fails with ShaderNotReady and does not skip a pass', () async {
      for (final id in [ShaderId.geometryWarp, ShaderId.dabCoverage, ShaderId.localApply, ShaderId.retouchHeal]) {
        await expectLater(
          render(docs['everything']!, DocPurpose.viewport, lod: 2, registry: shaders.without({id})),
          throwsA(isA<ShaderNotReady>()),
          reason: id.asset,
        );
      }
      // A missing shader that is not used does not matter.
      final r = await render(docs['neutral']!, DocPurpose.viewport, lod: 2, registry: shaders.without({ShaderId.retouchHeal}));
      r.dispose();
    });

    test('the source identity includes the demosaic quality: PPG and AHD are two sources', () {
      final ahd = CanonicalSource(image, sourceOf(kW, kH));
      final ppg = CanonicalSource(
        image,
        sourceOf(kW, kH).copyWith(decoder: const SourceDecoder.libraw('0.22.0', Demosaic.ppg)),
      );
      expect(ahd.identity, isNot(ppg.identity));
    });
  });

  group('same LOD: export matches viewport', () {
    for (final name in all.keys) {
      test(name, () async {
        for (final k in [0, 2]) {
          final v = await render(all[name]!, DocPurpose.viewport, lod: k);
          final x = await render(all[name]!, DocPurpose.export, debugLod: k);
          final (ratio, maxD) = sameLod(await readback(v.image), await readback(x.image));
          v.dispose();
          x.dispose();
          expect(ratio, greaterThanOrEqualTo(0.9999), reason: '$name LOD $k: share $ratio');
          expect(maxD, lessThanOrEqualTo(2), reason: '$name LOD $k: max |Δ| $maxD');
        }
      }, timeout: const Timeout(Duration(minutes: 5)));
    }
  });

  group('across LODs', () {
    Future<(Rgba8, List<Rgba8>)> ladder(EditDocument doc, {CanonicalSource? src}) async {
      final l0 = await render(doc, DocPurpose.export, src: src);
      final ref = await readback(l0.image);
      l0.dispose();
      final out = <Rgba8>[];
      for (final k in [1, 2, 3]) {
        final r = await render(doc, DocPurpose.viewport, lod: k, src: src);
        out.add(await readback(r.image));
        r.dispose();
      }
      return (ref, out);
    }

    /// Crops the result at LOD k and the box-downsampled L0 result to a common size (LOD k rounds
    /// up, downsampling rounds down).
    (Rgba8, Rgba8) pair(Rgba8 ref, Rgba8 lod, int k) {
      final down = boxDownsample(ref, 1 << k);
      final w = math.min(down.w, lod.w), h = math.min(down.h, lod.h);
      return (down.crop(0, 0, w, h), lod.crop(0, 0, w, h));
    }

    // The two documents with history restore sharpen (and their snapshots denoise), and still meet
    // these limits on this source.
    for (final name in [...crossLodDocs, 'restore', 'nested']) {
      test('$name: PSNR ≥ 38 dB, ΔE00 mean ≤ 1.0 and p99 ≤ 5.0, shift ≤ 0.25 LOD pixels', () async {
        final (ref, lods) = await ladder(all[name]!);
        for (var i = 0; i < lods.length; i++) {
          final k = i + 1;
          final (a, b) = pair(ref, lods[i], k);
          final psnr = psnrLuma(a, b);
          final de = deltaE00Stats(a, b);
          final s = phaseCorrelation(a, b);
          final shift = math.max(s.dx.abs(), s.dy.abs());
          // ignore: avoid_print
          print('$name k=$k: PSNR ${psnr.toStringAsFixed(1)}, ΔE00 ${de.mean.toStringAsFixed(2)} /'
              ' ${de.p99.toStringAsFixed(2)}, shift ${shift.toStringAsFixed(3)}');
          expect(psnr, greaterThanOrEqualTo(38), reason: '$name k=$k PSNR $psnr');
          expect(de.mean, lessThanOrEqualTo(1.0), reason: '$name k=$k ΔE00 mean ${de.mean}');
          expect(de.p99, lessThanOrEqualTo(5.0), reason: '$name k=$k ΔE00 p99 ${de.p99}');
          expect(shift, lessThanOrEqualTo(0.25), reason: '$name k=$k shift $shift');
        }
      }, timeout: const Timeout(Duration(minutes: 5)));
    }

    for (final (name, noiseTol, edgeTol) in [('denoise', 0.20, 0.10), ('sharpen', 0.10, 0.10), ('grain', 0.10, 0.10)]) {
      test('$name: noise ±${(noiseTol * 100).round()}%, edge steepness ±${(edgeTol * 100).round()}%', () async {
        // Measure denoise on a source with per-pixel noise. On coarse LODs, band-limited texture
        // looks like noise and would be removed.
        final src = name == 'denoise' ? CanonicalSource(noisyImage, sourceOf(kW, kH)) : null;
        final (ref, lods) = await ladder(docs[name]!, src: src);
        for (var i = 0; i < lods.length; i++) {
          final k = i + 1;
          final (a, b) = pair(ref, lods[i], k);
          final noise = highPassStd(b) / highPassStd(a);
          final edge = edgeSteepness(b) / edgeSteepness(a);
          // ignore: avoid_print
          print('$name k=$k: noise ratio ${noise.toStringAsFixed(3)}, edge steepness ratio ${edge.toStringAsFixed(3)}');
          expect((noise - 1).abs(), lessThanOrEqualTo(noiseTol), reason: '$name k=$k noise ratio $noise');
          expect((edge - 1).abs(), lessThanOrEqualTo(edgeTol), reason: '$name k=$k edge steepness ratio $edge');
        }
      }, timeout: const Timeout(Duration(minutes: 5)));
    }
  });
}
