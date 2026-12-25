import 'dart:convert';
import 'dart:io' show ZLibCodec;
import 'dart:typed_data';

import '../../core/document/document.dart';
import '../../core/geometry/geometry_chain.dart';
import '../../core/geometry/vec.dart';
import '../../core/models/grain_params.dart';
import '../../core/models/hsl_bands.dart';
import '../../core/models/lens_correction_params.dart';
import '../../core/models/perspective_params.dart';
import '../../core/models/rgb_curves.dart';
import '../../core/models/tone_curve.dart';
import '../../core/registry/registry.dart';
import 'fingerprint.dart';

/// 笔画点的打包格式：每点 x、y（float32 LE）、p（uint8）、dt（uint16 LE），共 11 字节
const kPointsFormat = 'f32x2u8u16/1';
const _pointBytes = 11;

final _deflate = ZLibCodec(raw: true, level: 6);

Uint8List packPoints(StrokePoints p) {
  final out = ByteData(p.length * _pointBytes);
  for (var i = 0; i < p.length; i++) {
    final o = i * _pointBytes;
    out.setFloat32(o, p.xy[2 * i], Endian.little);
    out.setFloat32(o + 4, p.xy[2 * i + 1], Endian.little);
    out.setUint8(o + 8, p.pressure[i]);
    out.setUint16(o + 9, p.dt[i], Endian.little);
  }
  return out.buffer.asUint8List();
}

StrokePoints unpackPoints(Uint8List bytes, int n) {
  if (bytes.length != n * _pointBytes) {
    throw FormatException('pts 长度 ${bytes.length} ≠ $n × $_pointBytes');
  }
  final d = ByteData.sublistView(bytes);
  final xy = Float32List(2 * n);
  final p = Uint8List(n);
  final dt = Uint16List(n);
  for (var i = 0; i < n; i++) {
    final o = i * _pointBytes;
    xy[2 * i] = d.getFloat32(o, Endian.little);
    xy[2 * i + 1] = d.getFloat32(o + 4, Endian.little);
    p[i] = d.getUint8(o + 8);
    dt[i] = d.getUint16(o + 9, Endian.little);
  }
  try {
    return StrokePoints(xy: xy, pressure: p, dt: dt);
  } on ArgumentError catch (e) {
    throw FormatException('pts：${e.message}');
  }
}

// ═══════════════════════════════ 指纹 ═══════════════════════════════

/// 内容指纹（§3.1.4）：把对象按持久化格式编码，去掉 [renderIrrelevant] 里的键，求 64 位哈希。
/// 子对象（局部调整、组件、笔画、修饰层、快照）用它们自己的指纹代替完整编码，并记忆在
/// 不可变对象上，所以修改一笔只重算从这一笔到根的路径
abstract final class DocumentFingerprint {
  static final _memo = Expando<int>('fp');

  /// [node]：[EditDocument]、[LocalAdjustment]、[MaskComponent]、[Stroke]、[RetouchItem]、
  /// [RetouchLayer]、[Snapshot]
  static int of(Object node) {
    final hit = _memo[node];
    if (hit != null) return hit;
    final enc = DocumentEncoder._(fingerprint: true);
    final (kind, tree) = enc._own(node);
    final v = hashTree(kind, tree);
    _memo[node] = v;
    return v;
  }
}

extension EditDocumentFp on EditDocument {
  int get fp => DocumentFingerprint.of(this);
}

extension LocalAdjustmentFp on LocalAdjustment {
  int get fp => DocumentFingerprint.of(this);
}

extension MaskComponentFp on MaskComponent {
  int get fp => DocumentFingerprint.of(this);
}

extension StrokeFp on Stroke {
  int get fp => DocumentFingerprint.of(this);
}

extension RetouchItemFp on RetouchItem {
  int get fp => DocumentFingerprint.of(this);
}

extension RetouchLayerFp on RetouchLayer {
  int get fp => DocumentFingerprint.of(this);
}

extension SnapshotFp on Snapshot {
  int get fp => DocumentFingerprint.of(this);
}

// ═══════════════════════════════ 编码 ═══════════════════════════════

