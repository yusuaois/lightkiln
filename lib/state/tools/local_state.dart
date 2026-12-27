import 'dart:math' as math;

import 'package:flutter/foundation.dart' show immutable;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;

import '../../core/document/document.dart';
import '../../core/geometry/geometry_chain.dart';
import '../../core/geometry/vec.dart';
import '../../core/registry/registry.dart';
import '../providers.dart';

/// The local adjustment being edited, null for the global settings.
class SelectedLocalIdNotifier extends Notifier<NodeId?> {
  @override
  NodeId? build() {
    // The selection belongs to the previous photo.
    ref.listen(documentProvider.select((s) => s.path), (prev, next) {
      if (prev != next) state = null;
    });
    return null;
  }

  void set(NodeId? v) => state = v;
}

final selectedLocalIdProvider =
    NotifierProvider<SelectedLocalIdNotifier, NodeId?>(
      SelectedLocalIdNotifier.new,
    );

/// The component being edited in the selected local adjustment (which brush gets a stroke, which
/// gradient is dragged). Null chooses automatically.
class SelectedComponentIdNotifier extends Notifier<NodeId?> {
  @override
  NodeId? build() {
    ref.listen(selectedLocalIdProvider, (prev, next) {
      if (prev != next) state = null;
    });
    return null;
  }

  void set(NodeId? v) => state = v;
}

final selectedComponentIdProvider =
    NotifierProvider<SelectedComponentIdNotifier, NodeId?>(
      SelectedComponentIdNotifier.new,
    );

/// Whether the mask hint is shown, controlled by the local adjustment and dodge, burn and sponge
/// panels and a shortcut (O by default).
///
/// Only for the mask of the selection; traces are always shown while painting.
class MaskOverlayVisibleNotifier extends Notifier<bool> {
  @override
  bool build() => true;
  void set(bool v) => state = v;
  void toggle() => state = !state;
}

final maskOverlayVisibleProvider =
    NotifierProvider<MaskOverlayVisibleNotifier, bool>(MaskOverlayVisibleNotifier.new);

/// The selected local adjustment.
final selectedLocalProvider = Provider<LocalAdjustment?>((ref) {
  final id = ref.watch(selectedLocalIdProvider);
  if (id == null) return null;
  return ref.watch(documentProvider.select((s) => s.doc?.localById(id)));
});

/// Reads the current value of a provider: `ref.read` of a widget or `ProviderContainer.read`.
typedef ProviderReader = T Function<T>(ProviderListenable<T> provider);

/// Where a brush stroke goes in the document, decided before pointer down, including the ids of new
/// items.
///
/// The live picture and the commit use the same [apply], so the last frame before the commit shows
/// the committed document. Also used for retouch strokes, where [apply] adds a retouch stroke to
/// its layer and [local] is null.
@immutable
class BrushStrokePlacement {
  /// The local adjustment of the stroke, new or existing. Null for a retouch stroke.
  final NodeId? local;

  /// Puts the stroke into the document. A pure function: the same document and stroke give the same
  /// content, because new ids were taken when this object was created.
  final EditDocument Function(EditDocument doc, Stroke stroke) apply;

  /// Labels of the history entry.
  final List<String> labelKeys;

  /// Whether to select [local] after the commit, because this stroke creates it.
  final bool selectsLocal;

  /// Equal when the stroke goes to the same place: same local adjustment, component, edge-aware
  /// refinement, preset and preset parameters, whatever the new ids. Decides whether a prepared
  /// live session can be used.
  final Object key;

  const BrushStrokePlacement({
    required this.local,
    required this.apply,
    required this.labelKeys,
    required this.key,
    this.selectsLocal = false,
  });
}

/// Changes to local adjustments. All coordinates are canonical; default positions are converted
/// from output space with the current geometry.
class LocalAdjustmentActions {
  final ProviderReader _read;
  LocalAdjustmentActions(WidgetRef ref) : _read = ref.read;

  /// For use without a widget `ref`, which is invalid after dispose, for example to commit an
  /// unfinished stroke. Pass `ProviderContainer.read`.
  LocalAdjustmentActions.reading(ProviderReader read) : _read = read;

  DocumentNotifier get _doc => _read(documentProvider.notifier);
  EditDocument? get _current => _read(documentProvider).doc;

