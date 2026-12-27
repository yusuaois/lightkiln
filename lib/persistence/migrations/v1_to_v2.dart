import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show Rect;

import '../../core/document/document.dart';
import '../../core/geometry/geometry_chain.dart';
import '../../core/geometry/raster_frame.dart';
import '../../core/geometry/vec.dart';
import '../../core/models/grain_params.dart';
import '../../core/models/hsl_bands.dart';
import '../../core/models/lens_correction_params.dart';
import '../../core/models/perspective_params.dart';
import '../../core/models/rgb_curves.dart';
import '../../core/models/tethered_shot.dart';
import '../../core/registry/registry.dart';
import '../asset_store.dart';
import '../codec_v2/fingerprint.dart';
import '../codec_v2/sidecar_v2.dart';
import '../sidecar_envelope.dart';

/// Migration from v1 to v2.
///
/// Keeps the positions the v1 renderer actually produced, not the stored numbers: v1 data goes
/// through a [GeometryChain] built from the v1 parameters, and its canonical coordinates render to
/// the same place.
///
/// The v1 format is frozen, so this file has its own reading rules, as tolerant as those of
/// `SidecarService`: unreadable locals, masks and marks become placeholders or go to the extras.
/// Pure functions; the caller reads the needed rasters into [MigrationContext.assetPixels] first.
/// Ids derive from the content, so a file always migrates to the same document.
final class V1ToV2 extends SidecarMigration {
  const V1ToV2();

  @override
  int get fromVersion => 1;

  @override
  Map<String, dynamic> migrate(Map<String, dynamic> json, MigrationContext ctx) {
    final source = ctx.source;
    if (source == null) {
      throw StateError('the v1 → v2 migration needs the size of the source image (SourceInfo)');
    }
    final file = toModel(json, source, ctx.assetPixels);
    return SidecarV2Codec.encodeEmbedded(file);
  }

  /// Converts v1 JSON to the v2 file model: the first half of [migrate], used directly by tests.
  static SidecarV2 toModel(
    Map<String, dynamic> json,
    SourceInfo source,
    Map<String, Uint8List> assetPixels,
  ) => _Migrator(json, source, assetPixels).run();
}

/// Top-level keys of a v1 sidecar. All others go verbatim to the top-level extras of v2.
const _v1TopKeys = {'version', 'params', 'rating', 'flag', 'savedAt', 'assets'};

/// Known keys of the v1 `params`. All others go to `document.extras.v1UnknownParams`.
const _v1ParamKeys = {
  'exposure', 'temperature', 'tint', 'contrast', 'highlights', 'shadows', //
  'whites', 'blacks', 'saturation', 'vibrance', 'sharpenAmount',
  'sharpenRadius', 'sharpenMasking', 'denoiseLuma', 'denoiseColor',
  'lutNameA', 'lutIntensity', 'lutNameB', 'lutIntensityB', 'curves', 'hsl',
  'grain', 'crop', 'locals', 'lensCorrection', 'perspective', 'srEnabled',
  'srScale', 'brushMarks',
};

/// Ids of the v1 brushes, in the order of brush_manifest, which breaks ties of createdAt.
const _v1Brushes = [
  'spot_removal',
  'healing',
  'spot_heal',
  'dodge_burn',
  'sponge',
  'history_brush',
];

/// Marks without createdAt: v1 composited them before all others.
final _missingCreatedAt = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

/// A v1 mark: the fields common to all brushes and its effect parameters.
final class _V1Mark {
  final Vec2 target; // Normalized in lens-corrected space
  final Vec2 source; // Normalized in lens-corrected space; equals target for effect brushes
  final double radius; // Relative to the width of lens-corrected space
  final double hardness;
  final DateTime createdAt;

  /// Parameters stored by effect brushes (dodge / burn: mode, range, exposure; sponge: mode, flow).
  ///
  /// Used to group strokes into local adjustments.
  final String effectKey;
  final Map<String, Object?> effect;

  const _V1Mark(
    this.target,
    this.source,
    this.radius,
    this.hardness,
    this.createdAt, [
    this.effectKey = '',
    this.effect = const {},
  ]);
}

/// A v1 stroke: consecutive marks of one brush with equal createdAt.
final class _V1Stroke {
  final String brush;
  final int order; // Brush order × 1e6 + position in the list; breaks ties of createdAt
  final List<_V1Mark> marks;
  final List<Object?> raw; // Original JSON, kept in the extras when the conversion fails
  _V1Stroke(this.brush, this.order, this.marks, this.raw);
  DateTime get createdAt => marks.first.createdAt;
  String get effectKey => marks.first.effectKey;
}

final class _Migrator {
  final Map<String, dynamic> json;
  final SourceInfo source;
  final Map<String, Uint8List> assetPixels;
  late final _Ids _ids;
  late final GeometryChain _chain;

  /// v1 data that cannot be converted and is kept verbatim.
  final _unknownBrushMarks = <String, List<Object?>>{};
  final _unknownParams = <String, Object?>{};

  _Migrator(this.json, this.source, this.assetPixels);

  SidecarV2 run() {
    _ids = _Ids(jsonEncode(json));
    final pRaw = json['params'];
    if (pRaw != null && pRaw is! Map<String, dynamic>) {
      throw FormatException('params should be an object: ${pRaw.runtimeType}');
    }
    final p = (pRaw as Map<String, dynamic>?) ?? const <String, dynamic>{};
    for (final e in p.entries) {
      if (!_v1ParamKeys.contains(e.key)) _unknownParams[e.key] = e.value;
    }

    final develop = _develop(p);
    final geometry = _geometry(p);
    _chain = GeometryChain.of(source, geometry.params);

    final (retouch, effectLocals) = _brushMarks(p['brushMarks']);
    final locals = [...effectLocals, ..._locals(p['locals'])];

    final docExtras = <String, Object?>{
      if (_unknownBrushMarks.isNotEmpty) 'v1UnknownBrushMarks': _unknownBrushMarks,
      if (_unknownParams.isNotEmpty) 'v1UnknownParams': _unknownParams,
    };
    final doc = EditDocument(
      source: source,
      develop: develop,
      geometry: geometry,
      retouch: retouch,
      locals: locals,
      output: OutputParams(
        srEnabled: p['srEnabled'] as bool? ?? false,
        srScale: (p['srScale'] as num?)?.toInt() ?? 2,
      ),
      extras: JsonExtras(docExtras),
    );

    // Rasters in use are embedded again when encoding. Entries used only by placeholders are
    // carried over.
    final table = json['assets'];
    final carried = <String, Object?>{};
    if (table is Map) {
      final live = SidecarV2Codec.liveAssetIds(doc);
      final placeholders = [
        for (final l in doc.locals) ...[
          if (l.unparsed != null) l.unparsed!.value,
          for (final c in l.components)
            if (c is UnknownComponent) c.raw.value,
        ],
        doc.extras.keys,
      ];
      for (final id in collectAssetRefs(placeholders)) {
        if (!live.contains(id) && table.containsKey(id)) carried[id] = table[id];
      }
    }

    final savedAt = json['savedAt'];
    return SidecarV2(
      document: doc,
      rating: (json['rating'] as num?)?.toInt() ?? 0,
      flag: switch (json['flag']) {
        'pick' => ShotFlag.pick,
        'reject' => ShotFlag.reject,
        _ => ShotFlag.none,
      },
      writer: RawJson({'migratedFrom': 1, 'savedAt': ?savedAt}),
      extras: JsonExtras({
        for (final e in json.entries)
          if (!_v1TopKeys.contains(e.key)) e.key: e.value,
      }),
      carriedAssets: carried,
    );
  }