/// 文档 → 编码树（规范编码：固定键顺序；数用 Dart 的最短往返表示）。
///
/// 写文件时（[DocumentEncoder.write]）笔画点是 deflate + base64 字符串；快照里与本文件中更早
/// 内联写出的笔画 id 和指纹都相同的笔画写成 `{"ref", "fp"}`（§3.5.2）。算指纹时子对象换成
/// [FpRef]、笔画点是 [BinaryBlob]
final class DocumentEncoder implements ComponentEncodeContext {
  final bool _fingerprint;

  /// 已经内联写出的笔画：id → 指纹十六进制（局部调整的笔画、修饰笔画分开记）
  final _maskStrokes = <String, String>{};
  final _retouchStrokes = <String, String>{};
  bool _inSnapshot = false;

  /// 这次编码引用到的栅格资产，按第一次出现的顺序
  final assets = <String, AssetRef>{};

  DocumentEncoder._({required bool fingerprint}) : _fingerprint = fingerprint;

  DocumentEncoder.write() : this._(fingerprint: false);

  /// 子对象：写文件时完整编码，算指纹时用它的指纹
  Object? _child(Object node) =>
      _fingerprint ? FpRef(DocumentFingerprint.of(node)) : _own(node).$2;

  /// [node] 自己这一层的编码
  (FpKind, Object?) _own(Object node) => switch (node) {
    final EditDocument d => (FpKind.document, document(d)),
    final LocalAdjustment l =>
      l.unparsed != null ? (FpKind.unknown, l.unparsed!.value) : (FpKind.local, _local(l)),
    final UnknownComponent c => (FpKind.unknown, c.raw.value),
    final MaskComponent c => (FpKind.component, _component(c)),
    final Stroke s => (FpKind.stroke, _stroke(s)),
    final UnknownRetouchStroke s => (FpKind.unknown, s.raw.value),
    final RetouchStroke s => (FpKind.retouchStroke, _retouchStroke(s)),
    final RetouchLayer l =>
      l.unparsed != null ? (FpKind.unknown, l.unparsed!.value) : (FpKind.retouchLayer, _layer(l)),
    final UnknownSnapshot s => (FpKind.unknown, s.raw.value),
    final HistorySnapshot s => (FpKind.snapshot, _snapshot(s)),
    _ => throw ArgumentError('不是文档对象：${node.runtimeType}'),
  };

  Map<String, Object?> document(EditDocument d) => withExtras({
    'revision': d.revision,
    'develop': develop(d.develop),
    'geometry': geometry(d.geometry),
    'retouch': _retouchStack(d.retouch),
    'locals': [for (final l in d.locals) _child(l)],
    // 快照在局部调整之后：笔画引用只指向更早内联写出的笔画
    'snapshots': {
      for (final e in d.snapshots.entries) e.key.value: _child(e.value),
    },
    'output': _output(d.output),
  }, d.extras);

  // ── develop ──

  Map<String, Object?> develop(DevelopParams p) {
    final x = p.extras;
    return withExtras({
      'exposure': p.exposure,
      'temperature': p.temperature,
      'tint': p.tint,
      'contrast': p.contrast,
      'highlights': p.highlights,
      'shadows': p.shadows,
      'whites': p.whites,
      'blacks': p.blacks,
      'saturation': p.saturation,
      'vibrance': p.vibrance,
      'sharpenAmount': p.sharpenAmount,
      'sharpenRadius': p.sharpenRadius,
      'sharpenMasking': p.sharpenMasking,
      'denoiseLuma': p.denoiseLuma,
      'denoiseColor': p.denoiseColor,
      'lutNameA': p.lutNameA,
      'lutIntensityA': p.lutIntensityA,
      'lutNameB': p.lutNameB,
      'lutIntensityB': p.lutIntensityB,
      'curves': _curves(p.curves, x.nestedOf('curves')),
      'hsl': withExtras({
        'hues': [...p.hsl.hues],
        'sats': [...p.hsl.sats],
        'lums': [...p.hsl.lums],
      }, x.nestedOf('hsl')),
      'grain': _grain(p.grain, x.nestedOf('grain')),
    }, x);
  }

  static List<List<double>> _curve(ToneCurve c) => [
    for (final p in c.points) [p.x, p.y],
  ];

  Map<String, Object?> _curves(RgbCurves c, JsonExtras x) => withExtras({
    'master': _curve(c.master),
    'red': _curve(c.red),
    'green': _curve(c.green),
    'blue': _curve(c.blue),
    'luminance': _curve(c.luminance),
  }, x);