  LocalAdjustment _newLocal(
    List<MaskComponent> components, {
    LocalEffect? effect,
    String? presetId,
  }) => LocalAdjustment(
    id: NodeId.generate(NodeId.local),
    components: components,
    effect: effect ?? ParamsEffect(LocalParamValues(const {})),
    presetId: presetId,
  );

  NodeId? _add(LocalAdjustment l) {
    if (!_doc.canEdit) return null;
    _doc.apply((d) => d.addLocal(l), labelKeys: const ['local']);
    _read(selectedLocalIdProvider.notifier).set(l.id);
    return l.id;
  }

  /// Output point (pixels at L0) → canonical space. Outside the domain, the same relative position
  /// in the source.
  static Vec2 _toC(GeometryChain chain, double ox, double oy) {
    final out = chain.outputSize;
    final c = chain.toCanonical(Vec2(ox * out.width, oy * out.height));
    return c ?? Vec2(ox * chain.source.width, oy * chain.source.height);
  }

  /// Adds a linear gradient from the middle of the top edge to the center of the picture.
  NodeId? addLinear() {
    final d = _current;
    if (d == null) return null;
    final chain = d.chain;
    return _add(
      _newLocal([
        LinearGradientComponent(
          id: NodeId.generate(NodeId.component),
          start: _toC(chain, 0.5, 0),
          end: _toC(chain, 0.5, 0.5),
        ),
      ]),
    );
  }

  /// Adds a radial gradient: a circle in the center with half the short side as diameter.
  NodeId? addRadial() {
    final d = _current;
    if (d == null) return null;
    final chain = d.chain;
    final center = _toC(chain, 0.5, 0.5);
    final out = chain.outputSize;
    final rOut = 0.25 * math.min(out.width, out.height);
    final s = chain.similarityAt(center)?.scale ?? 1.0;
    final r = rOut / math.max(s, 1e-6);
    return _add(
      _newLocal([
        RadialGradientComponent(
          id: NodeId.generate(NodeId.component),
          center: center,
          rx: r,
          ry: r,
        ),
      ]),
    );
  }

  /// Adds a local adjustment with a color range, selects that component and starts sampling, since
  /// it selects nothing without a color.
  NodeId? addColorRange() {
    final c = ColorRangeComponent(id: NodeId.generate(NodeId.component), op: MaskOp.add);
    final id = _add(_newLocal([c]));
    if (id == null) return null;
    _read(selectedComponentIdProvider.notifier).set(c.id);
    _read(componentSampleProvider.notifier).toggle(id, c.id);
    return id;
  }

  /// Adds a local adjustment with an empty brush.
  NodeId? addBrush() => _add(
    _newLocal([BrushComponent(id: NodeId.generate(NodeId.component))]),
  );

  /// Adds a local adjustment from a brush preset (dodge, burn, sponge): components and local
  /// parameters.
  ///
  /// [range] overrides the preset curve of its range component. [firstStroke] goes into the brush
  /// in the same edit.
  NodeId? addFromPreset(
    BrushToolPreset preset, {
    double paramValue = 0,
    LumPreset? range,
    Stroke? firstStroke,
  }) => _add(_presetLocal(preset, paramValue: paramValue, range: range, firstStroke: firstStroke));

  /// A new local adjustment from [preset], not in the document yet. The effect defaults to the
  /// parameters.
  LocalAdjustment _presetLocal(
    BrushToolPreset preset, {
    double paramValue = 0,
    LumPreset? range,
    Stroke? firstStroke,
    LocalEffect? effect,
  }) {
    final components = <MaskComponent>[
      for (final r in preset.recipe)
        switch (r.typeId) {
          'lumRange' => LuminanceRangeComponent(
            id: NodeId.generate(NodeId.component),
            op: r.op,
            curve: LumPresetCurve(range ?? r.lumPreset ?? LumPreset.midtones),
          ),
          _ => BrushComponent(
            id: NodeId.generate(NodeId.component),
            op: r.op,
            strokes: [?firstStroke],
          ),
        },
    ];
    final key = preset.paramKey;
    return _newLocal(
      components,
      effect: effect ??
          ParamsEffect(
            LocalParamValues({
              if (key != null && paramValue != 0) key: paramValue,
            }),
          ),
      presetId: preset.id,
    );
  }