  // ---- Global parameters: defaults and types as in the v1 `AdjustmentParams.fromJson` ----

  /// Negates a value but keeps 0, avoiding −0.0.
  static double _negate(double v) => v == 0 ? 0 : -v;

  DevelopParams _develop(Map<String, dynamic> j) {
    double d(String k, double fallback) => (j[k] as num?)?.toDouble() ?? fallback;
    return DevelopParams(
      exposure: d('exposure', 0),
      temperature: (j['temperature'] as num?)?.toInt() ?? 5500,
      tint: d('tint', 0),
      contrast: d('contrast', 0),
      highlights: d('highlights', 0),
      shadows: d('shadows', 0),
      whites: d('whites', 0),
      // In v1 a positive global blacks value darkened (raised the black point). Since v2 positive
      // brightens, as in Lightroom, so the sign flips to keep the look. Local blacks already
      // brightened when positive in v1.
      blacks: _negate(d('blacks', 0)),
      saturation: d('saturation', 0),
      vibrance: d('vibrance', 0),
      sharpenAmount: d('sharpenAmount', 0),
      sharpenRadius: d('sharpenRadius', 1),
      sharpenMasking: d('sharpenMasking', 0),
      denoiseLuma: d('denoiseLuma', 0),
      denoiseColor: d('denoiseColor', 0),
      lutNameA: j['lutNameA'] as String? ?? '',
      lutIntensityA: d('lutIntensity', 1),
      lutNameB: j['lutNameB'] as String? ?? '',
      lutIntensityB: d('lutIntensityB', 1),
      curves: j['curves'] != null
          ? RgbCurves.fromJson(j['curves'] as Map<String, dynamic>)
          : RgbCurves.identity,
      hsl: j['hsl'] != null
          ? HslBands.fromJson(j['hsl'] as Map<String, dynamic>)
          : HslBands.neutral,
      grain: j['grain'] != null
          ? GrainParams.fromJson(j['grain'] as Map<String, dynamic>)
          : GrainParams.neutral,
    );
  }

  DocumentGeometry _geometry(Map<String, dynamic> j) {
    final c = (j['crop'] as Map<String, dynamic>?) ?? const <String, dynamic>{};
    return DocumentGeometry(
      lens: j['lensCorrection'] != null
          ? LensCorrectionParams.fromJson(j['lensCorrection'] as Map<String, dynamic>)
          : LensCorrectionParams.neutral,
      perspective: j['perspective'] != null
          ? PerspectiveParams.fromJson(j['perspective'] as Map<String, dynamic>)
          : PerspectiveParams.identity,
      // v1 rendered orientation modulo 4.
      orient: OrientGeometry(
        quarterTurns: ((c['orientation'] as num?)?.toInt() ?? 0) % 4,
        straighten: (c['straighten'] as num?)?.toDouble() ?? 0,
        flipH: c['flipH'] as bool? ?? false,
        flipV: c['flipV'] as bool? ?? false,
      ),
      crop: CropBox(
        x: (c['x'] as num?)?.toDouble() ?? 0,
        y: (c['y'] as num?)?.toDouble() ?? 0,
        width: (c['width'] as num?)?.toDouble() ?? 1,
        height: (c['height'] as num?)?.toDouble() ?? 1,
      ),
    );
  }

  // ---- Local adjustments ----

  /// Full output size. v1 local adjustments are normalized to it.
  double get _outW => _chain.outputSize.width.toDouble();
  double get _outH => _chain.outputSize.height.toDouble();

  Vec2 _outPx(double nx, double ny) => Vec2(nx * _outW, ny * _outH);

  List<LocalAdjustment> _locals(Object? raw) {
    if (raw == null) return const [];
    if (raw is! List) throw FormatException('locals should be a list: ${raw.runtimeType}');
    final out = <LocalAdjustment>[];
    for (var i = 0; i < raw.length; i++) {
      final item = raw[i];
      final id = _ids.next(NodeId.local);
      try {
        out.add(_local(item as Map<String, dynamic>, id));
      } catch (e) {
        // Items unreadable in v1 are kept verbatim.
        out.add(
          LocalAdjustment.unparsedItem(
            RawJson({'id': id.value, 'v1Local': item}, reason: '$e'),
            i,
          ),
        );
      }
    }
    return out;
  }

  static const _v1LocalKeys = {'id', 'name', 'mask', 'params', 'enabled'};

  LocalAdjustment _local(Map<String, dynamic> j, NodeId id) {
    // As in the v1 LocalAdjustment.fromJson: when these are unreadable, the whole item becomes a
    // placeholder.
    j['id'] as String;
    final name = j['name'] as String;
    final mask = j['mask'] as Map<String, dynamic>;
    final params = _localParams(j['params'] as Map<String, dynamic>);
    final enabled = j['enabled'] as bool? ?? true;
    final components = _maskComponents(mask);
    final maskExtras = mask['type'] == 'brush'
        ? {
            for (final e in mask.entries)
              if (!const {'type', 'strokes', 'base'}.contains(e.key)) e.key: e.value,
          }
        : const <String, Object?>{};
    return LocalAdjustment(
      id: id,
      name: name,
      enabled: enabled,
      components: components,
      effect: ParamsEffect(params),
      extras: JsonExtras({
        for (final e in j.entries)
          if (!_v1LocalKeys.contains(e.key)) e.key: e.value,
        if (maskExtras.isNotEmpty) 'v1MaskExtras': maskExtras,
      }),
    );
  }

  static const _v1LocalParamKeys = {
    'exposure', 'contrast', 'highlights', 'shadows', 'whites', 'blacks', //
    'temperatureShift', 'temperature', 'tint', 'saturation', 'vibrance',
  };