  Map<String, Object?> _grain(GrainParams g, JsonExtras x) => withExtras({
    'amount': g.amount,
    'size': g.size,
    'shadowThreshold': g.shadowThreshold,
    'highlightThreshold': g.highlightThreshold,
    'shadowStrength': g.shadowStrength,
    'highlightStrength': g.highlightStrength,
    'shadowSize': g.shadowSize,
    'highlightSize': g.highlightSize,
    'redRatio': g.redRatio,
    'blueRatio': g.blueRatio,
    'correlation': g.correlation,
    'colorPreservation': g.colorPreservation,
  }, x);

  // ── 几何 ──

  Map<String, Object?> geometry(DocumentGeometry g) {
    final x = g.extras;
    final l = g.lens, p = g.perspective;
    return withExtras({
      'lens': withExtras({
        'distortionEnabled': l.distortionEnabled,
        'k': [l.distortionK1, l.distortionK2, l.distortionK3, l.distortionK4, l.distortionK5],
        // 1 不写：没有用到缩放的文档，编码和指纹都和没有这个字段时一样
        if (l.distortionScale != 1.0) 'scale': l.distortionScale,
        'center': [l.opticalCenterX, l.opticalCenterY],
        'caEnabled': l.enabled,
        'caRed': l.caRed,
        'caBlue': l.caBlue,
        'vignettingEnabled': l.vignettingEnabled,
        'vignettingK': [l.vignettingK1, l.vignettingK2, l.vignettingK3],
      }, x.nestedOf('lens')),
      // 四角相对原始角的偏移（归一化），顺序：左上、右上、右下、左下
      'perspective': withExtras({
        'corners': [
          [p.topLeftX, p.topLeftY],
          [p.topRightX, p.topRightY],
          [p.bottomRightX, p.bottomRightY],
          [p.bottomLeftX, p.bottomLeftY],
        ],
      }, x.nestedOf('perspective')),
      'orient': withExtras({
        'quarterTurns': g.orient.quarterTurns,
        'straighten': g.orient.straighten,
        'flipH': g.orient.flipH,
        'flipV': g.orient.flipV,
      }, x.nestedOf('orient')),
      // oriented 空间的归一化矩形（语义与 v1 相同）
      'crop': withExtras({
        'x': g.crop.x,
        'y': g.crop.y,
        'w': g.crop.width,
        'h': g.crop.height,
      }, x.nestedOf('crop')),
    }, x);
  }

  Map<String, Object?> _output(OutputParams o) => withExtras({
    'sr': withExtras({
      'enabled': o.srEnabled,
      'scale': o.srScale,
    }, o.extras.nestedOf('sr')),
  }, o.extras);

  // ── 修饰层 ──

  Map<String, Object?> _retouchStack(RetouchStack s) => withExtras({
    'layers': [for (final l in s.layers) _child(l)],
  }, s.extras);

  Map<String, Object?> _layer(RetouchLayer l) => withExtras({
    'id': l.id.value,
    'name': l.name,
    'enabled': l.enabled,
    'opacity': l.opacity,
    'strokes': [for (final s in l.strokes) _retouchItem(s)],
  }, l.extras);

  Object? _retouchItem(RetouchItem s) {
    if (s is UnknownRetouchStroke) return _fingerprint ? _child(s) : s.raw.value;
    final rs = s as RetouchStroke;
    if (_fingerprint) return _child(rs);
    final hex = fpHex(DocumentFingerprint.of(rs));
    if (_inSnapshot && _retouchStrokes[rs.id.value] == hex) {
      return {'ref': rs.id.value, 'fp': hex};
    }
    _retouchStrokes[rs.id.value] = hex;
    return _retouchStroke(rs);
  }

  Map<String, Object?> _retouchStroke(RetouchStroke rs) {
    final tool = retouchToolById(rs.toolId);
    if (tool == null) throw ArgumentError('没有登记的修饰工具：${rs.toolId}');
    final s = rs.stroke;
    final x = s.extras;
    return withExtras({
      'id': s.id.value,
      'tool': rs.toolId,
      'toolV': rs.toolVersion,
      ..._strokeBody(s),
      'data': withExtras(tool.encodeData(rs.data), x.nestedOf('data')),
    }, x);
  }

  // ── 笔画 ──

