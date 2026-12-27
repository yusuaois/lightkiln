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

/// Packed format of stroke points: x, y (float32 LE), p (uint8), dt (uint16 LE), 11 bytes per
/// point.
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
    throw FormatException('pts has ${bytes.length} bytes, expected $n × $_pointBytes');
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
    throw FormatException('pts: ${e.message}');
  }
}

// ---- Fingerprints ----

/// Content fingerprints: a 64-bit hash of the encoded object without the keys in
/// [renderIrrelevant].
///
/// Child objects contribute their own fingerprint, memoized on the immutable object, so changing a
/// stroke recomputes only the path from it to the root.
abstract final class DocumentFingerprint {
  static final _memo = Expando<int>('fp');

  /// Fingerprint of [node], which is an [EditDocument], [LocalAdjustment], [MaskComponent],
  /// [Stroke], [RetouchItem], [RetouchLayer] or [Snapshot].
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

// ---- Encoding ----

/// Encodes a document as a tree with fixed key order and Dart's shortest round-trip numbers.
///
/// In files stroke points are deflated base64 strings, and a stroke inside a snapshot whose id and
/// fingerprint equal one written earlier becomes `{"ref", "fp"}`. For fingerprints children are
/// [FpRef] and stroke points [BinaryBlob].
final class DocumentEncoder implements ComponentEncodeContext {
  final bool _fingerprint;

  /// Strokes already written in full: id → fingerprint in hex, separately for mask and retouch
  /// strokes.
  final _maskStrokes = <String, String>{};
  final _retouchStrokes = <String, String>{};
  bool _inSnapshot = false;

  /// Raster assets referenced by this encoding, in the order of first use.
  final assets = <String, AssetRef>{};

  DocumentEncoder._({required bool fingerprint}) : _fingerprint = fingerprint;

  DocumentEncoder.write() : this._(fingerprint: false);

  /// A child: encoded in full for files, as its fingerprint for fingerprints.
  Object? _child(Object node) =>
      _fingerprint ? FpRef(DocumentFingerprint.of(node)) : _own(node).$2;

  /// Encoding of [node] at its own level.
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
    _ => throw ArgumentError('not a document object: ${node.runtimeType}'),
  };