  /// Like the v1 `LocalParams.fromJson`: a missing `temperatureShift` is read from the old
  /// `temperature`.
  LocalParamValues _localParams(Map<String, dynamic> j) {
    double d(String k) => (j[k] as num?)?.toDouble() ?? 0;
    final temp = ((j['temperatureShift'] ?? j['temperature']) as num?)?.toInt() ?? 0;
    final all = {
      'exposure': d('exposure'),
      'contrast': d('contrast'),
      'highlights': d('highlights'),
      'shadows': d('shadows'),
      'whites': d('whites'),
      'blacks': d('blacks'),
      'temperatureShift': temp.toDouble(),
      'tint': d('tint'),
      'saturation': d('saturation'),
      'vibrance': d('vibrance'),
    };
    return LocalParamValues(
      {
        for (final e in all.entries)
          if (e.value != localParamDefByKey[e.key]!.neutral) e.key: e.value,
      },
      extras: JsonExtras({
        for (final e in j.entries)
          if (!_v1LocalParamKeys.contains(e.key)) e.key: e.value,
      }),
    );
  }

  /// Converts a v1 mask to components.
  ///
  /// A mask that is unreadable or has points without a preimage goes verbatim into a `v1Mask`
  /// placeholder, which has no effect when rendering, like an unreadable mask in v1.
  List<MaskComponent> _maskComponents(Map<String, dynamic> mask) {
    try {
      return switch (mask['type']) {
        'linear' => [_linear(mask)],
        'radial' => [_radial(mask)],
        'brush' => _brush(mask),
        final t => throw FormatException('unknown v1 mask type: $t'),
      };
    } catch (e) {
      return [
        UnknownComponent(
          RawJson({
            'id': _ids.next(NodeId.component).value,
            'type': UnknownComponent.v1Mask,
            'v': 1,
            'op': 'add',
            'mask': mask,
          }, reason: '$e'),
        ),
      ];
    }
  }

  static const _v1LinearKeys = {'type', 'startX', 'startY', 'endX', 'endY'};
  static const _v1RadialKeys = {
    'type', 'centerX', 'centerY', 'radiusX', 'radiusY', 'rotation', //
    'feather', 'inverted',
  };

  Vec2 _toC(Vec2 outPx) =>
      _chain.toCanonical(outPx) ??
      (throw FormatException('output point $outPx is outside the domain of the geometry'));

  /// Converts a v1 linear gradient.
  ///
  /// v1 evaluated `t = dot(uv − s, d) / ‖d‖²` in output uv. In pixels the gradient is `G = S⁻¹·g`
  /// with S = diag(outW, outH) and g = d / ‖d‖², so `e_px = s_px + G / ‖G‖²`. Both anchors then go
  /// through toCanonical.
  MaskComponent _linear(Map<String, dynamic> m) {
    final sx = (m['startX'] as num?)?.toDouble() ?? 0.5;
    final sy = (m['startY'] as num?)?.toDouble() ?? 0.0;
    final ex = (m['endX'] as num?)?.toDouble() ?? 0.5;
    final ey = (m['endY'] as num?)?.toDouble() ?? 0.5;
    final dx = ex - sx, dy = ey - sy;
    final lenSq = dx * dx + dy * dy;
    final sPx = _outPx(sx, sy);
    final Vec2 ePx;
    if (lenSq < 1e-6) {
      // v1 renders a zero mask here. Convert the anchors as they are: a degenerate gradient is 0 in
      // v2 too.
      ePx = _outPx(ex, ey);
    } else {
      final g = Vec2(dx / lenSq / _outW, dy / lenSq / _outH);
      final gg = g.dot(g);
      ePx = sPx + g * (1 / gg);
    }
    return LinearGradientComponent(
      id: _ids.next(NodeId.component),
      start: _toC(sPx),
      end: _toC(ePx),
      extras: JsonExtras({
        for (final e in m.entries)
          if (!_v1LinearKeys.contains(e.key)) e.key: e.value,
      }),
    );
  }

  /// Converts a v1 radial gradient.
  ///
  /// The quadratic form in uv, `d = uᵀ·R(θ)·D·R(θ)ᵀ·u` with D = diag(1/rx², 1/ry²), becomes `Q =
  /// S⁻¹·M·S⁻¹` in pixels, whose eigenvectors give rx', ry' and θ' in the output. The center goes
  /// through toCanonical, radii and angle through the inverse of similarityAt(c). Feather and
  /// inversion mean the same.
  MaskComponent _radial(Map<String, dynamic> m) {
    final cx = (m['centerX'] as num).toDouble();
    final cy = (m['centerY'] as num).toDouble();
    final rx = math.max((m['radiusX'] as num).toDouble(), 1e-4);
    final ry = math.max((m['radiusY'] as num).toDouble(), 1e-4);
    final th = (m['rotation'] as num?)?.toDouble() ?? 0;
    final feather = (m['feather'] as num?)?.toDouble() ?? 0.5;
    final inverted = m['inverted'] as bool? ?? false;

    // M = R(θ)·D·R(θ)ᵀ
    final c = math.cos(th), s = math.sin(th);
    final ia = 1 / (rx * rx), ib = 1 / (ry * ry);
    final m00 = c * c * ia + s * s * ib;
    final m01 = c * s * (ia - ib);
    final m11 = s * s * ia + c * c * ib;
    // Q = S⁻¹·M·S⁻¹
    final q00 = m00 / (_outW * _outW);
    final q01 = m01 / (_outW * _outH);
    final q11 = m11 / (_outH * _outH);
    // Eigendecomposition: the eigenvalue λ1 along θ' gives rx' = 1/√λ1.
    final tp = 0.5 * math.atan2(2 * q01, q00 - q11);
    final cp = math.cos(tp), sp = math.sin(tp);
    final l1 = q00 * cp * cp + 2 * q01 * sp * cp + q11 * sp * sp;
    final l2 = q00 * sp * sp - 2 * q01 * sp * cp + q11 * cp * cp;
    final rxOut = 1 / math.sqrt(l1), ryOut = 1 / math.sqrt(l2);

    final center = _toC(_outPx(cx, cy));
    final sim = _chain.similarityAt(center) ??
        (throw FormatException('no Jacobian at the center $center of the radial gradient'));
    // Direction in canonical space: Qᵀ·u_θ'. Q is orthogonal, so Qᵀ = Q⁻¹, also with a reflection.
    final qt = Mat2(sim.q.a, sim.q.c, sim.q.b, sim.q.d);
    final dirC = qt.transform(Vec2(cp, sp));
    return RadialGradientComponent(
      id: _ids.next(NodeId.component),
      center: center,
      rx: rxOut / sim.scale,
      ry: ryOut / sim.scale,
      rotation: math.atan2(dirC.y, dirC.x),
      feather: feather,
      inverted: inverted,
      extras: JsonExtras({
        for (final e in m.entries)
          if (!_v1RadialKeys.contains(e.key)) e.key: e.value,
      }),
    );
  }