  @override
  Object? stroke(Stroke s) {
    if (_fingerprint) return _child(s);
    final hex = fpHex(DocumentFingerprint.of(s));
    if (_inSnapshot && _maskStrokes[s.id.value] == hex) {
      return {'ref': s.id.value, 'fp': hex};
    }
    _maskStrokes[s.id.value] = hex;
    return _stroke(s);
  }

  Map<String, Object?> _stroke(Stroke s) =>
      withExtras({'id': s.id.value, ..._strokeBody(s)}, s.extras);

  Map<String, Object?> _strokeBody(Stroke s) {
    final x = s.extras;
    final packed = packPoints(s.points);
    return {
      'mode': s.mode.name,
      'radius': s.radius,
      'hardness': s.hardness,
      'flow': s.flow,
      'opacity': s.opacity,
      'pressure': withExtras({
        'size': s.pressure.size,
        'flow': s.pressure.flow,
        'curve': s.pressure.curve,
        'minSize': s.pressure.minSize,
        // 0 不写：没有用到流量下限的笔画，写出来的与加这个键之前逐字节相同
        if (s.pressure.minFlow != 0) 'minFlow': s.pressure.minFlow,
      }, x.nestedOf('pressure')),
      'pts': withExtras({
        'f': kPointsFormat,
        'n': s.points.length,
        'z': 'deflate',
        'b64': _fingerprint
            ? BinaryBlob(packed)
            : base64.encode(_deflate.encode(packed)),
      }, x.nestedOf('pts')),
    };
  }

  // ── 局部调整 ──

  Map<String, Object?> _local(LocalAdjustment l) => withExtras({
    'id': l.id.value,
    'name': l.name,
    'enabled': l.enabled,
    'amount': l.amount,
    'invert': l.invert,
    if (l.presetId != null) 'presetId': l.presetId,
    'components': [for (final c in l.components) _child(c)],
    'effect': _effect(l.effect),
  }, l.extras);

  Object? _effect(LocalEffect e) {
    if (e is UnknownEffect) return e.raw.value;
    final t = effectTypeOf(e);
    final out = <String, Object?>{'type': t.typeId, 'v': t.schemaVersion};
    t.encodeBodyOf(e, out);
    final extras = switch (e) {
      ParamsEffect(:final extras) => extras,
      HistoryRestoreEffect(:final extras) => extras,
      UnknownEffect() => JsonExtras.empty,
    };
    return withExtras(out, extras);
  }

  Map<String, Object?> _component(MaskComponent c) {
    final t = componentTypeOf(c);
    final out = <String, Object?>{
      'id': c.id.value,
      'type': t.typeId,
      'v': t.schemaVersion,
      'op': c.op.name,
      'enabled': c.enabled,
      'opacity': c.opacity,
    };
    t.encodeBodyOf(c, out, this);
    return withExtras(out, c.extras);
  }

  @override
  void asset(AssetRef a) {
    if (!_fingerprint) assets.putIfAbsent(a.id, () => a);
  }

  // ── 快照 ──

  Map<String, Object?> _snapshot(HistorySnapshot s) {
    final prev = _inSnapshot;
    _inSnapshot = true;
    try {
      return withExtras({
        'label': s.label,
        'at': s.at.toUtc().toIso8601String(),
        'fromRevision': s.fromRevision,
        'develop': develop(s.develop),
        'retouch': _retouchStack(s.retouch),
        'locals': [for (final l in s.locals) _child(l)],
      }, s.extras);
    } finally {
      _inSnapshot = prev;
    }
  }
}

// ═══════════════════════════════ 解码 ═══════════════════════════════

/// 快照里的笔画引用解析不了：整个快照变成 [UnknownSnapshot]（不能只让一个组件变成占位）
final class UnresolvedStrokeRef implements Exception {
  final String message;
  const UnresolvedStrokeRef(this.message);
  @override
  String toString() => 'UnresolvedStrokeRef($message)';
}

/// 编码树 → 文档。逐项容错（T3）：列表里读不懂的项变成 `Unknown*` 占位（保留原始 JSON），
/// 其余内容照常读出。document / develop / geometry / output 这些非列表的已知结构读不懂时抛
/// [FormatException]，由外层当作整份读失败（不覆盖原文件）
final class DocumentDecoder implements ComponentDecodeContext {
  /// 资产 id → 像素（资产表里能读出来的）
  final Uint8List? Function(String id) pixelsOf;

