// Keys of the render cache ([TileKeyer]). Invariant: the same key means bit-identical pixels.
// Conversely, a changed parameter that affects the render must change the key, or old content is
// shown.
//
// Field audit: changes every field of a document that uses all objects and fields, one at a time.
// The traversal is shared with the fingerprint audit (test/helpers/codec_field_audit.dart), so new
// codec fields are included automatically. For every change:
// - Fields that do not affect the render (`renderIrrelevant`: id, name, revision, …) must not
//   change a key.
// - Every other field must change at least one key, or be listed in [_inert] with the reason.
// - In both cases, tiles with unchanged keys must render bit-identical before and after, which is
//   checked by rendering. A normal run renders the first occurrence of each kind of field (object
//   kind + key name) and every change that leaves all keys as they were; E4PIX_FULL_KEY_AUDIT=1
//   renders every change.
// - A geometry field (lens, perspective, orientation, crop) must change all keys of the images
//   after warp.
//
// Locality: a brush or retouch stroke changes only the keys of the tiles it touches, and global
// develop settings do not change the keys of warp and masks. Tiles of a layer have distinct keys,
// and the identity of the source is a part of the key.
import 'dart:io' show Platform;
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/retouch_tools.dart';
import 'package:e4pix/persistence/codec_v2/codec_v2.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

import '../../helpers/codec_field_audit.dart';
import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

/// The grid of the audit document is 6000×4000; its source is a small proxy of it.
const int _pw = 750, _ph = 500;
const int _lod = 5;

/// Fields that may leave all keys unchanged (matched by path prefix or infix), with the reason.
/// Every field that is not here or in `renderIrrelevant` must be in a key.
///
/// These fields must also pass the render check of unchanged keys.
const _inert = <String, String>{
  'document.snapshots.h_snap2.': '没有被任何历史画笔引用的快照',
  '.output.': '导出阶段的参数（超分、格式……），不进渲染图',
};

String? _inertReason(List<Object> path) {
  final p = '${path.join('.')}.';
  for (final e in _inert.entries) {
    if (e.key.startsWith('.') ? p.contains(e.key) : p.startsWith(e.key)) return e.value;
  }
  return null;
}