  /// Converts a v1 brush mask, which painted and erased strokes in order over an optional
  /// baseRaster.
  ///
  /// - The raster becomes the first component.
  /// - Consecutive paint strokes with equal edge refinement become one Brush(add).
  /// - An erase stroke removes from all coverage before it. Only the first component can hold it
  ///   directly; elsewhere it goes into a Brush(subtract), stored as paint: c·(1 − x) equals dstOut
  ///   per stroke.
  /// - The v1 flow limited the opacity of a stroke, so it becomes opacity, with flow = 1.
  /// - Without strokes and raster this is an old SAM adjustment whose raster was never saved:
  ///   placeholder `v1RasterNotSaved`.
  List<MaskComponent> _brush(Map<String, dynamic> m) {
    final strokes = [
      for (final s in (m['strokes'] as List?) ?? const [])
        _V1BrushStroke.parse(Map<String, dynamic>.from(s as Map)),
    ];
    final hasBase = m.containsKey('base');
    final out = <Object>[]; // MaskComponent | _BrushDraft
    final base = hasBase ? _base(m['base']) : null;
    if (base != null) out.add(base);
    // v1 rendered masks with autoMask strokes or a raster on the CPU, with the falloff of v2, and
    // all others on the GPU as blurred circles (see [_blurredTip]).
    final blurred = !strokes.any((s) => s.autoMask) && base is! RasterComponent;
    if (strokes.isEmpty && !hasBase) {
      return [
        UnknownComponent(
          RawJson({
            'id': _ids.next(NodeId.component).value,
            'type': UnknownComponent.v1RasterNotSaved,
            'v': 1,
            'op': 'add',
          }, reason: UnknownComponent.v1RasterNotSaved),
        ),
      ];
    }
    for (final s in strokes) {
      final last = out.isEmpty ? null : out.last;
      final key = s.autoMask ? (s.tolerance, s.edgeStrength) : null;
      if (last is _BrushDraft && last.key == key) {
        if (!s.erase && last.op == MaskOp.add) {
          last.strokes.add(_stroke(s, StrokeMode.paint, blurred));
          continue;
        }
        if (s.erase && last.op == MaskOp.add && out.length == 1) {
          last.strokes.add(_stroke(s, StrokeMode.erase, blurred));
          continue;
        }
        if (s.erase && last.op == MaskOp.subtract) {
          last.strokes.add(_stroke(s, StrokeMode.paint, blurred));
          continue;
        }
      }
      if (!s.erase) {
        out.add(_BrushDraft(MaskOp.add, key, [_stroke(s, StrokeMode.paint, blurred)]));
      } else if (out.isEmpty) {
        out.add(_BrushDraft(MaskOp.add, key, [_stroke(s, StrokeMode.erase, blurred)]));
      } else {
        out.add(_BrushDraft(MaskOp.subtract, key, [_stroke(s, StrokeMode.paint, blurred)]));
      }
    }
    return [
      for (final c in out)
        if (c is _BrushDraft)
          BrushComponent(
            id: _ids.next(NodeId.component),
            op: c.op,
            strokes: c.strokes,
            refine: c.key == null
                ? null
                : EdgeRefine(tolerance: c.key!.$1, edgeStrength: c.key!.$2),
          )
        else
          c as MaskComponent,
    ];
  }

  /// Converts a v1 local brush stroke with points in normalized output coordinates.
  ///
  /// Points `(nx·outW, ny·outH)` go through toCanonical. The radius is `r·outW / s`, with s from
  /// similarityAt at the middle point. [blurred] means that v1 used the GPU, so the tip goes
  /// through [_blurredTip].
  Stroke _stroke(_V1BrushStroke s, StrokeMode mode, bool blurred) {
    final pts = [for (final p in s.points) _toC(_outPx(p.x, p.y))];
    final mid = pts[pts.length ~/ 2];
    final sim = _chain.similarityAt(mid) ??
        (throw FormatException('no Jacobian at the middle point $mid of the stroke'));
    final (rOut, hardness) = blurred
        ? _blurredTip(s.radius * _outW, s.hardness)
        : (s.radius * _outW, s.hardness);
    return Stroke(
      id: _ids.next(NodeId.stroke),
      mode: mode,
      radius: rOut / sim.scale,
      hardness: hardness,
      flow: 1,
      opacity: s.flow.clamp(0.0, 1.0),
      points: StrokePoints.fromVecs(pts),
    );
  }

  /// Converts a v1 baseRaster to a raster component.
  MaskComponent _base(Object? b) {
    UnknownComponent v1Base(String reason) => UnknownComponent(
      RawJson({
        'id': _ids.next(NodeId.component).value,
        'type': UnknownComponent.v1Base,
        'v': 1,
        'op': 'add',
        'base': b,
      }, reason: reason),
    );
    // As in the v1 BrushMask.resolveBase: a reference with unreadable fields is kept verbatim
    // without effect.
    if (b is! Map) return v1Base('base is not an object');
    final id = b['asset'], w = b['w'], h = b['h'];
    if (id is! String || w is! int || h is! int || w <= 0 || h <= 0) {
      return v1Base('base has wrong fields');
    }
    final rawSpace = b['guideSpace'];
    if (rawSpace != null && rawSpace != 'source' && rawSpace != 'lensCorrected') {
      return v1Base('unknown guideSpace: $rawSpace');
    }
    final ext = b['extent'];
    if (ext != null && (ext is! List || ext.length != 4 || ext.any((v) => v is! int))) {
      return v1Base('wrong extent');
    }
    // The extent is a pixel rectangle of the guide image (full-size source, lens-corrected or not),
    // in the same unit as canonical space.
    final extent = ext == null
        ? Rect.fromLTWH(0, 0, source.width.toDouble(), source.height.toDouble())
        : Rect.fromLTRB(
            (ext[0] as int).toDouble(),
            (ext[1] as int).toDouble(),
            (ext[2] as int).toDouble(),
            (ext[3] as int).toDouble(),
          );
    if (!(extent.width > 0 && extent.height > 0)) return v1Base('extent is empty');
    final lensSpace = rawSpace == 'lensCorrected' && !_chain.lens.isIdentity;
    final pixels = assetPixels[id];
    final cid = _ids.next(NodeId.component);
    final provenance = RasterProvenance(
      producer: 'v1',
      guideTap: 'v1:${rawSpace ?? 'source'}',
      guideMaxEdge: math.max(w, h),
    );
    if (pixels == null || pixels.length != w * h) {
      if (lensSpace) return v1Base(UnknownComponent.missingAssetReason);
      // Missing asset: write a placeholder of a v2 raster component, which resolves once the file
      // is back.
      return UnknownComponent(
        RawJson({
          'id': cid.value,
          'type': 'raster',
          'v': 1,
          'op': 'add',
          'enabled': true,
          'opacity': 1.0,
          'asset': id,
          'frame': {
            'extent': [extent.left, extent.top, extent.right, extent.bottom],
            'w': w,
            'h': h,
          },
          'provenance': {
            'producer': provenance.producer,
            'seeds': const [],
            'guide': {'tap': provenance.guideTap, 'maxEdge': provenance.guideMaxEdge},
          },
        }, reason: UnknownComponent.missingAssetReason),
      );
    }
    final frame = RasterFrame(extent, w, h);
    final out = lensSpace ? _resampleLensCorrected(pixels, frame) : pixels;
    final asset = MaskAsset(out, w, h);
    return RasterComponent(
      id: cid,
      asset: AssetRef(asset.id, w, h, out),
      frame: frame,
      provenance: provenance,
    );
  }

