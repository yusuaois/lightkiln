// architecture test 用：逐个字段检查「编解码器写出的每个字段，要么参与内容指纹，要么在
// renderIrrelevant 里」（§3.1.4「id 与版本号」）。
//
// 做法：把一份用到每种对象、每个字段的文档编码，遍历编码树里的每一个叶子，按类型做一次改动，
// 解码改过的 JSON。改动必须被解码器原样接受（重新编码后那个位置是改过的值、没有产生占位），
// 否则换下一个候选；所有候选都不被接受就算失败（说明这个字段没法验证，要补候选）。
// 接受之后：键在它所在对象种类的 renderIrrelevant 里 → 文档指纹不变；否则 → 文档指纹变化。

import 'dart:convert';
import 'dart:typed_data';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/persistence/asset_store.dart';
import 'package:e4pix/persistence/codec_v2/codec_v2.dart';

import 'document_samples.dart';

/// 结构性的键：决定用哪个解码器（类型、版本、点格式），不是数据本身。它们同样参与指纹
/// （没有列在 renderIrrelevant 里，审计会核对这一点），但单独改它们只会让对象变成占位，
/// 没法做「被原样接受」的改动。`pts` 的 `f` / `n` / `z` / `b64` 作为一个整体改（换一组点）
const structuralKeys = {'type', 'v', 'tool', 'toolV', 'f', 'n', 'z', 'b64'};

/// 枚举类字段的合法取值（改成另一个合法值）
const _enumValues = <String, List<String>>{
  'op': ['add', 'subtract', 'intersect'],
  'mode': ['paint', 'erase'],
  'autoSource': ['pending', 'resolved'],
  'curve': ['shadows', 'midtones', 'highlights', 'linear', 'linear2'],
  'metric': ['srgb', 'ycc'],
};

final class FieldAuditResult {
  /// (对象种类, 键) → 改动后文档指纹是否变化
  final Map<(FpKind, String), bool> changed = {};

  /// 找不到被接受的改动的字段（路径）
  final List<String> unverifiable = [];

  /// 违反规则的字段：(路径, 说明)
  final List<String> violations = [];
}

/// 审计用的文档：快照里的笔画和当前文档不共享（共享时改一笔的 id 会让快照的引用失效，
/// 那是引用去重的语义，不是这里要验证的）
EditDocument auditDocument() {
  final d = sampleDocument();
  final snap1 = HistorySnapshot(
    label: '快照 1',
    at: DateTime.utc(2026, 11, 1, 10, 30, 15, 123),
    fromRevision: 7,
    develop: const DevelopParams(exposure: 0.25),
    retouch: RetouchStack(layers: [sampleRetouchLayer(id: 'r_snap', strokePrefix: 's_snaprt')]),
    locals: [
      sampleLocal('l_snap', [
        BrushComponent(id: const NodeId('c_snapbrush'), strokes: [sampleStroke('s_snapa', x0: 3000)]),
      ]),
    ],
  );
  // 压力映射的全部字段（流量的下限、gamma 曲线）：当前文档的画笔组件里再放一笔用到它们的
  final l0 = d.locals[0];
  final brush = l0.components[1] as BrushComponent;
  final pressed = sampleStroke('s_press', x0: 420, y0: 260).copyWith(
    pressure: const PressureMapping(size: true, flow: true, curve: 'gamma:0.5', minSize: 0.3, minFlow: 0.15),
  );
  return d.copyWith(
    locals: [
      l0.copyWith(
        components: [
          l0.components[0],
          brush.copyWith(strokes: [...brush.strokes, pressed]),
          ...l0.components.skip(2),
        ],
      ),
      ...d.locals.skip(1),
    ],
    snapshots: {
      const NodeId('h_snap1'): snap1,
      const NodeId('h_snap2'): d.snapshots[const NodeId('h_snap2')]!,
    },
  );
}