  /// 已经读到的内联笔画：id → (笔画, 指纹十六进制)
  final _maskStrokes = <String, (Stroke, String)>{};
  final _retouchStrokes = <String, (RetouchStroke, String)>{};
  bool _inSnapshot = false;

  /// 读不懂、变成占位的项（路径 + 原因），供日志和 UI
  final unknowns = <String>[];

  DocumentDecoder({required this.pixelsOf});

  EditDocument document(Object? json, SourceInfo source) {
    final r = JsonReader(json, 'document');
    final revision = r.intOr('revision', 0);
    final develop = this.develop(r.child('develop'));
    final geometry = this.geometry(r.child('geometry'));
    // 修饰层、局部调整先读：快照里的笔画引用指向它们
    final retouch = _retouchStack(r.child('retouch'), 'retouch');
    final locals = _locals(r.list('locals'), 'locals');
    final snapshots = _snapshots(r.raw('snapshots'));
    final output = _output(r.child('output'));
    return EditDocument(
      source: source,
      develop: develop,
      geometry: geometry,
      retouch: retouch,
      locals: locals,
      snapshots: snapshots,
      output: output,
      extras: r.extras(),
      revision: revision,
    );
  }

  // ── develop ──

  DevelopParams develop(JsonReader r) {
    final c = r.child('curves');
    ToneCurve curve(String k) {
      final pts = c.list(k);
      if (pts.length < 2) throw FormatException('curves.$k 至少两个点');
      return ToneCurve([
        for (var i = 0; i < pts.length; i++)
          () {
            final v = JsonReader.vec2Of(pts[i], 'curves.$k[$i]');
            return Offset2(v.x, v.y);
          }(),
      ]);
    }

    final curves = RgbCurves(
      master: curve('master'),
      red: curve('red'),
      green: curve('green'),
      blue: curve('blue'),
      luminance: curve('luminance'),
    );
    final h = r.child('hsl');
    final hsl = HslBands(
      hues: h.doubles('hues', length: 8),
      sats: h.doubles('sats', length: 8),
      lums: h.doubles('lums', length: 8),
    );
    final g = r.child('grain');
    final grain = GrainParams(
      amount: g.dbl('amount'),
      size: g.dbl('size'),
      shadowThreshold: g.dbl('shadowThreshold'),
      highlightThreshold: g.dbl('highlightThreshold'),
      shadowStrength: g.dbl('shadowStrength'),
      highlightStrength: g.dbl('highlightStrength'),
      shadowSize: g.dbl('shadowSize'),
      highlightSize: g.dbl('highlightSize'),
      redRatio: g.dbl('redRatio'),
      blueRatio: g.dbl('blueRatio'),
      correlation: g.dbl('correlation'),
      colorPreservation: g.dbl('colorPreservation'),
    );
    return DevelopParams(
      exposure: r.dbl('exposure'),
      temperature: r.integer('temperature'),
      tint: r.dbl('tint'),
      contrast: r.dbl('contrast'),
      highlights: r.dbl('highlights'),
      shadows: r.dbl('shadows'),
      whites: r.dbl('whites'),
      blacks: r.dbl('blacks'),
      saturation: r.dbl('saturation'),
      vibrance: r.dbl('vibrance'),
      sharpenAmount: r.dbl('sharpenAmount'),
      sharpenRadius: r.dbl('sharpenRadius'),
      sharpenMasking: r.dbl('sharpenMasking'),
      denoiseLuma: r.dbl('denoiseLuma'),
      denoiseColor: r.dbl('denoiseColor'),
      lutNameA: r.str('lutNameA'),
      lutIntensityA: r.dbl('lutIntensityA'),
      lutNameB: r.str('lutNameB'),
      lutIntensityB: r.dbl('lutIntensityB'),
      curves: curves,
      hsl: hsl,
      grain: grain,
      extras: r.extras(),
    );
  }

  // ── 几何 ──