  /// Resamples a raster with `guideSpace = lensCorrected`, which is in lens-corrected space.
  ///
  /// Each pixel center of the same frame in canonical space goes through the forward lens map and
  /// samples the old raster bilinearly, 0 outside it.
  Uint8List _resampleLensCorrected(Uint8List src, RasterFrame frame) {
    final w = frame.width, h = frame.height;
    final out = Uint8List(w * h);
    final lens = _chain.lens;
    for (var j = 0; j < h; j++) {
      for (var i = 0; i < w; i++) {
        final s6 = lens.fwd(Vec2(frame.centerX(i), frame.centerY(j)));
        if (s6 == null || !s6.isFinite) continue;
        // Continuous pixel coordinates (pixel i covers [i, i + 1)): 0 outside the old raster.
        final u = frame.toPixel(s6);
        if (u.x < 0 || u.y < 0 || u.x > w || u.y > h) continue;
        final idx = frame.toSampleIndex(s6);
        out[j * w + i] = _bilinear(src, w, h, idx.x, idx.y);
      }
    }
    return out;
  }

  /// Bilinear sample at (x, y), where pixel centers are integers. Clamps to the nearest pixel at
  /// the edges.
  static int _bilinear(Uint8List src, int w, int h, double x, double y) {
    final x0 = x.floor(), y0 = y.floor();
    final fx = x - x0, fy = y - y0;
    int at(int i, int j) => src[j.clamp(0, h - 1) * w + i.clamp(0, w - 1)];
    final top = at(x0, y0) * (1 - fx) + at(x0 + 1, y0) * fx;
    final bot = at(x0, y0 + 1) * (1 - fx) + at(x0 + 1, y0 + 1) * fx;
    return (top * (1 - fy) + bot * fy).round().clamp(0, 255);
  }

  // ---- Pixel brush marks ----

  /// Converts v1 brushMarks to retouch layers and to the local adjustments made from dodge, burn
  /// and sponge.
  (RetouchStack, List<LocalAdjustment>) _brushMarks(Object? raw) {
    if (raw == null) return (RetouchStack.empty, const []);
    if (raw is! Map) throw FormatException('brushMarks should be an object: $raw');
    final strokes = <_V1Stroke>[];
    for (final entry in raw.entries) {
      final id = entry.key as String;
      final list = entry.value;
      if (list is! List) throw FormatException('brushMarks.$id should be a list');
      if (list.isEmpty) continue;
      final rank = _v1Brushes.indexOf(id);
      if (rank < 0) {
        // A brush of a newer version: keep the whole list verbatim.
        _unknownBrushMarks[id] = [...list];
        continue;
      }
      // Unreadable marks are kept verbatim, one by one.
      final marks = <(_V1Mark, Object?)>[];
      for (final item in list) {
        try {
          marks.add((_parseMark(id, item as Map<String, dynamic>), item));
        } catch (_) {
          (_unknownBrushMarks[id] ??= []).add(item);
        }
      }
      // Consecutive marks with equal createdAt form a stroke, as in v1.
      var start = 0;
      for (var i = 1; i <= marks.length; i++) {
        if (i == marks.length || marks[i].$1.createdAt != marks[start].$1.createdAt) {
          strokes.add(
            _V1Stroke(id, rank * 1000000 + start, [
              for (final m in marks.sublist(start, i)) m.$1,
            ], [
              for (final m in marks.sublist(start, i)) m.$2,
            ]),
          );
          start = i;
        }
      }
    }
    // v1 composited all brushes sorted by createdAt, with an unstable sort. Ties go by brush order,
    // then by position.
    strokes.sort((a, b) {
      final t = a.createdAt.compareTo(b.createdAt);
      return t != 0 ? t : a.order.compareTo(b.order);
    });

    final retouch = <RetouchItem>[];
    final effectGroups = <String, List<(_V1Stroke, Stroke)>>{};
    for (final s in strokes) {
      final converted = _pixelStroke(s);
      if (converted == null) {
        (_unknownBrushMarks[s.brush] ??= []).addAll(s.raw);
        continue;
      }
      switch (s.brush) {
        case 'spot_removal' || 'healing':
          retouch.add(
            RetouchStroke(
              stroke: converted,
              toolId: s.brush == 'healing' ? 'heal' : 'clone',
              toolVersion: 1,
              data: OffsetToolData(_offset(s.marks.first)),
            ),
          );
        case 'spot_heal':
          retouch.add(
            RetouchStroke(
              stroke: converted,
              toolId: 'spotHeal',
              toolVersion: 1,
              data: SpotHealData.pending,
            ),
          );
        case 'history_brush':
          // v1 did not save snapshots, so these strokes had no effect after reopening. They still
          // have none, and the UI reports the missing snapshot.
          retouch.add(
            RetouchStroke(
              stroke: converted,
              toolId: 'history',
              toolVersion: 1,
              data: const HistoryToolData(),
            ),
          );
        default:
          (effectGroups['${s.brush}|${s.effectKey}'] ??= []).add((s, converted));
      }
    }

    final layers = retouch.isEmpty
        ? const <RetouchLayer>[]
        : [RetouchLayer(id: _ids.next(NodeId.retouchLayer), strokes: retouch)];
    final locals = [
      for (final g in effectGroups.values) _effectLocal(g),
    ];
    return (RetouchStack(layers: layers), locals);
  }

