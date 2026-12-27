// Checks the codec field by field: every field it writes must either be part of the content
// fingerprint or be listed in renderIrrelevant.
//
// A document that uses every object kind and every field is encoded. Each leaf of the encoded tree
// is changed once, by type, and the modified JSON is decoded. The decoder must accept the change as
// is (re-encoding gives the changed value at that place, without a placeholder); otherwise the next
// candidate is tried. A field for which no candidate is accepted fails, because it cannot be
// verified: add a candidate.
//
// After an accepted change the document fingerprint must stay the same when the key is in
// renderIrrelevant for its object kind, and must change otherwise.

import 'dart:convert';
import 'dart:typed_data';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/persistence/asset_store.dart';
import 'package:lightkiln/persistence/codec_v2/codec_v2.dart';

import 'document_samples.dart';

/// Structural keys: they select the decoder (type, version, point format) and are not data.
///
/// They are part of the fingerprint too, and the audit checks that they are not listed in
/// renderIrrelevant. Changing one alone only turns the object into a placeholder, so they are not
/// mutated. `f`, `n`, `z` and `b64` of `pts` are changed together, as another set of points.
const structuralKeys = {'type', 'v', 'tool', 'toolV', 'f', 'n', 'z', 'b64'};

/// Legal values of the enum fields; a mutation picks another one.
const _enumValues = <String, List<String>>{
  'op': ['add', 'subtract', 'intersect'],
  'mode': ['paint', 'erase'],
  'autoSource': ['pending', 'resolved'],
  'curve': ['shadows', 'midtones', 'highlights', 'linear', 'linear2'],
  'metric': ['srgb', 'ycc'],
};

final class FieldAuditResult {
  /// (object kind, key) → whether the change altered the document fingerprint.
  final Map<(FpKind, String), bool> changed = {};

  /// Paths of the fields for which no change was accepted.
  final List<String> unverifiable = [];

  /// Fields that break the rule, each with its path and an explanation.
  final List<String> violations = [];
}

/// Document for the audit.
///
/// Strokes in the snapshot are not shared with the current document. If they were, changing a
/// stroke's id would invalidate the reference from the snapshot, which is a matter of reference
/// deduplication and not what is checked here.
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
  // All fields of the pressure mapping (flow minimum, gamma curve): add a stroke that uses them to
  // the brush component of the current document.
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

/// Runs the audit.
///
/// [onAccepted] is called once for each change the decoder accepts as is, with the path of the
/// field, the kind of the object that holds it, the key and the changed document. The field audit
/// of the render cache keys uses it (`test/render/v2/tile_key_test.dart`).
FieldAuditResult auditCodecFields({
  void Function(List<Object> path, FpKind kind, String key, EditDocument mutated)? onAccepted,
}) {
  final doc = auditDocument();
  final file = SidecarV2(document: doc);
  final base = SidecarV2Codec.encodeEmbedded(file, writer: RawJson(const {'app': 'audit'}));
  final baseJson = jsonDecode(jsonEncode(base)) as Map<String, dynamic>;
  final basePixels = AssetStore.loadEmbedded(baseJson['assets']);

  // Other assets to swap in for a raster: same size and different size.
  final raster = doc.locals[0].components[0] as RasterComponent;
  final altSame = sampleAsset(w: raster.frame.width, h: raster.frame.height, seed: 9);
  final altSize = sampleAsset(w: raster.frame.width + 3, h: raster.frame.height + 1, seed: 5);
  final pixels = <String, Uint8List>{
    ...basePixels,
    altSame.id: altSame.pixels,
    altSize.id: altSize.pixels,
  };
  // Other `pts` to swap in: a different stroke with different points.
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

  /// Decodes the modified JSON. Returns the document when the change was accepted as is.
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
            result.violations.add('${childPath.join('.')}: a structural key must not be listed in renderIrrelevant');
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

/// Object kind below the child [key]. Kinds of list elements are decided in [_itemKind].
///
/// The values of a `snapshots` map are snapshots. Other value-type children keep the kind of the
/// object they belong to.
FpKind _kindOf(List<Object> path, String key, FpKind kind) =>
    path.isNotEmpty && path.last == 'snapshots' ? FpKind.snapshot : kind;

/// Last object key on the path. A number in a list uses the name of the field that holds the list.
String _lastKey(List<Object> path) =>
    path.lastWhere((k) => k is String, orElse: () => '') as String;

/// Object kind of the elements of a list or map.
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

/// A candidate change: (value to write, other places to change along with it).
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
      // w and h of a raster must match its asset, so swap in an asset of another size along with
      // them.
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
      result.violations.add('${path.join('.')}: listed in renderIrrelevant, but changing it alters the fingerprint');
    } else if (!irrelevant && !changed) {
      result.violations.add('${path.join('.')} (${kind.name}.$k): changing it does not alter the fingerprint, and it is not in renderIrrelevant');
    }
    return;
  }
  result.unverifiable.add('${path.join('.')} (${kind.name}.$k)');
}

/// The (object kind, key) pairs that occur in the encoded tree.
Set<(FpKind, String)> renderIrrelevantEntries() => {
  for (final e in renderIrrelevant.entries)
    for (final k in e.value) (e.key, k),
};