/// [onAccepted]：每个被解码器原样接受的改动调用一次——字段的路径、所在对象的种类、键名、改动后的文档
/// （渲染缓存的键的字段审计用：`test/render/v2/tile_key_test.dart`）
FieldAuditResult auditCodecFields({
  void Function(List<Object> path, FpKind kind, String key, EditDocument mutated)? onAccepted,
}) {
  final doc = auditDocument();
  final file = SidecarV2(document: doc);
  final base = SidecarV2Codec.encodeEmbedded(file, writer: RawJson(const {'app': 'audit'}));
  final baseJson = jsonDecode(jsonEncode(base)) as Map<String, dynamic>;
  final basePixels = AssetStore.loadEmbedded(baseJson['assets']);

  // 换栅格时用的另一份资产（同尺寸 / 不同尺寸）
  final raster = doc.locals[0].components[0] as RasterComponent;
  final altSame = sampleAsset(w: raster.frame.width, h: raster.frame.height, seed: 9);
  final altSize = sampleAsset(w: raster.frame.width + 3, h: raster.frame.height + 1, seed: 5);
  final pixels = <String, Uint8List>{
    ...basePixels,
    altSame.id: altSame.pixels,
    altSize.id: altSize.pixels,
  };
  // 换一组点用的 pts（另一笔、不同的点）
  final altPts = (DocumentEncoder.write().document(
    EditDocument(
      source: doc.source,
      locals: [
        LocalAdjustment(
          id: const NodeId('l_alt'),
          components: [
            BrushComponent(id: const NodeId('c_alt'), strokes: [sampleStroke('s_alt', x0: 7, y0: 9, n: 5)]),
          ],
          effect: ParamsEffect(LocalParamValues(const {})),
        ),
      ],
    ),
  )['locals'] as List)[0]['components'][0]['strokes'][0]['pts'];

  final baseFp = doc.fp;
  final result = FieldAuditResult();

  /// 解码改过的整份 JSON；被原样接受时返回文档
  EditDocument? accept(Map<String, dynamic> mutated, List<Object> path, Object? want) {
    final unknowns = <String>[];
    final SidecarV2 f;
    try {
      f = SidecarV2Codec.decode(mutated, pixels: pixels, unknowns: unknowns);
    } catch (_) {
      return null;
    }
    if (unknowns.isNotEmpty) return null;
    final again = jsonDecode(jsonEncode(SidecarV2Codec.encodeEmbedded(f, writer: RawJson(const {'app': 'audit'}))));
    if (jsonEncode(_at(again, path)) != jsonEncode(want)) return null;
    return f.document;
  }

  void visit(Object? node, List<Object> path, FpKind kind) {
    if (node is Map) {
      for (final e in node.entries) {
        final k = e.key as String;
        final childKind = _kindOf(path, k, kind);
        final childPath = [...path, k];
        final v = e.value;
        if (k == 'pts') {
          _check(result, baseJson, childPath, kind, [altPts], accept, baseFp, onAccepted: onAccepted);
          continue;
        }
        if (structuralKeys.contains(k)) {
          if (renderIrrelevant[kind]?.contains(k) ?? false) {
            result.violations.add('${childPath.join('.')}：结构性的键不能列为 renderIrrelevant');
          }
          continue;
        }
        if (v is Map || (v is List && v.isNotEmpty && (v.first is Map || v.first is List))) {
          visit(v, childPath, childKind);
        } else if (v is List) {
          for (var i = 0; i < v.length; i++) {
            _check(result, baseJson, [...childPath, i], kind, _candidates(k, v[i], path, baseJson, altSame, altSize), accept, baseFp, key: k, onAccepted: onAccepted);
          }
        } else {
          _check(result, baseJson, childPath, kind, _candidates(k, v, path, baseJson, altSame, altSize), accept, baseFp, onAccepted: onAccepted);
        }
      }
    } else if (node is List) {
      for (var i = 0; i < node.length; i++) {
        final item = node[i];
        final itemKind = _itemKind(path, kind);
        if (item is Map || item is List) {
          visit(item, [...path, i], itemKind);
        } else {
          final key = _lastKey(path);
          _check(result, baseJson, [...path, i], kind, _candidates(key, item, path, baseJson, altSame, altSize), accept, baseFp, key: key, onAccepted: onAccepted);
        }
      }
    }
  }

  visit(baseJson['document'], ['document'], FpKind.document);
  return result;
}

/// 进入 [key] 这个子节点之后的对象种类（列表元素的种类在 [_itemKind] 里定）：
/// `snapshots` 映射的值是快照，其余的值类型子对象沿用所在对象的种类
FpKind _kindOf(List<Object> path, String key, FpKind kind) =>
    path.isNotEmpty && path.last == 'snapshots' ? FpKind.snapshot : kind;

/// 路径上最后一个对象键（列表里的数用它所在的字段名）
String _lastKey(List<Object> path) =>
    path.lastWhere((k) => k is String, orElse: () => '') as String;

/// 列表 / 映射里的元素是哪种对象
FpKind _itemKind(List<Object> path, FpKind kind) {
  final key = path.last;
  return switch (key) {
    'locals' => FpKind.local,
    'components' => FpKind.component,
    'layers' => FpKind.retouchLayer,
    'strokes' => kind == FpKind.retouchLayer ? FpKind.retouchStroke : FpKind.stroke,
    _ => kind,
  };
}

