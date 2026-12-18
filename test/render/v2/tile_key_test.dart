// 渲染缓存的键（TileKeyer，阶段 6 子步骤 g）。不变量：**键相同 ⇒ 像素逐位相同**；反过来，影响渲染的参数
// 变了键必须变（否则显示旧的内容）。
//
// ① 字段审计：把一份用到每种对象、每个字段的文档里的每一个字段逐个改一次（与 architecture test 的指纹审计
//    同一套遍历，test/helpers/codec_field_audit.dart：编解码器以后新增的字段自动进来）。每个改动：
//    - 不影响渲染的字段（renderIrrelevant：id、名字、revision……）：键不能变（改个名字不该让缓存失效）；
//    - 其余的字段：至少有一个键变；改了键却不变的字段必须列在 [_inert] 里并写明原因；
//    - 无论哪一类：键没变的 tile，改动前后渲染出来逐位相同（真的渲染出来比）。所以「没有进键的参数不影响
//      这个 tile」是每个字段都验证过的，不是靠名单保证的。日常每种字段（对象种类 + 键名）渲染核对它第一次
//      出现的那一处，以及所有「一个键都没变」的改动；设置 E4PIX_FULL_KEY_AUDIT=1 时每一处都渲染核对
//      （567 处改动、约 4700 个 tile，主机上约 8 分钟；2026-11-20 跑过，全部通过）。
//    - 几何的字段（镜头、透视、方向、裁剪的每一个）：warp 之后的图的键一个都不能留（§3.1.9：镜头参数中
//      任意一个字段变化都失效）。
// ② 局部性：画笔 / 修饰笔画只改变它碰到的 tile 的键；全局调色不改 warp 和蒙版的键；同一层里各个 tile 的键
//    互不相同；源图身份。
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

/// 审计文档的网格是 6000×4000；源图用它的一张小代理图
const int _pw = 750, _ph = 500;
const int _lod = 5;

/// 改了键也不变的字段（路径的前缀或后缀匹配）和原因。除了这里列出的和 renderIrrelevant，每个字段都必须进键。
/// 列在这里的字段同样要过「键没变 ⇒ 像素没变」的渲染核对
const _inert = <String, String>{
  // H2「恢复历史画面」的局部调整还没有渲染节点（阶段 6 之后），整个局部调整不进图
  'document.locals.2.': 'HistoryRestoreEffect 的局部调整不渲染（H2 在阶段 6 之后）',
  // 没有历史画笔引用的快照
  'document.snapshots.h_snap2.': '没有被任何历史画笔引用的快照',
  // H1 的历史画笔只用快照的降噪和修饰层；快照的键取的是整份快照的指纹（偏保守），这里只有局部调整不进
  // （快照的 locals 是 H2 用的，快照的指纹里有它，所以实际上键会变——留着这一条说明它不影响像素）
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

/// 让文档里的东西都「生效」（审计文档故意有关着的组件、还没有源点的污点修复）：否则它们的字段本来就不渲染。
/// [forRender]：真的要渲染时去掉 LUT（测试环境里装不了 LUT 文件）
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

  /// 键的多重集合（不看条目的名字：名字里有 id，改 id 不算键变了）
  List<int> bag(Map<String, int> keys) => keys.values.toList()..sort();

  /// [d] 的内容键，分三组（按算的先后）：viewport 的每个 tile（最终结果、warp 之后、各个蒙版）；
  /// 规范空间的截断点；每个局部调整的蒙版显示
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
              // 这个局部调整没有可显示的蒙版（不进图）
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
    // 边缘感知打开来审（产品里关着）：开着时 refine 的字段要进键
    setUp(() => DocGraphBuilder.debugEdgeRefine = true);
    tearDown(() => DocGraphBuilder.debugEdgeRefine = false);

    test('每个字段：不影响渲染的不改键，其余的至少改一个键；键没变的 tile 渲染出来逐位相同', () async {
      final base = auditDocument();
      // 原文档各个变体、各组的键（用到时才算，记住）
      final baseVariants = variants(base);
      final baseBags = <(int, int), List<int>>{};
      List<int> baseBag(int v, int g) => baseBags[(v, g)] ??= keyGroups(baseVariants[v]())[g]();

      /// [mutated] 有没有哪个键与原文档不同：一个变体一组键地比，变了就停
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

      // 渲染核对用的文档：全部生效、去掉 LUT，几何照原样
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

        // 几何的任何一个字段：warp 之后的图的键一个都不能留
        if (path.length > 1 && path[1] == 'geometry') {
          geometryFields++;
          final vp = ex.debugKeys(req(mutated, DocPurpose.viewport, lod: _lod));
          final kept = [
            for (final e in vp.entries)
              if (e.key.startsWith('warped:') && baseVp[e.key] == e.value) e.key,
          ];
          if (kept.isNotEmpty) violations.add('$where：改了几何，这些 tile 的 warp 键却没有变：$kept');
        }

        // 键没变的 tile：改动前后渲染出来逐位相同。输出的几何变了（层的尺寸不同）时键必然全变，不用比
        final renderDoc = _activate(mutated, forRender: true);
        if (DocRenderExecutor.outputLayer(renderDoc, DocPurpose.viewport, _lod) != layer) continue;
        final f = finalKeys(renderDoc);
        final same = [for (final t in layer.tiles) if (f[t] == baseFinal[t]) t];
        if (same.isEmpty) {
          keyOnly++;
          continue;
        }
        // 日常：这种字段第一次出现的那一处，和所有「一个键都没变」的改动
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

  group('① 字段审计（自动蒙版的颜色门打开）', () {
    setUp(() => DocGraphBuilder.debugAutoMask = true);
    tearDown(() => DocGraphBuilder.debugAutoMask = false);

    // 颜色门打开时改了键也不变的字段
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
      // 去马赛克质量是源图身份的一部分（PPG → AHD）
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
      // 降噪在规范空间：warp 之后的图也变
      final dn = keysOf(d.copyWith(develop: d.develop.copyWith(denoiseLuma: 20)));
      expect(kind(diff(a, dn), 'warped:').length, kind(a.keys.toSet(), 'warped:').length);
      expect(kind(diff(a, dn), 'mask:l_brush:'), isEmpty);
    });

    test('画笔笔画：只改变它碰到的 tile；别的局部调整的蒙版、warp 之后的图不变', () {
      final d = docs['locals']!; // 几何是恒等的：输出像素 = 规范像素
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
        // 笔画的中心一定在它碰到的某个 tile 里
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