Future<Uint8List> _pixels(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// Makes everything in the document take effect, as the audit document has disabled components and
/// a spot heal without a source, whose fields would not be rendered.
///
/// [forRender] also removes LUTs, because the test environment cannot load LUT files.
EditDocument _activate(EditDocument d, {bool forRender = false}) {
  MaskComponent on(MaskComponent c) => c.enabled || c is UnknownComponent ? c : c.withHeader(enabled: true);
  RetouchItem resolve(RetouchItem s) => s is RetouchStroke && s.data is SpotHealData && (s.data as SpotHealData).isPending
      ? RetouchStroke(
          stroke: s.stroke,
          toolId: s.toolId,
          toolVersion: s.toolVersion,
          data: const SpotHealData(offset: Vec2(60, -35)),
        )
      : s;
  return d.copyWith(
    develop: forRender ? d.develop.copyWith(lutNameA: '', lutNameB: '') : d.develop,
    locals: [
      for (final l in d.locals)
        l.isPlaceholder ? l : l.copyWith(enabled: true, components: [for (final c in l.components) on(c)]),
    ],
    retouch: RetouchStack(
      layers: [
        for (final l in d.retouch.layers)
          l.isPlaceholder ? l : l.copyWith(enabled: true, strokes: [for (final s in l.strokes) resolve(s)]),
      ],
      extras: d.retouch.extras,
    ),
  );
}

void main() {
  late ShaderRegistry shaders;
  late DocRenderExecutor ex;
  late ui.Image proxy;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    ex = DocRenderExecutor(shaders);
    proxy = await photoLikeSource(_pw, _ph);
    TileLayer.debugTileEdge = 40;
    TileLayer.debugSingleTileMaxEdge = 40;
  });
  tearDownAll(() {
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
    proxy.dispose();
  });

  DocRenderRequest req(EditDocument d, DocPurpose purpose, {int? lod, NodeId? mask}) => DocRenderRequest(
    document: d,
    purpose: purpose,
    source: CanonicalSource(proxy, d.source),
    outputLod: lod,
    maskLocal: mask,
  );

  /// Multiset of keys, without the entry names, which contain ids.
  List<int> bag(Map<String, int> keys) => keys.values.toList()..sort();

  /// Content keys of [d] in three groups, in the order of computing: every viewport tile (final
  /// result, after warp, each mask), the checkpoints in canonical space, and the mask view of each
  /// local adjustment.
  List<List<int> Function()> keyGroups(EditDocument d) => [
    () => bag(ex.debugKeys(req(d, DocPurpose.viewport, lod: _lod))),
    () => bag(ex.debugKeys(req(d, DocPurpose.samGuide))),
    () => bag({
      for (final l in d.locals)
        if (!l.isPlaceholder)
          ...() {
            try {
              return {
                for (final e in ex.debugKeys(req(d, DocPurpose.maskView, lod: _lod, mask: l.id)).entries)
                  '${l.id.value}/${e.key}': e.value,
              };
            } on ArgumentError {
              // This local adjustment has no mask to show and is not in the graph.
              return const <String, int>{};
            }
          }(),
    }),
  ];

  const identity = DocumentGeometry.identity;
  List<EditDocument Function()> variants(EditDocument d) => [
    () => d,
    () => _activate(d),
    () => d.copyWith(geometry: identity),
    () => _activate(d).copyWith(geometry: identity),
  ];

  group('① 字段审计', () {
    // Turn on edge refinement, which is off in the app, so that both refine fields must be in the
    // key.
    setUp(() => DocGraphBuilder.debugEdgeRefine = true);
    tearDown(() => DocGraphBuilder.debugEdgeRefine = false);

    test('每个字段：不影响渲染的不改键，其余的至少改一个键；键没变的 tile 渲染出来逐位相同', () async {
      final base = auditDocument();
      // Keys of the original document by variant and group, computed on demand and kept.
      final baseVariants = variants(base);
      final baseBags = <(int, int), List<int>>{};
      List<int> baseBag(int v, int g) => baseBags[(v, g)] ??= keyGroups(baseVariants[v]())[g]();

      /// Whether any key of [mutated] differs from the original document. Compares group by group
      /// and stops at the first difference.
      bool keysChanged(EditDocument mutated) {
        final vs = variants(mutated);
        for (var v = 0; v < vs.length; v++) {
          final groups = keyGroups(vs[v]());
          for (var g = 0; g < groups.length; g++) {
            if (!listEquals(groups[g](), baseBag(v, g))) return true;
          }
        }
        return false;
      }

      // Document for the render check: everything takes effect, no LUTs, same geometry.
      final renderBase = _activate(base, forRender: true);
      final layer = DocRenderExecutor.outputLayer(renderBase, DocPurpose.viewport, _lod);
      expect(layer.tiles.length, greaterThan(6));
      Future<Map<TileId, Uint8List>> render(EditDocument d, Iterable<TileId> ids) async {
        final images = <TileId, ui.Image>{};
        await DocRenderExecutor(shaders).renderTiles(
          req(d, DocPurpose.viewport, lod: _lod),
          ids,
          (id, img) => images[id] = img,
        );
        final out = <TileId, Uint8List>{};
        for (final e in images.entries) {
          out[e.key] = await _pixels(e.value);
          e.value.dispose();
        }
        return out;
      }

      Map<TileId, int> finalKeys(EditDocument d) {
        final keys = ex.debugKeys(req(d, DocPurpose.viewport, lod: _lod));
        return {for (final t in layer.tiles) t: keys['final:$t']!};
      }

      final basePixels = await render(renderBase, layer.tiles);
      final baseFinal = finalKeys(renderBase);

      final mutations = <(List<Object>, FpKind, String, EditDocument)>[];
      final r = auditCodecFields(onAccepted: (path, kind, key, doc) => mutations.add((path, kind, key, doc)));
      expect(r.unverifiable, isEmpty);
      expect(mutations.length, greaterThan(150));

      final fullAudit = Platform.environment['E4PIX_FULL_KEY_AUDIT'] == '1';
      final renderedKinds = <(FpKind, String)>{};
      final violations = <String>[];
      final inertSeen = <String>{};
      var rendered = 0, comparedTiles = 0, keyOnly = 0, geometryFields = 0, done = 0;
      final baseVp = ex.debugKeys(req(base, DocPurpose.viewport, lod: _lod));
      final clock = Stopwatch()..start();
      for (final (path, kind, key, mutated) in mutations) {
        if (++done % 50 == 0) {
          // ignore: avoid_print
          print('字段审计：$done / ${mutations.length}（${clock.elapsed.inSeconds} s，渲染核对 $rendered 个）');
        }
        final where = '${path.join('.')}（${kind.name}.$key）';
        final irrelevant = renderIrrelevant[kind]?.contains(key) ?? false;
        final changed = keysChanged(mutated);
        final reason = _inertReason(path);
        if (irrelevant) {
          if (changed) violations.add('$where：不影响渲染的字段，改它却改变了键（缓存会白白失效）');
        } else if (!changed) {
          if (reason == null) {
            violations.add('$where：改它不改变任何键，也不在 _inert 里——这个参数没有进 TileKey');
          } else {
            inertSeen.add(reason);
          }
        }

        // A geometry field must change all keys of the images after warp.
        if (path.length > 1 && path[1] == 'geometry') {
          geometryFields++;
          final vp = ex.debugKeys(req(mutated, DocPurpose.viewport, lod: _lod));
          final kept = [
            for (final e in vp.entries)
              if (e.key.startsWith('warped:') && baseVp[e.key] == e.value) e.key,
          ];
          if (kept.isNotEmpty) violations.add('$where：改了几何，这些 tile 的 warp 键却没有变：$kept');
        }

        // Tiles with unchanged keys must render bit-identical before and after. When the output
        // geometry changes the size of the layer, all keys differ and there is nothing to compare.
        final renderDoc = _activate(mutated, forRender: true);
        if (DocRenderExecutor.outputLayer(renderDoc, DocPurpose.viewport, _lod) != layer) continue;
        final f = finalKeys(renderDoc);
        final same = [for (final t in layer.tiles) if (f[t] == baseFinal[t]) t];
        if (same.isEmpty) {
          keyOnly++;
          continue;
        }
        // A normal run renders the first occurrence of each kind of field and every change that
        // leaves all keys as they were.
        final firstOfKind = renderedKinds.add((kind, key));
        if (!fullAudit && !firstOfKind && changed) continue;
        rendered++;
        final px = await render(renderDoc, same);
        for (final t in same) {
          comparedTiles++;
          if (!listEquals(px[t], basePixels[t])) {
            violations.add('$where：$t 的键没变，渲染出来的像素却变了');
            break;
          }
        }
      }
      // ignore: avoid_print
      print(
        '字段审计：${mutations.length} 个改动；$keyOnly 个让全部 tile 的键都变了，'
        '$rendered 个渲染出来核对了 $comparedTiles 个键没变的 tile；不进键的原因：${inertSeen.join('；')}',
      );
      expect(violations, isEmpty, reason: violations.join('\n'));
      expect(rendered, greaterThan(20), reason: '「键没变 ⇒ 像素没变」要真的比过');
      expect(geometryFields, greaterThan(20));
    }, timeout: const Timeout(Duration(minutes: 30)));
  });

  group('① 字段审计（自动蒙版的颜色门）', () {
    // Fields that may leave all keys unchanged.
    const inertWithGate = {'.refine.edgeStrength.': '颜色门不读强度（字段留着）'};

    test('画笔组件（refine、笔画）和修饰层的字段：不影响渲染的不改键，其余的至少改一个键；键没变的 tile 渲染出来逐位相同', () async {
      final base = auditDocument();
      final baseVariants = variants(base);
      final baseBags = <(int, int), List<int>>{};
      List<int> baseBag(int v, int g) => baseBags[(v, g)] ??= keyGroups(baseVariants[v]())[g]();
      bool keysChanged(EditDocument mutated) {
        final vs = variants(mutated);
        for (var v = 0; v < vs.length; v++) {
          final groups = keyGroups(vs[v]());
          for (var g = 0; g < groups.length; g++) {
            if (!listEquals(groups[g](), baseBag(v, g))) return true;
          }
        }
        return false;
      }

      final renderBase = _activate(base, forRender: true);
      final layer = DocRenderExecutor.outputLayer(renderBase, DocPurpose.viewport, _lod);
      Future<Map<TileId, Uint8List>> render(EditDocument d, Iterable<TileId> ids) async {
        final images = <TileId, ui.Image>{};
        await DocRenderExecutor(shaders).renderTiles(
          req(d, DocPurpose.viewport, lod: _lod),
          ids,
          (id, img) => images[id] = img,
        );
        final out = <TileId, Uint8List>{};
        for (final e in images.entries) {
          out[e.key] = await _pixels(e.value);
          e.value.dispose();
        }
        return out;
      }

      Map<TileId, int> finalKeys(EditDocument d) {
        final keys = ex.debugKeys(req(d, DocPurpose.viewport, lod: _lod));
        return {for (final t in layer.tiles) t: keys['final:$t']!};
      }

      final basePixels = await render(renderBase, layer.tiles);
      final baseFinal = finalKeys(renderBase);

      final mutations = <(List<Object>, FpKind, String, EditDocument)>[];
      auditCodecFields(
        onAccepted: (path, kind, key, doc) {
          final p = '${path.join('.')}.';
          final brush = p.contains('.components.') && (p.contains('.refine.') || p.contains('.strokes.'));
          if (brush || p.startsWith('document.retouch.')) mutations.add((path, kind, key, doc));
        },
      );
      expect(mutations.where((m) => m.$1.contains('refine')).length, greaterThanOrEqualTo(2));

      final renderedKinds = <(FpKind, String)>{};
      final violations = <String>[];
      final inertSeen = <String>{};
      var rendered = 0, comparedTiles = 0;
      for (final (path, kind, key, mutated) in mutations) {
        final where = '${path.join('.')}（${kind.name}.$key）';
        final p = '${path.join('.')}.';
        final irrelevant = renderIrrelevant[kind]?.contains(key) ?? false;
        final changed = keysChanged(mutated);
        final reason = _inertReason(path) ?? inertWithGate.entries.where((e) => p.contains(e.key)).firstOrNull?.value;
        if (irrelevant) {
          if (changed) violations.add('$where：不影响渲染的字段，改它却改变了键');
        } else if (!changed) {
          if (reason == null) {
            violations.add('$where：改它不改变任何键，也不在不进键的表里');
          } else {
            inertSeen.add(reason);
          }
        }
        final renderDoc = _activate(mutated, forRender: true);
        if (DocRenderExecutor.outputLayer(renderDoc, DocPurpose.viewport, _lod) != layer) continue;
        final f = finalKeys(renderDoc);
        final same = [for (final t in layer.tiles) if (f[t] == baseFinal[t]) t];
        if (same.isEmpty) continue;
        if (!renderedKinds.add((kind, key)) && changed) continue;
        rendered++;
        final px = await render(renderDoc, same);
        for (final t in same) {
          comparedTiles++;
          if (!listEquals(px[t], basePixels[t])) {
            violations.add('$where：$t 的键没变，渲染出来的像素却变了');
            break;
          }
        }
      }
      // ignore: avoid_print
      print(
        '字段审计（颜色门）：${mutations.length} 个改动，$rendered 个渲染出来核对了 $comparedTiles 个键没变的 tile；'
        '不进键的原因：${inertSeen.join('；')}',
      );
      expect(violations, isEmpty, reason: violations.join('\n'));
      expect(inertSeen, contains(inertWithGate.values.single));
      expect(rendered, greaterThan(5));
    }, timeout: const Timeout(Duration(minutes: 30)));
  });

  group('② 局部性', () {
    const w = 768, h = 512;
    final docs = sampleDocs(w, h);
    late ui.Image image;
    setUpAll(() async => image = await photoLikeSource(w, h));
    tearDownAll(() => image.dispose());

    Map<String, int> keysOf(EditDocument d, {int lod = 0, ui.Image? src, ui.Image? identityOf}) => ex.debugKeys(
      DocRenderRequest(
        document: d,
        purpose: DocPurpose.viewport,
        source: CanonicalSource(src ?? image, d.source, identityOf: identityOf),
        outputLod: lod,
      ),
    );
    Set<String> diff(Map<String, int> a, Map<String, int> b) => {
      for (final k in {...a.keys, ...b.keys})
        if (a[k] != b[k]) k,
    };
    Set<String> kind(Set<String> keys, String prefix) => {for (final k in keys) if (k.startsWith(prefix)) k};

    test('同一层里各个 tile 的键互不相同（空文档也是）；不同 LOD、不同源图的键不同', () {
      final neutral = docs['neutral']!;
      final k0 = keysOf(neutral);
      final finals = [for (final e in k0.entries) if (e.key.startsWith('final:')) e.value];
      expect(finals.length, greaterThan(20));
      expect(finals.toSet().length, finals.length);
      final k1 = keysOf(neutral, lod: 1);
      expect(k1.values.toSet().intersection(k0.values.toSet()), isEmpty);
    });

    test('源图身份：另一张图全部不同；同一张图的 clone 指明原图时相同', () async {
      final d = docs['everything']!;
      final other = await photoLikeSource(w, h, seed: 5);
      addTearDown(other.dispose);
      final a = keysOf(d), b = keysOf(d, src: other);
      expect(kind(diff(a, b), 'final:').length, kind(a.keys.toSet(), 'final:').length);
      final clone = image.clone();
      addTearDown(clone.dispose);
      expect(keysOf(d, src: clone, identityOf: image), a);
      expect(diff(keysOf(d, src: clone), a), isNotEmpty, reason: '没有指明原图的另一个句柄算另一份源图');
      // The demosaic quality is a part of the source identity (PPG → AHD).
      final ppg = d.copyWith(source: d.source.copyWith(decoder: d.source.decoder.withDemosaic(Demosaic.ppg)));
      expect(kind(diff(keysOf(ppg), a), 'final:').length, kind(a.keys.toSet(), 'final:').length);
    });

    test('全局调色：最终结果全变；warp 之后的图不变；不读调色结果的蒙版不变', () {
      final d = docs['everything']!;
      final a = keysOf(d);
      final b = keysOf(d.copyWith(develop: d.develop.copyWith(exposure: d.develop.exposure + 0.1)));
      final changed = diff(a, b);
      expect(kind(changed, 'final:').length, kind(a.keys.toSet(), 'final:').length);
      expect(kind(changed, 'warped:'), isEmpty);
      expect(kind(changed, 'mask:l_brush:'), isEmpty);
      expect(kind(changed, 'mask:l_grad:'), isEmpty);
      expect(kind(changed, 'mask:l_sam:'), isNotEmpty, reason: '它有明亮度范围组件，读调色之后的图');
      // Denoise runs in canonical space, so the images after warp change too.
      final dn = keysOf(d.copyWith(develop: d.develop.copyWith(denoiseLuma: 20)));
      expect(kind(diff(a, dn), 'warped:').length, kind(a.keys.toSet(), 'warped:').length);
      expect(kind(diff(a, dn), 'mask:l_brush:'), isEmpty);
    });

    test('画笔笔画：只改变它碰到的 tile；别的局部调整的蒙版、warp 之后的图不变', () {
      final d = docs['locals']!; // Identity geometry: output pixels are canonical pixels.
      final layer = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 0);
      final a = keysOf(d);
      final rnd = math.Random(5);
      final l = d.locals.firstWhere((l) => l.components.any((c) => c is BrushComponent));
      final c = l.components.whereType<BrushComponent>().first;
      for (var i = 0; i < 40; i++) {
        final x = rnd.nextDouble() * w, y = rnd.nextDouble() * h;
        final radius = 3 + rnd.nextDouble() * 20;
        final s = strokeOf('s_r$i', [Vec2(x, y), Vec2(x + rnd.nextDouble() * 30, y + rnd.nextDouble() * 30)], radius: radius);
        final m = d.updateLocal(
          l.id,
          (l) => l.updateComponent(c.id, (c) => (c as BrushComponent).copyWith(strokes: [...c.strokes, s])),
        );
        final changed = diff(a, keysOf(m));
        final b = s.bounds!.inflate(4);
        final touching = {
          for (final t in layer.tiles)
            if (layer.rectOf(t).toRect().overlaps(b)) t,
        };
        // The center of the stroke lies in one of the tiles it touches.
        final home = layer.tilesCovering(TileRect.enclosing(ui.Rect.fromLTWH(x.clamp(0, w - 1), y.clamp(0, h - 1), 1, 1)));
        final changedFinal = {for (final t in layer.tiles) if (changed.contains('final:$t')) t};
        expect(touching.containsAll(changedFinal), isTrue, reason: '笔画 $i：键变了的 tile $changedFinal 超出它碰到的 $touching');
        expect(changedFinal.containsAll(home), isTrue, reason: '笔画 $i：它所在的 tile 的键没有变');
        expect(kind(changed, 'warped:'), isEmpty);
        expect(kind(changed, 'mask:l_grad:'), isEmpty);
        expect(kind(changed, 'mask:l_sam:'), isEmpty);
      }
    });

    test('修饰笔画：只改变它写到的地方的 tile（以及读它的后面的笔画）', () {
      final d = docs['neutral']!;
      final layer = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 0);
      final a = keysOf(d);
      final rnd = math.Random(8);
      for (var i = 0; i < 30; i++) {
        final x = 40 + rnd.nextDouble() * (w - 80), y = 40 + rnd.nextDouble() * (h - 80);
        final s = RetouchStroke(
          stroke: strokeOf('s_c$i', [Vec2(x, y), Vec2(x + 8, y + 5)], radius: 4 + rnd.nextDouble() * 10),
          toolId: 'clone',
          toolVersion: 1,
          data: OffsetToolData(Vec2((rnd.nextDouble() - 0.5) * 300, (rnd.nextDouble() - 0.5) * 200)),
        );
        final changed = diff(a, keysOf(d.appendRetouchStroke(s)));
        final b = s.stroke.bounds!.inflate(6);
        final touching = {
          for (final t in layer.tiles)
            if (layer.rectOf(t).toRect().overlaps(b)) t,
        };
        final changedFinal = {for (final t in layer.tiles) if (changed.contains('final:$t')) t};
        expect(changedFinal, isNotEmpty);
        expect(touching.containsAll(changedFinal), isTrue, reason: '仿制 $i：$changedFinal 超出 $touching（源在别处不算）');
      }
    });
  });
}