  DocumentGeometry geometry(JsonReader r) {
    final l = r.child('lens');
    final k = l.doubles('k', length: 5);
    final center = l.doubles('center', length: 2);
    final vk = l.doubles('vignettingK', length: 3);
    final scale = l.dblOr('scale', 1);
    if (scale <= 0) throw FormatException('lens.scale 应为正数：$scale');
    final lens = LensCorrectionParams(
      enabled: l.boolean('caEnabled'),
      caRed: l.dbl('caRed'),
      caBlue: l.dbl('caBlue'),
      distortionEnabled: l.boolean('distortionEnabled'),
      distortionK1: k[0],
      distortionK2: k[1],
      distortionK3: k[2],
      distortionK4: k[3],
      distortionK5: k[4],
      distortionScale: scale,
      opticalCenterX: center[0],
      opticalCenterY: center[1],
      vignettingEnabled: l.boolean('vignettingEnabled'),
      vignettingK1: vk[0],
      vignettingK2: vk[1],
      vignettingK3: vk[2],
    );
    final p = r.child('perspective');
    final corners = p.list('corners');
    if (corners.length != 4) throw const FormatException('perspective.corners 应有 4 项');
    final cs = [
      for (var i = 0; i < 4; i++) JsonReader.vec2Of(corners[i], 'perspective.corners[$i]'),
    ];
    final o = r.child('orient');
    final quarterTurns = o.integer('quarterTurns');
    if (quarterTurns < 0 || quarterTurns > 3) {
      throw FormatException('orient.quarterTurns 应为 0..3：$quarterTurns');
    }
    final c = r.child('crop');
    return DocumentGeometry(
      lens: lens,
      perspective: PerspectiveParams(
        topLeftX: cs[0].x,
        topLeftY: cs[0].y,
        topRightX: cs[1].x,
        topRightY: cs[1].y,
        bottomRightX: cs[2].x,
        bottomRightY: cs[2].y,
        bottomLeftX: cs[3].x,
        bottomLeftY: cs[3].y,
      ),
      orient: OrientGeometry(
        quarterTurns: quarterTurns,
        straighten: o.dbl('straighten'),
        flipH: o.boolean('flipH'),
        flipV: o.boolean('flipV'),
      ),
      crop: CropBox(x: c.dbl('x'), y: c.dbl('y'), width: c.dbl('w'), height: c.dbl('h')),
      extras: r.extras(),
    );
  }

  OutputParams _output(JsonReader r) {
    final sr = r.child('sr');
    return OutputParams(
      srEnabled: sr.boolean('enabled'),
      srScale: sr.integer('scale'),
      extras: r.extras(),
    );
  }

  // ── 修饰层 ──

  RetouchStack _retouchStack(JsonReader r, String path) {
    final raw = r.list('layers');
    final layers = <RetouchLayer>[];
    for (var i = 0; i < raw.length; i++) {
      try {
        layers.add(_layer(raw[i], '$path.layers[$i]'));
      } on UnresolvedStrokeRef {
        rethrow;
      } catch (e) {
        unknowns.add('$path.layers[$i]: $e');
        layers.add(RetouchLayer.unparsedItem(RawJson(raw[i], reason: '$e'), i));
      }
    }
    return RetouchStack(layers: layers, extras: r.extras());
  }

  RetouchLayer _layer(Object? json, String path) {
    final r = JsonReader(json, path);
    final id = _id(r, NodeId.retouchLayer);
    final name = r.str('name');
    final enabled = r.boolean('enabled');
    final opacity = r.dbl('opacity');
    final raw = r.list('strokes');
    final strokes = <RetouchItem>[];
    for (var i = 0; i < raw.length; i++) {
      try {
        strokes.add(_retouchItem(raw[i], '$path.strokes[$i]'));
      } on UnresolvedStrokeRef {
        rethrow;
      } catch (e) {
        unknowns.add('$path.strokes[$i]: $e');
        strokes.add(UnknownRetouchStroke(RawJson(raw[i], reason: '$e')));
      }
    }
    return RetouchLayer(
      id: id,
      name: name,
      enabled: enabled,
      opacity: opacity,
      strokes: strokes,
      extras: r.extras(),
    );
  }