  _V1Mark _parseMark(String brush, Map<String, dynamic> j) {
    final createdAt = _createdAt(j);
    final radius = (j['radius'] as num?)?.toDouble() ?? 0.02;
    final hardness = (j['hardness'] as num?)?.toDouble() ?? 1.0;
    Vec2 listPt(String k) {
      final l = j[k] as List?;
      return l != null && l.length >= 2
          ? Vec2((l[0] as num).toDouble(), (l[1] as num).toDouble())
          : Vec2.zero;
    }

    Vec2 xyPt() => Vec2(
      (j['targetX'] as num?)?.toDouble() ?? 0,
      (j['targetY'] as num?)?.toDouble() ?? 0,
    );
    String enumOf(String k, List<String> values, String fallback) {
      final v = j[k];
      if (v == null) return fallback;
      if (v is String && values.contains(v)) return v;
      throw FormatException('unknown $k: $v');
    }

    switch (brush) {
      case 'spot_removal' || 'healing':
        return _V1Mark(listPt('target'), listPt('source'), radius, hardness, createdAt);
      case 'history_brush':
        final t = listPt('target');
        return _V1Mark(t, t, radius, hardness, createdAt);
      case 'spot_heal':
        final t = xyPt();
        return _V1Mark(t, t, radius, hardness, createdAt);
      case 'dodge_burn':
        final t = xyPt();
        final mode = enumOf('mode', const ['dodge', 'burn'], 'dodge');
        final range = enumOf('range', const ['shadows', 'midtones', 'highlights'], 'midtones');
        final exposure = (j['exposure'] as num?)?.toDouble() ?? 0.5;
        return _V1Mark(t, t, radius, hardness, createdAt, '$mode|$range|$exposure', {
          'mode': mode,
          'range': range,
          'exposure': exposure,
        });
      case 'sponge':
        final t = xyPt();
        final mode = enumOf('mode', const ['saturate', 'desaturate'], 'saturate');
        final flow = (j['flow'] as num?)?.toDouble() ?? 0.5;
        return _V1Mark(t, t, radius, hardness, createdAt, '$mode|$flow', {
          'mode': mode,
          'flow': flow,
        });
    }
    throw StateError('not a v1 brush: $brush');
  }

  /// Like the v1 `StampMark.parseCreatedAt`: missing sorts first, an unreadable value makes the
  /// mark unreadable.
  static DateTime _createdAt(Map<String, dynamic> j) {
    final raw = j['createdAt'];
    if (raw == null) return _missingCreatedAt;
    if (raw is! String) throw FormatException('createdAt is not a string: $raw');
    return DateTime.parse(raw).toUtc();
  }

  /// Converts normalized lens-corrected coordinates to canonical ones: `(x·W, y·H)`, then the
  /// inverse lens map.
  Vec2? _s6ToC(Vec2 n) => _chain.map(
    Vec2(n.x * source.width, n.y * source.height),
    from: GeoSpace.lensCorrected,
    to: GeoSpace.canonical,
  );

  /// Converts a v1 pixel brush stroke to a [Stroke]. Null when a point has no preimage beyond the
  /// lens fold; the stroke then goes verbatim to the extras.
  ///
  /// Points go from lens-corrected to canonical space. The radius is `r·W / s_L`, with s_L the
  /// local scale of the lens stage at the middle point. Flow and opacity are 1, since v1 dabs had α
  /// = 1. The tip is fitted to the cross section that v1 marks accumulate to ([v1StampStrokeTip],
  /// [v1EffectStrokeTip]). Spot heal built its mask differently (thresholded union of the marks)
  /// and keeps its tip.
  Stroke? _pixelStroke(_V1Stroke s) {
    final pts = <Vec2>[];
    for (final m in s.marks) {
      final c = _s6ToC(m.target);
      if (c == null || !c.isFinite) return null;
      pts.add(c);
    }
    final mid = pts[pts.length ~/ 2];
    final sim = _chain.similarityAt(
      mid,
      from: GeoSpace.canonical,
      to: GeoSpace.lensCorrected,
    );
    if (sim == null) return null;
    final m0 = s.marks.first;
    final rPx = m0.radius * source.width;
    final (rS6, hardness, trimS6) = switch (s.brush) {
      'dodge_burn' || 'sponge' => v1EffectStrokeTip(rPx, m0.hardness, _medianSpacing(s.marks)),
      'spot_removal' || 'healing' || 'history_brush' => v1StampStrokeTip(
        rPx,
        m0.hardness,
        _medianSpacing(s.marks),
      ),
      _ => (rPx, m0.hardness, 0.0),
    };
    return Stroke(
      id: _ids.next(NodeId.stroke),
      radius: rS6 / sim.scale,
      hardness: hardness,
      flow: 1,
      opacity: 1,
      points: StrokePoints.fromVecs(trimS6 > 0 ? _trimEnds(pts, trimS6 / sim.scale) : pts),
    );
  }

  /// Shortens a polyline by [d] at both ends. One shorter than 2d shrinks to its midpoint by arc
  /// length.
  static List<Vec2> _trimEnds(List<Vec2> pts, double d) {
    if (pts.length < 2) return pts;
    final cum = [0.0];
    for (var i = 1; i < pts.length; i++) {
      cum.add(cum.last + (pts[i] - pts[i - 1]).length);
    }
    final total = cum.last;
    Vec2 at(double t) {
      for (var i = 1; i < pts.length; i++) {
        if (cum[i] >= t) {
          final seg = cum[i] - cum[i - 1];
          return seg == 0 ? pts[i] : pts[i - 1] + (pts[i] - pts[i - 1]) * ((t - cum[i - 1]) / seg);
        }
      }
      return pts.last;
    }

    if (total <= 2 * d) return [at(total / 2)];
    return [
      at(d),
      for (var i = 1; i < pts.length - 1; i++)
        if (cum[i] > d && cum[i] < total - d) pts[i],
      at(total - d),
    ];
  }

  /// Median distance between neighboring marks in lens-corrected pixels. Null for a single mark.
  double? _medianSpacing(List<_V1Mark> marks) {
    if (marks.length < 2) return null;
    final d = [
      for (var i = 1; i < marks.length; i++)
        Vec2(
          (marks[i].target.x - marks[i - 1].target.x) * source.width,
          (marks[i].target.y - marks[i - 1].target.y) * source.height,
        ).length,
    ]..sort();
    return d[d.length ~/ 2];
  }

  /// Clone or heal offset, `L⁻¹(source) − L⁻¹(target)` of the first mark of the stroke.
  Vec2 _offset(_V1Mark m) {
    final t = _s6ToC(m.target), s = _s6ToC(m.source);
    if (t == null || s == null) {
      // The source is beyond the lens fold (extreme distortion only): keep the lens-corrected
      // offset.
      return Vec2(
        (m.source.x - m.target.x) * source.width,
        (m.source.y - m.target.y) * source.height,
      );
    }
    return s - t;
  }