  /// Placement of a stroke that creates a local adjustment from [preset]. The new ids are taken
  /// now, so that every live frame computes the document that is committed.
  BrushStrokePlacement presetPlacement(BrushToolPreset preset, {double paramValue = 0, LumPreset? range}) =>
      _freshPlacement(
        _presetLocal(preset, paramValue: paramValue, range: range),
        key: ('preset', preset.id, paramValue, range),
      );

  /// Placement of a stroke that creates a history restore from [source], like [presetPlacement].
  /// The snapshot and those it refers to are written together with the stroke.
  BrushStrokePlacement historyRestorePlacement(BrushToolPreset preset, HistoryBrushSource source) => _freshPlacement(
    _presetLocal(preset, effect: HistoryRestoreEffect(source.snapshotId)),
    key: ('preset', preset.id, source),
    prepare: source.writeInto,
  );

  /// Creates [fresh] with the first stroke in its brush. [prepare] changes the document first, in
  /// the same edit.
  static BrushStrokePlacement _freshPlacement(
    LocalAdjustment fresh, {
    required Object key,
    EditDocument Function(EditDocument d)? prepare,
  }) => BrushStrokePlacement(
    local: fresh.id,
    labelKeys: const ['local'],
    selectsLocal: true,
    key: key,
    apply: (d, stroke) => (prepare?.call(d) ?? d).addLocal(
      fresh.copyWith(
        components: [
          for (final c in fresh.components)
            if (c is BrushComponent) c.copyWith(strokes: [stroke]) else c,
        ],
      ),
    ),
  );

  /// Adds a stroke (canonical coordinates) to local adjustment [id]: to the selected brush
  /// component, else to the last one, else to a new one that adds.
  void addStroke(NodeId id, Stroke stroke, {EdgeRefine? refine}) =>
      commitStroke(placementFor(id, refine: refine), stroke);

  /// The brush component of [l] that gets a stroke: the selected one, or the last when that is no
  /// brush. Null without any.
  static BrushComponent? brushTarget(LocalAdjustment l, NodeId? selected) {
    final sel = selected == null ? null : l.componentById(selected);
    return sel is BrushComponent ? sel : l.components.whereType<BrushComponent>().lastOrNull;
  }

  /// The component whose Auto Mask settings apply to a stroke in [l]: that of [brushTarget] when it
  /// has strokes, and painting does not change them. Null without component or strokes, where the
  /// first stroke stores the settings of the brush.
  static BrushComponent? autoMaskTarget(LocalAdjustment l, NodeId? selected) {
    final t = brushTarget(l, selected);
    return t == null || t.strokes.isEmpty ? null : t;
  }

  /// Whether erasing in [id] can have an effect: the brush component has strokes.
  bool canErase(NodeId id) {
    final local = _read(documentProvider).doc?.localById(id);
    return local != null && (brushTarget(local, _read(selectedComponentIdProvider))?.strokes.isNotEmpty ?? false);
  }

  /// Placement of a stroke in [id] by the rules of [addStroke]. [refine] has the Auto Mask settings
  /// of the brush, stored in the component when [autoMaskTarget] is null.
  BrushStrokePlacement placementFor(NodeId id, {EdgeRefine? refine}) {
    final selected = _read(selectedComponentIdProvider);
    // Take the id of a new brush component now: the placement must be a pure function.
    final fresh = NodeId.generate(NodeId.component);
    return BrushStrokePlacement(
      local: id,
      labelKeys: const ['brush'],
      key: ('local', id, selected, refine),
      apply: (d, stroke) => d.updateLocal(id, (l) {
        final t = brushTarget(l, selected);
        if (t == null) {
          return l.addComponent(BrushComponent(id: fresh, strokes: [stroke], refine: refine));
        }
        final next = t.copyWith(strokes: [...t.strokes, stroke]);
        return l.updateComponent(t.id, (_) => t.strokes.isEmpty ? next.withRefine(refine) : next);
      }),
    );
  }

  /// Commits [stroke] with placement [p] as one history entry, and selects a local adjustment it
  /// created.
  void commitStroke(BrushStrokePlacement p, Stroke stroke) {
    if (p.selectsLocal && !_doc.canEdit) return;
    _doc.apply((d) => p.apply(d, stroke), labelKeys: p.labelKeys);
    if (p.selectsLocal) _read(selectedLocalIdProvider.notifier).set(p.local);
  }