  RetouchItem _retouchItem(Object? json, String path) {
    if (_isRef(json)) {
      final (id, fp) = _ref(json, path);
      final hit = _retouchStrokes[id];
      if (hit == null || hit.$2 != fp) {
        throw UnresolvedStrokeRef('$path：修饰笔画 $id（fp $fp）没有对应的内联笔画');
      }
      return hit.$1;
    }
    final r = JsonReader(json, path);
    final toolId = r.str('tool');
    final toolV = r.integer('toolV');
    final tool = retouchToolById(toolId);
    if (tool == null) throw FormatException('未知的修饰工具：$toolId');
    if (toolV > tool.version || toolV < 1) {
      throw FormatException('修饰工具 $toolId 的版本 $toolV 比本版本认识的（${tool.version}）新');
    }
    final body = _strokeFields(r);
    final data = tool.decodeData(r.child('data'));
    final rs = RetouchStroke(
      stroke: body(r.extras()),
      toolId: toolId,
      toolVersion: toolV,
      data: data,
    );
    _retouchStrokes[rs.id.value] = (rs, fpHex(DocumentFingerprint.of(rs)));
    return rs;
  }

  // ── 笔画 ──

  @override
  Stroke stroke(Object? json, String path) {
    if (_isRef(json)) {
      final (id, fp) = _ref(json, path);
      final hit = _maskStrokes[id];
      if (hit == null || hit.$2 != fp) {
        throw UnresolvedStrokeRef('$path：笔画 $id（fp $fp）没有对应的内联笔画');
      }
      return hit.$1;
    }
    final r = JsonReader(json, path);
    final s = _strokeFields(r)(r.extras());
    _maskStrokes[s.id.value] = (s, fpHex(DocumentFingerprint.of(s)));
    return s;
  }

  bool _isRef(Object? json) =>
      _inSnapshot && json is Map && json.length == 2 && json.containsKey('ref');

  (String, String) _ref(Object? json, String path) {
    final r = JsonReader(json, path);
    return (r.str('ref'), r.str('fp'));
  }

  /// 读笔画字段（[r] 的其余键由调用方先读完，再把 extras 交给返回的函数）
  Stroke Function(JsonExtras) _strokeFields(JsonReader r) {
    final id = _id(r, NodeId.stroke);
    final mode = r.enumOf('mode', StrokeMode.values);
    final radius = r.dbl('radius');
    if (radius < 0) throw FormatException('radius 为负：$radius');
    final hardness = r.dbl('hardness');
    final flow = r.dbl('flow');
    final opacity = r.dbl('opacity');
    final pr = r.child('pressure');
    final pressure = PressureMapping(
      size: pr.boolean('size'),
      flow: pr.boolean('flow'),
      curve: PressureMapping.normalizedCurve(pr.str('curve')),
      // 钳到 [0, 1]：逐点的半径不能超过 radius（外包按 radius 算）
      minSize: pr.dbl('minSize').clamp(0.0, 1.0).toDouble(),
      minFlow: pr.dblOr('minFlow', 0).clamp(0.0, 1.0).toDouble(),
    );
    final pts = r.child('pts');
    final f = pts.str('f');
    if (f != kPointsFormat) throw FormatException('不认识的点格式：$f');
    final z = pts.str('z');
    if (z != 'deflate') throw FormatException('不认识的压缩：$z');
    final n = pts.integer('n');
    if (n < 0) throw FormatException('点数为负：$n');
    final List<int> inflated;
    try {
      inflated = _deflate.decode(base64.decode(pts.str('b64')));
    } catch (e) {
      throw FormatException('pts 解压失败：$e');
    }
    final points = unpackPoints(Uint8List.fromList(inflated), n);
    return (extras) => Stroke(
      id: id,
      mode: mode,
      radius: radius,
      hardness: hardness,
      flow: flow,
      opacity: opacity,
      pressure: pressure,
      points: points,
      extras: extras,
    );
  }

  // ── 局部调整 ──

  List<LocalAdjustment> _locals(List<Object?> raw, String path) {
    final out = <LocalAdjustment>[];
    for (var i = 0; i < raw.length; i++) {
      try {
        out.add(_local(raw[i], '$path[$i]'));
      } on UnresolvedStrokeRef {
        rethrow;
      } catch (e) {
        unknowns.add('$path[$i]: $e');
        out.add(LocalAdjustment.unparsedItem(RawJson(raw[i], reason: '$e'), i));
      }
    }
    return out;
  }