  /// Makes a local adjustment from the dodge, burn or sponge strokes with the same parameters.
  ///
  /// Dodge / burn: `[Brush(add), LuminanceRange(intersect, v1 range)]`, with the strength converted
  /// to an exposure that gives the same middle gray. At sRGB 0.5 v1 gave `(1 + s) / 2` (dodge) or
  /// `(1 − s) / 2` (burn) with `s = min(exposure·0.7, 0.95)`, so EV = log₂(lin(result) / lin(0.5)).
  /// Sponge: `[Brush(add)]` with a saturation of ±200·flow, limited to ±100, which matches ±flow in
  /// HSL at saturation 0.5. Overlapping strokes no longer accumulate, so they look different.
  LocalAdjustment _effectLocal(List<(_V1Stroke, Stroke)> group) {
    final first = group.first.$1;
    final e = first.marks.first.effect;
    final strokes = [for (final g in group) g.$2];
    final brush = BrushComponent(id: _ids.next(NodeId.component), strokes: strokes);
    if (first.brush == 'dodge_burn') {
      final dodge = e['mode'] == 'dodge';
      final s = math.min((e['exposure'] as double) * 0.7, 0.95).clamp(0.0, 0.95);
      final out = dodge ? (1 + s) / 2 : (1 - s) / 2;
      final ev = localParamDefByKey['exposure']!.clamp(
        math.log(_srgbToLinear(out) / _srgbToLinear(0.5)) / math.ln2,
      );
      return LocalAdjustment(
        id: _ids.next(NodeId.local),
        components: [
          brush,
          LuminanceRangeComponent(
            id: _ids.next(NodeId.component),
            curve: LumPresetCurve(
              LumPreset.values.byName(e['range'] as String),
            ),
          ),
        ],
        effect: ParamsEffect(LocalParamValues({if (ev != 0) 'exposure': ev})),
        presetId: dodge ? BrushToolPreset.dodgeId : BrushToolPreset.burnId,
      );
    }
    final flow = e['flow'] as double;
    final sat = localParamDefByKey['saturation']!.clamp(
      (e['mode'] == 'saturate' ? 1 : -1) * 200 * flow,
    );
    return LocalAdjustment(
      id: _ids.next(NodeId.local),
      components: [brush],
      effect: ParamsEffect(LocalParamValues({if (sat != 0) 'saturation': sat})),
      presetId: BrushToolPreset.spongeId,
    );
  }

  /// Tip of the v1 GPU path: a circle of radius r with a Gaussian blur of σ = 0.5·r·(1 − h), or an
  /// antialiased hard circle for σ ≤ 0.5 px.
  ///
  /// The v2 falloff `1 − smoothstep(h'·R', R', d)` is fitted with the 0.5 contour at r and the
  /// slope of the Gaussian edge there (1.5 / width = φ(0) / σ): R' = r + 1.88σ, h' = (r − 1.88σ) /
  /// R'. [rPx] is the radius in pixels of the v1 render: r·outW for local brushes, r·W for dodge,
  /// burn and sponge.
  static (double, double) _blurredTip(double rPx, double h) {
    final sigma = 0.5 * rPx * (1 - h.clamp(0.0, 1.0));
    if (sigma <= 0.5) return (rPx, 1.0);
    const k = 1.5 / 0.3989422804014327 / 2; // Half width / σ ≈ 1.88
    final big = rPx + k * sigma;
    return (big, ((rPx - k * sigma) / big).clamp(0.0, 1.0));
  }

  static double _srgbToLinear(double c) => c <= 0.04045
      ? c / 12.92
      : math.pow((c + 0.055) / 1.055, 2.4).toDouble();
}

/// A stroke of a v1 local brush, with the required fields and defaults of the v1
/// `BrushStroke.fromJson`.
final class _V1BrushStroke {
  final List<Vec2> points;
  final double radius;
  final double hardness;
  final double flow;
  final bool erase;
  final bool autoMask;
  final double tolerance;
  final double edgeStrength;

  _V1BrushStroke(
    this.points,
    this.radius,
    this.hardness,
    this.flow,
    this.erase,
    this.autoMask,
    this.tolerance,
    this.edgeStrength,
  );

  factory _V1BrushStroke.parse(Map<String, dynamic> j) {
    final pts = [
      for (final e in j['points'] as List)
        Vec2(((e as List)[0] as num).toDouble(), (e[1] as num).toDouble()),
    ];
    if (pts.isEmpty) throw const FormatException('v1 stroke has no points');
    return _V1BrushStroke(
      pts,
      (j['radius'] as num).toDouble(),
      (j['hardness'] as num?)?.toDouble() ?? 0.8,
      (j['flow'] as num?)?.toDouble() ?? 1.0,
      j['erase'] as bool? ?? false,
      j['autoMask'] as bool? ?? false,
      (j['tolerance'] as num?)?.toDouble() ?? 0.15,
      (j['edgeStrength'] as num?)?.toDouble() ?? 0.6,
    );
  }
}

final class _BrushDraft {
  final MaskOp op;
  final (double, double)? key;
  final List<Stroke> strokes;
  _BrushDraft(this.op, this.key, this.strokes);
}

/// Deterministic ids for the migration, from a hash of the content and a counter.
final class _Ids {
  final int _seed;
  var _n = 0;
  final _used = <String>{};

  _Ids(String content) : _seed = (TreeHasher()..add(content)).value;

  NodeId next(String prefix) {
    while (true) {
      final h = (TreeHasher()
            ..add(_seed)
            ..add(_n++))
          .value;
      final hex = fpHex(h);
      final v = '${prefix}_${int.parse(hex.substring(0, 8), radix: 16).toRadixString(36)}'
          '${int.parse(hex.substring(8), radix: 16).toRadixString(36)}';
      if (_used.add(v)) return NodeId(v);
    }
  }
}

// ---- Tips of v1 dodge, burn and sponge strokes ----

/// Coverage of one mark on the v1 GPU path: a circle of radius [r] with a Gaussian blur of [sigma],
/// at distance [rho] from its center.
///
/// Radial integral ∫₀ʳ x/σ² · exp(−(x − ρ)²/2σ²) · I0e(xρ/σ²) dx with I0e(z) = e⁻ᶻ·I₀(z) for
/// numerical stability, by Simpson's rule with 64 segments over ρ ± 7σ.
double v1BlurredDisc(double rho, double r, double sigma) {
  final a = math.max(0.0, rho - 7 * sigma), b = math.min(r, rho + 7 * sigma);
  if (b <= a) return 0;
  final s2 = sigma * sigma;
  double f(double x) =>
      x / s2 * math.exp(-(x - rho) * (x - rho) / (2 * s2)) * _i0e(x * rho / s2);
  const n = 64;
  final step = (b - a) / n;
  var sum = f(a) + f(b);
  for (var i = 1; i < n; i++) {
    sum += (i.isOdd ? 4 : 2) * f(a + i * step);
  }
  return (sum * step / 3).clamp(0.0, 1.0);
}