  /// Changes stroke [stroke] in brush [component] of [local]; one history entry per slider drag.
  /// History snapshots keep their copy of the stroke.
  void editStroke(NodeId local, NodeId component, NodeId stroke, Stroke Function(Stroke s) f) {
    _doc.edit(
      (d) => d.updateLocal(
        local,
        (l) => l.updateComponent(component, (c) {
          final s = c is BrushComponent ? c.strokeById(stroke) : null;
          return s == null ? c : (c as BrushComponent).replaceStroke(stroke, f(s));
        }),
      ),
      labelKeys: const ['localStrokeEdit'],
    );
  }

  /// Changes Auto Mask of brush [component] in [local] for all its strokes, null = off. One history
  /// entry per slider drag.
  void setAutoMask(NodeId local, NodeId component, EdgeRefine? refine) {
    _doc.edit(
      (d) => d.updateLocal(
        local,
        (l) => l.updateComponent(component, (c) => c is BrushComponent ? c.withRefine(refine) : c),
      ),
      labelKeys: const ['localBrushAutoMask'],
    );
  }

  /// Deletes a stroke as one history entry. The component stays.
  void deleteStroke(NodeId local, NodeId component, NodeId stroke) {
    _doc.apply(
      (d) => d.updateLocal(
        local,
        (l) => l.updateComponent(component, (c) => c is BrushComponent ? c.removeStroke(stroke) : c),
      ),
      labelKeys: const ['localStrokeDelete'],
    );
  }

  /// Removes all strokes from the brushes of [id]. The components stay.
  void clearBrushStrokes(NodeId id) {
    _doc.apply((d) => d.updateLocal(id, (l) => l.copyWith(
      components: [
        for (final c in l.components)
          if (c is BrushComponent) c.copyWith(strokes: const []) else c,
      ],
    )), labelKeys: const ['localBrushStrokeClear']);
  }

  /// Stores a result of SAM or smart select: replaces the raster component of [id] with the same
  /// producer ([RasterProvenance.producer]), or adds one.
  void setRaster(NodeId id, RasterComponent raster) {
    final producer = raster.provenance?.producer;
    _doc.apply((d) => d.updateLocal(id, (l) {
      final i = l.components.indexWhere(
        (c) => c is RasterComponent && c.provenance?.producer == producer,
      );
      if (i < 0) return l.addComponent(raster);
      final old = l.components[i];
      final replaced = RasterComponent(
        id: old.id,
        op: old.op,
        enabled: old.enabled,
        opacity: old.opacity,
        asset: raster.asset,
        frame: raster.frame,
        provenance: raster.provenance,
      );
      return l.updateComponent(old.id, (_) => replaced);
    }), labelKeys: const ['local']);
  }

  /// Removes all raster components (SAM, smart select) from [id].
  void clearRasters(NodeId id) {
    _doc.apply((d) => d.updateLocal(id, (l) => l.copyWith(
      components: [for (final c in l.components) if (c is! RasterComponent) c],
    )), labelKeys: const ['localBrushIntellgentAreaClear']);
  }

  /// Changes local adjustment [id]: previewed while dragging a slider, committed on release.
  void updateLocal(NodeId id, LocalAdjustment Function(LocalAdjustment l) f) {
    _doc.edit((d) => d.updateLocal(id, f), labelKeys: const ['local']);
  }

  /// Switches history restore [id] to snapshot [snapshotId] as one history entry. When that source
  /// is not in the document yet, its snapshot and those it refers to are written too.
  void setHistorySnapshot(NodeId id, NodeId snapshotId) {
    final effect = _current?.localById(id)?.effect;
    if (effect is! HistoryRestoreEffect || effect.snapshotId == snapshotId) return;
    final source = _read(historyPanelProvider).brushSource;
    _doc.apply(
      (d) => (source?.snapshotId == snapshotId ? source!.writeInto(d) : d).updateLocal(
        id,
        (l) => l.copyWith(effect: HistoryRestoreEffect(snapshotId, extras: effect.extras)),
      ),
      labelKeys: const ['historyRestoreTitle'],
    );
  }

  void deleteLocal(NodeId id) {
    _doc.apply((d) => d.removeLocal(id), labelKeys: const ['local']);
    if (_read(selectedLocalIdProvider) == id) {
      _read(selectedLocalIdProvider.notifier).set(null);
    }
  }

  /// Clears the selection and returns to the global settings.
  void deselect() {
    _read(selectedLocalIdProvider.notifier).set(null);
  }
}