  LocalAdjustment _local(Object? json, String path) {
    final r = JsonReader(json, path);
    final id = _id(r, NodeId.local);
    final name = r.str('name');
    final enabled = r.boolean('enabled');
    final amount = r.dbl('amount');
    final invert = r.boolean('invert');
    final presetId = r.strOrNull('presetId');
    final rawComponents = r.list('components');
    final components = [
      for (var i = 0; i < rawComponents.length; i++)
        _component(rawComponents[i], '$path.components[$i]'),
    ];
    final effect = _effect(r.raw('effect'), '$path.effect');
    return LocalAdjustment(
      id: id,
      name: name,
      enabled: enabled,
      amount: amount,
      invert: invert,
      components: components,
      effect: effect,
      presetId: presetId,
      extras: r.extras(),
    );
  }

  LocalEffect _effect(Object? json, String path) {
    // 不是对象：整个局部调整读不懂（交给外层变成占位）
    final r = JsonReader(json, path);
    try {
      final type = r.str('type');
      final v = r.integer('v');
      final t = effectTypeById(type);
      if (t == null) throw FormatException('未知的局部效果：$type');
      if (v > t.schemaVersion || v < 1) {
        throw FormatException('局部效果 $type 的版本 $v 比本版本认识的（${t.schemaVersion}）新');
      }
      return t.decode(r);
    } catch (e) {
      unknowns.add('$path: $e');
      return UnknownEffect(RawJson(json, reason: '$e'));
    }
  }

  MaskComponent _component(Object? json, String path) {
    try {
      final r = JsonReader(json, path);
      final id = _id(r, NodeId.component);
      final type = r.str('type');
      final v = r.integer('v');
      final t = componentTypeById(type);
      if (t == null) throw FormatException('未知的组件类型：$type');
      if (v > t.schemaVersion || v < 1) {
        throw FormatException('组件 $type 的版本 $v 比本版本认识的（${t.schemaVersion}）新');
      }
      final h = ComponentHeader(
        id,
        r.enumOf('op', MaskOp.values),
        r.boolean('enabled'),
        r.dbl('opacity'),
      );
      return t.decode(h, r, this);
    } on UnresolvedStrokeRef {
      rethrow;
    } on MissingAssetException catch (e) {
      unknowns.add('$path: 资产 ${e.assetId} 缺失');
      return UnknownComponent(
        RawJson(json, reason: UnknownComponent.missingAssetReason),
      );
    } catch (e) {
      unknowns.add('$path: $e');
      return UnknownComponent(RawJson(json, reason: '$e'));
    }
  }

  @override
  AssetRef? asset(String id, int width, int height) {
    final px = pixelsOf(id);
    if (px == null || px.length != width * height) return null;
    return AssetRef(id, width, height, px);
  }

  // ── 快照 ──

  Map<NodeId, Snapshot> _snapshots(Object? raw) {
    if (raw is! Map) throw FormatException('snapshots 应为对象：${raw.runtimeType}');
    final out = <NodeId, Snapshot>{};
    for (final e in raw.entries) {
      final key = NodeId(e.key as String);
      final path = 'snapshots.${e.key}';
      try {
        if (!key.isValid || key.prefix != NodeId.snapshot) {
          throw FormatException('快照 id 无效：${e.key}');
        }
        out[key] = _snapshot(e.value, path);
      } catch (err) {
        unknowns.add('$path: $err');
        out[key] = UnknownSnapshot(RawJson(e.value, reason: '$err'));
      }
    }
    return out;
  }

  HistorySnapshot _snapshot(Object? json, String path) {
    final prev = _inSnapshot;
    _inSnapshot = true;
    try {
      final r = JsonReader(json, path);
      final label = r.str('label');
      final at = DateTime.parse(r.str('at')).toUtc();
      final fromRevision = r.integer('fromRevision');
      final develop = this.develop(r.child('develop'));
      final retouch = _retouchStack(r.child('retouch'), '$path.retouch');
      final locals = _locals(r.list('locals'), '$path.locals');
      return HistorySnapshot(
        label: label,
        at: at,
        fromRevision: fromRevision,
        develop: develop,
        retouch: retouch,
        locals: locals,
        extras: r.extras(),
      );
    } finally {
      _inSnapshot = prev;
    }
  }

  NodeId _id(JsonReader r, String prefix) {
    final id = NodeId(r.str('id'));
    if (!id.isValid || id.prefix != prefix) {
      throw FormatException('id 无效（应以 ${prefix}_ 开头）：${id.value}');
    }
    return id;
  }
}

/// [Vec2] 的 JSON（`[x, y]`），给迁移和测试用
List<double> vecJson(Vec2 v) => vec2Json(v);