Object? _at(Object? root, List<Object> path) {
  var n = root;
  for (final k in path) {
    n = k is int ? (n as List)[k] : (n as Map)[k];
  }
  return n;
}

Map<String, dynamic> _withValue(Map<String, dynamic> root, List<Object> path, Object? value) {
  final copy = jsonDecode(jsonEncode(root)) as Map<String, dynamic>;
  Object? n = copy;
  for (var i = 0; i < path.length - 1; i++) {
    final k = path[i];
    n = k is int ? (n as List)[k] : (n as Map)[k];
  }
  final last = path.last;
  if (last is int) {
    (n as List)[last] = value;
  } else {
    (n as Map)[last] = value;
  }
  return copy;
}

/// 候选改动：(要写进去的值, 一起改的其他位置)
typedef _Candidate = (Object?, Map<List<Object>, Object?>);

List<_Candidate> _candidates(
  String key,
  Object? v,
  List<Object> parentPath,
  Map<String, dynamic> root,
  AssetRef altSame,
  AssetRef altSize,
) {
  final out = <_Candidate>[];
  final parentKey = parentPath.isEmpty ? '' : parentPath.last;
  switch (v) {
    case bool b:
      out.add((!b, const {}));
    case int i:
      // 栅格的 w / h 必须与资产一致：连同资产一起换成另一张尺寸不同的
      if (parentKey == 'frame' && (key == 'w' || key == 'h')) {
        final frame = [...parentPath];
        out.add((
          key == 'w' ? altSize.width : altSize.height,
          {
            [...frame, key == 'w' ? 'h' : 'w']: key == 'w' ? altSize.height : altSize.width,
            [...frame.sublist(0, frame.length - 1), 'asset']: altSize.id,
          },
        ));
      }
      out.addAll([(i + 1, const {}), (i - 1, const {}), (i + 2, const {})]);
    case double d:
      out.addAll([(d + 0.125, const {}), (d * 0.5, const {}), (d - 0.125, const {})]);
    case String s:
      if (_enumValues.containsKey(key)) {
        for (final alt in _enumValues[key]!) {
          if (alt != s) out.add((alt, const {}));
        }
        if (key == 'autoSource') out.add(('resolved', {[...parentPath, 'offset']: [1.0, 2.0]}));
      } else if (key == 'asset') {
        out.add((altSame.id, const {}));
      } else if (key == 'snapshot') {
        out.addAll([('h_snap2', const {}), ('h_snap1', const {})]);
      } else if (key == 'at') {
        out.add(('2026-10-01T00:00:00.000Z', const {}));
      } else if (key == 'id' || key == 'ref') {
        out.add(('${s}x', const {}));
      } else {
        out.add(('${s}x', const {}));
      }
  }
  return out;
}

void _check(
  FieldAuditResult result,
  Map<String, dynamic> root,
  List<Object> path,
  FpKind kind,
  List<Object?> candidates,
  EditDocument? Function(Map<String, dynamic>, List<Object>, Object?) accept,
  int baseFp, {
  String? key,
  void Function(List<Object> path, FpKind kind, String key, EditDocument mutated)? onAccepted,
}) {
  final k = key ?? path.last as String;
  for (final c in candidates) {
    final (value, extra) = c is _Candidate ? c : (c, const <List<Object>, Object?>{});
    var mutated = _withValue(root, path, value);
    for (final e in extra.entries) {
      mutated = _withValue(mutated, e.key, e.value);
    }
    final doc = accept(mutated, path, value);
    if (doc == null) continue;
    onAccepted?.call(path, kind, k, doc);
    final changed = doc.fp != baseFp;
    result.changed[(kind, k)] = (result.changed[(kind, k)] ?? false) || changed;
    final irrelevant = renderIrrelevant[kind]?.contains(k) ?? false;
    if (irrelevant && changed) {
      result.violations.add('${path.join('.')}：列在 renderIrrelevant 里，改它却改变了指纹');
    } else if (!irrelevant && !changed) {
      result.violations.add('${path.join('.')}（${kind.name}.$k）：改它不改变指纹，也不在 renderIrrelevant 里');
    }
    return;
  }
  result.unverifiable.add('${path.join('.')}（${kind.name}.$k）');
}

/// 编码树里实际出现过的 (对象种类, 键)
Set<(FpKind, String)> renderIrrelevantEntries() => {
  for (final e in renderIrrelevant.entries)
    for (final k in e.value) (e.key, k),
};