  Map<String, Object?> document(EditDocument d) => withExtras({
    'revision': d.revision,
    'develop': develop(d.develop),
    'geometry': geometry(d.geometry),
    'retouch': _retouchStack(d.retouch),
    'locals': [for (final l in d.locals) _child(l)],
    // After the locals: stroke references point only to strokes written earlier.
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

  // ---- Geometry ----

  Map<String, Object?> geometry(DocumentGeometry g) {
    final x = g.extras;
    final l = g.lens, p = g.perspective;
    return withExtras({
      'lens': withExtras({
        'distortionEnabled': l.distortionEnabled,
        'k': [l.distortionK1, l.distortionK2, l.distortionK3, l.distortionK4, l.distortionK5],
        // Not written when 1, so that documents without a scale keep their encoding and
        // fingerprint.
        if (l.distortionScale != 1.0) 'scale': l.distortionScale,
        'center': [l.opticalCenterX, l.opticalCenterY],
        'caEnabled': l.enabled,
        'caRed': l.caRed,
        'caBlue': l.caBlue,
        'vignettingEnabled': l.vignettingEnabled,
        'vignettingK': [l.vignettingK1, l.vignettingK2, l.vignettingK3],
      }, x.nestedOf('lens')),
      // Offsets from the original corners, normalized: top left, top right, bottom right, bottom
      // left.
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
      // Normalized rectangle in oriented space, as in v1.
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

  // ---- Retouch layers ----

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
    if (tool == null) throw ArgumentError('retouch tool is not registered: ${rs.toolId}');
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

  // ---- Strokes ----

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
        // Not written when 0, so that strokes without a minimum flow keep their encoding.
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

  // ---- Local adjustments ----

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

  // ---- Snapshots ----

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

// ---- Decoding ----

/// Thrown when a stroke reference in a snapshot cannot be resolved. The whole snapshot then becomes
/// an [UnknownSnapshot], not one component of it.
final class UnresolvedStrokeRef implements Exception {
  final String message;
  const UnresolvedStrokeRef(this.message);
  @override
  String toString() => 'UnresolvedStrokeRef($message)';
}

/// Decodes a tree to a document, item by item.
///
/// Unreadable items of a list become `Unknown*` placeholders with their original JSON, and the rest
/// is read as usual. An unreadable known structure (document, develop, geometry, output) throws
/// [FormatException]: the caller treats the whole file as unreadable and does not overwrite it.
final class DocumentDecoder implements ComponentDecodeContext {
  /// Asset id → pixels, for assets that could be read.
  final Uint8List? Function(String id) pixelsOf;

  /// Strokes read in full so far: id → (stroke, fingerprint in hex).
  final _maskStrokes = <String, (Stroke, String)>{};
  final _retouchStrokes = <String, (RetouchStroke, String)>{};
  bool _inSnapshot = false;

  /// Items that became placeholders, with path and reason, for logs and the UI.
  final unknowns = <String>[];

  DocumentDecoder({required this.pixelsOf});

  EditDocument document(Object? json, SourceInfo source) {
    final r = JsonReader(json, 'document');
    final revision = r.intOr('revision', 0);
    final develop = this.develop(r.child('develop'));
    final geometry = this.geometry(r.child('geometry'));
    // Before the snapshots, whose stroke references point to these.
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
      if (pts.length < 2) throw FormatException('curves.$k needs at least two points');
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

  // ---- Geometry ----

  DocumentGeometry geometry(JsonReader r) {
    final l = r.child('lens');
    final k = l.doubles('k', length: 5);
    final center = l.doubles('center', length: 2);
    final vk = l.doubles('vignettingK', length: 3);
    final scale = l.dblOr('scale', 1);
    if (scale <= 0) throw FormatException('lens.scale should be positive: $scale');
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
    if (corners.length != 4) throw const FormatException('perspective.corners should have 4 items');
    final cs = [
      for (var i = 0; i < 4; i++) JsonReader.vec2Of(corners[i], 'perspective.corners[$i]'),
    ];
    final o = r.child('orient');
    final quarterTurns = o.integer('quarterTurns');
    if (quarterTurns < 0 || quarterTurns > 3) {
      throw FormatException('orient.quarterTurns should be 0..3: $quarterTurns');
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

  // ---- Retouch layers ----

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
        throw UnresolvedStrokeRef('$path: no stroke written in full for retouch stroke $id (fp $fp)');
      }
      return hit.$1;
    }
    final r = JsonReader(json, path);
    final toolId = r.str('tool');
    final toolV = r.integer('toolV');
    final tool = retouchToolById(toolId);
    if (tool == null) throw FormatException('unknown retouch tool: $toolId');
    if (toolV > tool.version || toolV < 1) {
      throw FormatException('retouch tool $toolId has version $toolV, newer than the supported ${tool.version}');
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

  // ---- Strokes ----

  @override
  Stroke stroke(Object? json, String path) {
    if (_isRef(json)) {
      final (id, fp) = _ref(json, path);
      final hit = _maskStrokes[id];
      if (hit == null || hit.$2 != fp) {
        throw UnresolvedStrokeRef('$path: no stroke written in full for stroke $id (fp $fp)');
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

  /// Reads the fields of a stroke. The caller reads its other keys of [r] first, then passes the
  /// extras to the returned function.
  Stroke Function(JsonExtras) _strokeFields(JsonReader r) {
    final id = _id(r, NodeId.stroke);
    final mode = r.enumOf('mode', StrokeMode.values);
    final radius = r.dbl('radius');
    if (radius < 0) throw FormatException('radius is negative: $radius');
    final hardness = r.dbl('hardness');
    final flow = r.dbl('flow');
    final opacity = r.dbl('opacity');
    final pr = r.child('pressure');
    final pressure = PressureMapping(
      size: pr.boolean('size'),
      flow: pr.boolean('flow'),
      curve: PressureMapping.normalizedCurve(pr.str('curve')),
      // Clamped to 0–1: no point may exceed radius, which the bounding boxes rely on.
      minSize: pr.dbl('minSize').clamp(0.0, 1.0).toDouble(),
      minFlow: pr.dblOr('minFlow', 0).clamp(0.0, 1.0).toDouble(),
    );
    final pts = r.child('pts');
    final f = pts.str('f');
    if (f != kPointsFormat) throw FormatException('unknown point format: $f');
    final z = pts.str('z');
    if (z != 'deflate') throw FormatException('unknown compression: $z');
    final n = pts.integer('n');
    if (n < 0) throw FormatException('point count is negative: $n');
    final List<int> inflated;
    try {
      inflated = _deflate.decode(base64.decode(pts.str('b64')));
    } catch (e) {
      throw FormatException('cannot decompress pts: $e');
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

  // ---- Local adjustments ----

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
    // Not an object: the whole local adjustment is unreadable, and the caller makes it a
    // placeholder.
    final r = JsonReader(json, path);
    try {
      final type = r.str('type');
      final v = r.integer('v');
      final t = effectTypeById(type);
      if (t == null) throw FormatException('unknown local effect: $type');
      if (v > t.schemaVersion || v < 1) {
        throw FormatException('local effect $type has version $v, newer than the supported ${t.schemaVersion}');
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
      if (t == null) throw FormatException('unknown component type: $type');
      if (v > t.schemaVersion || v < 1) {
        throw FormatException('component $type has version $v, newer than the supported ${t.schemaVersion}');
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
      unknowns.add('$path: asset ${e.assetId} is missing');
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

  // ---- Snapshots ----

  Map<NodeId, Snapshot> _snapshots(Object? raw) {
    if (raw is! Map) throw FormatException('snapshots should be an object: ${raw.runtimeType}');
    final out = <NodeId, Snapshot>{};
    for (final e in raw.entries) {
      final key = NodeId(e.key as String);
      final path = 'snapshots.${e.key}';
      try {
        if (!key.isValid || key.prefix != NodeId.snapshot) {
          throw FormatException('invalid snapshot id: ${e.key}');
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
      throw FormatException('invalid id (should start with ${prefix}_): ${id.value}');
    }
    return id;
  }
}

/// JSON of a [Vec2] (`[x, y]`), for migrations and tests.
List<double> vecJson(Vec2 v) => vec2Json(v);