/// e⁻ᶻ·I₀(z) for z ≥ 0 (Abramowitz–Stegun 9.8.1 / 9.8.2).
double _i0e(double z) {
  double poly(double t, List<double> c) => c.reversed.fold(0.0, (acc, k) => acc * t + k);
  if (z <= 3.75) {
    final t = (z / 3.75) * (z / 3.75);
    const c = [1.0, 3.5156229, 3.0899424, 1.2067492, 0.2659732, 0.0360768, 0.0045813];
    return poly(t, c) * math.exp(-z);
  }
  const c = [
    0.39894228, 0.01328592, 0.00225319, -0.00157565, 0.00916281, //
    -0.02057706, 0.02635537, -0.01647633, 0.00392377,
  ];
  return poly(3.75 / z, c) / math.sqrt(z);
}

/// Half width of the antialiased edge of a hard circle (σ ≤ 0.5 px): coverage = clamp(r − ρ + half
/// width, 0, 1).
const double _kAaHalfWidth = 0.5;

/// Converts a v1 dodge, burn or sponge stroke to a v2 tip (R', h') and the length to trim at both
/// ends, in pixels.
///
/// v1 stored a stroke as dense marks, each a blurred circle (σ = 0.5·r·(1 − h)) composited with
/// srcOver. The coverage of a stroke is therefore 1 − ∏(1 − gᵢ), and denser marks move the 0.5
/// contour outward. In v2 the cross section of a stroke with flow = 1 is the tip curve itself, so
/// the tip is fitted to the accumulated cross section of a line of marks [spacingPx] apart (see
/// [_fitLineOfMarks]). For a single mark (null [spacingPx]) or marks that do not overlap it is one
/// blurred circle ([_blurredTip]) without trimming.
(double, double, double) v1EffectStrokeTip(double rPx, double h, double? spacingPx) {
  final sigma = 0.5 * rPx * (1 - h.clamp(0.0, 1.0));
  final hard = sigma <= 0.5;
  final fit = _fitLineOfMarks(
    hard
        ? (rho) => (rPx - rho + _kAaHalfWidth).clamp(0.0, 1.0)
        : (rho) => v1BlurredDisc(rho, rPx, sigma),
    reach: rPx + (hard ? 1.0 : 7 * sigma),
    spacingPx: spacingPx,
    hard: hard,
    slopeStep: math.max(0.05 * sigma, 0.05),
  );
  if (fit != null) return fit;
  final (r, hh) = _Migrator._blurredTip(rPx, h);
  return (r, hh, 0.0);
}

/// Converts a v1 clone, heal or history brush stroke to a v2 tip (R', h') and the length to trim at
/// both ends, in pixels.
///
/// Those shaders applied `mix(color, source, gᵢ)` per mark with gᵢ = `1 − smoothstep(h·r, r, d)`,
/// or a hard `step` for h ≥ 0.999. The offset is constant within a stroke, so the coverage
/// accumulates to 1 − ∏(1 − gᵢ) and is fitted as in [v1EffectStrokeTip]. For a single mark or marks
/// that do not overlap the tip is unchanged, without trimming.
(double, double, double) v1StampStrokeTip(double rPx, double h, double? spacingPx) {
  final hh = h.clamp(0.0, 1.0);
  final hard = hh >= 0.999;
  final inner = hh * rPx;
  double g(double rho) {
    if (hard) return rho < rPx ? 1.0 : 0.0;
    if (rho <= inner) return 1.0;
    if (rho >= rPx) return 0.0;
    final t = (rho - inner) / (rPx - inner);
    return 1 - t * t * (3 - 2 * t);
  }

  return _fitLineOfMarks(
        g,
        reach: rPx,
        spacingPx: spacingPx,
        hard: hard,
        slopeStep: math.max(0.05 * (rPx - inner), 0.05),
      ) ??
      (rPx, h, 0.0);
}

/// Fits a v2 tip (R', h', trim) to the cross section of a line of marks composited with srcOver,
/// that is, to 1 − ∏(1 − gᵢ).
///
/// [g] is the coverage of one mark at distance ρ, 0 beyond [reach]. The fit matches the 0.5 contour
/// d₅₀ and the slope there: `1 − smoothstep(h'R', R', d)` has its midpoint at R'(1 + h')/2 with
/// slope 1.5 / (R'(1 − h')). [hard] fixes h' = 1. At an end there are marks on one side only, so
/// the 0.5 contour lies e₅₀ beyond the last mark, and the polyline is trimmed by d₅₀ − e₅₀. Null
/// without a spacing, without overlap or when no fit is found; the caller then converts a single
/// mark.
(double, double, double)? _fitLineOfMarks(
  double Function(double rho) g, {
  required double reach,
  required double? spacingPx,
  required bool hard,
  required double slopeStep,
}) {
  if (spacingPx == null || spacingPx >= 2 * reach) return null;
  final s = math.max(spacingPx, 0.25);
  final n = (reach / s).ceil() + 1;
  // Accumulated coverage at distance d from a line of marks with spacing s, averaged over 8 phases.
  double acc(double d) {
    const phases = 8;
    var sum = 0.0;
    for (var k = 0; k < phases; k++) {
      final phi = (2 * k + 1) / (2 * phases) * s; // Midpoint of each interval
      var keep = 1.0;
      for (var i = -n; i <= n; i++) {
        final t = phi + i * s;
        if (t.abs() <= reach) keep *= 1 - g(math.sqrt(d * d + t * t));
      }
      sum += 1 - keep;
    }
    return sum / phases;
  }

  // At an end: the last mark is at 0, the others at −s, −2s…; coverage at x beyond the end along
  // the stroke.
  double end(double x) {
    var keep = 1.0;
    for (var i = 0; i <= n; i++) {
      keep *= 1 - g(x + i * s);
    }
    return 1 - keep;
  }

  double solve(double Function(double) f) {
    var lo = 0.0, hi = reach;
    for (var i = 0; i < 48; i++) {
      final mid = (lo + hi) / 2;
      if (f(mid) > 0.5) {
        lo = mid;
      } else {
        hi = mid;
      }
    }
    return (lo + hi) / 2;
  }

  if (acc(reach) >= 0.5 || acc(0) <= 0.5) return null;
  final d50 = solve(acc);
  final trim = end(0) > 0.5 ? math.max(0.0, d50 - solve(end)) : 0.0;
  if (hard) return (d50, 1.0, trim);
  final dd = slopeStep;
  final slope = (acc(d50 - dd) - acc(d50 + dd)) / (2 * dd);
  final width = slope > 0 ? 1.5 / slope : 0.0;
  if (d50 <= width / 2) return (2 * d50, 0.0, trim);
  final big = d50 + width / 2;
  return (big, ((d50 - width / 2) / big).clamp(0.0, 1.0), trim);
}
