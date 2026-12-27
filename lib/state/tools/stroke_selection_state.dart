import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/document/document.dart';
import '../../widgets/develop/sections/local/preset_brush_section.dart' show activePresetBrushProvider, presetStrokeLocal;
import '../document/document_state.dart';
import 'brush_state.dart';
import 'color_picker_state.dart';
import 'compare_state.dart';
import 'crop_state.dart';
import 'develop_tool_state.dart';
import 'local_state.dart';

/// The selected stroke. [radius] is its radius in canonical pixels when it was selected: size
/// changes are relative to it.
typedef SelectedStroke = ({NodeId local, NodeId component, NodeId id, double radius});

/// Editing painted strokes: the selected stroke, and whether "Select stroke" is on. Independent of
/// each other, neither in the history nor saved.
@immutable
class StrokeSelection {
  final SelectedStroke? stroke;

  /// The local adjustment for which "Select stroke" is on, null when off. A tap on the photo then
  /// selects a stroke instead of painting.
  final NodeId? picking;
  const StrokeSelection({this.stroke, this.picking});

  /// The local adjustment this belongs to, null when both are off.
  NodeId? get local => stroke?.local ?? picking;

  @override
  bool operator ==(Object other) => other is StrokeSelection && other.stroke == stroke && other.picking == picking;

  @override
  int get hashCode => Object.hash(stroke, picking);
}

/// Components of [l] whose strokes can be selected: enabled brushes with strokes.
Iterable<BrushComponent> pickableBrushes(LocalAdjustment l) =>
    l.components.whereType<BrushComponent>().where((c) => c.enabled && c.strokes.isNotEmpty);

/// The brush searched by "Previous stroke": the one that would get a stroke in [l] now, with
/// [selectedComponent] selected. Null when it is off, has no strokes, or the stroke would create a
/// component.
BrushComponent? previousStrokeTarget(LocalAdjustment l, NodeId? selectedComponent) {
  final t = LocalAdjustmentActions.brushTarget(l, selectedComponent);
  return t != null && t.enabled && t.strokes.isNotEmpty ? t : null;
}

/// The local adjustment that a stroke on this page would continue. Only its strokes can be selected
/// and edited.
///
/// On the local adjustments page the selected one, when the tool is a brush in painting mode. On
/// the dodge and burn, sponge and history restore pages the selected one, when it was created by
/// that tool and can be continued. Null on other pages, when read-only, and during crop or
/// side-by-side compare.
final strokeEditLocalProvider = Provider<NodeId?>((ref) => _strokeEditLocal(ref.watch));

/// Value of [strokeEditLocalProvider], read with [get]: `ref.watch`, or `ref.read` for the value at
/// this moment.
NodeId? _strokeEditLocal(ProviderReader get) {
  if (get(cropEditModeProvider) || get(compareViewModeProvider) == CompareViewMode.split) return null;
  final id = get(selectedLocalIdProvider);
  final preset = get(activePresetBrushProvider);
  if (id == null) return null;
  if (preset == null) {
    final painting = get(brushSettingsProvider.select((b) => b.mode == BrushMode.paint));
    if (!painting || get(developToolProvider) != DevelopTool.local) return null;
  }
  return get(
    documentProvider.select((s) {
      final doc = s.doc;
      if (doc == null || s.readOnly) return null;
      if (preset != null) return presetStrokeLocal(doc, id, preset)?.id;
      final l = doc.localById(id);
      return l == null || l.isPlaceholder ? null : id;
    }),
  );
}

/// State of stroke editing.
///
/// Only the selection is cleared when the stroke is gone, its component is turned off, or another
/// brush component is selected. Both are turned off when [strokeEditLocalProvider] or the photo
/// changes, or when "Select stroke" has nothing left to select, so neither is still on when the
/// user returns.
///
/// "Select stroke" and the color picker of the top bar exclude each other.
class StrokeSelectionNotifier extends Notifier<StrokeSelection> {
  @override
  StrokeSelection build() {
    ref.listen(developToolProvider, (_, _) => close());
    ref.listen(selectedLocalIdProvider, (_, _) => _recheck());
    ref.listen(cropEditModeProvider, (_, _) => _recheck());
    ref.listen(compareViewModeProvider, (_, _) => _recheck());
    ref.listen(brushSettingsProvider.select((b) => b.mode), (_, _) => _recheck());
    ref.listen(activePresetBrushProvider, (_, _) => _recheck());
    ref.listen(selectedComponentIdProvider, (_, next) {
      final local = state.local, c = local == null || next == null ? null : _local(local)?.componentById(next);
      if (c != null && c is! BrushComponent) return close();
      if (state.stroke case final s? when s.component != next) deselect();
    });
    ref.listen(documentProvider, (_, _) => _recheck());
    ref.listen(colorPickerModeProvider, (_, on) {
      if (on) _stopPicking();
    });
    return const StrokeSelection();
  }

  LocalAdjustment? _local(NodeId id) => ref.read(documentProvider).doc?.localById(id);

  /// [strokeEditLocalProvider] at this moment; the provider itself only follows with the next
  /// refresh.
  NodeId? get _editLocal => _strokeEditLocal(ref.read);

  /// Checks whether what is on may stay on.
  void _recheck() {
    final local = state.local;
    if (local == null) return;
    final l = _editLocal == local ? _local(local) : null;
    if (l == null) return close();
    if (state.stroke case final s?) {
      final c = l.componentById(s.component);
      if (c is! BrushComponent || !c.enabled || c.strokeById(s.id) == null) deselect();
    }
    if (state.picking != null && pickableBrushes(l).isEmpty) close();
  }

  /// Selects stroke [stroke] of [component] in the current local adjustment. Does nothing when it
  /// is not there or the component is off.
  void select(NodeId component, NodeId stroke) {
    final local = _editLocal;
    final c = local == null ? null : _local(local)?.componentById(component);
    final s = c is BrushComponent && c.enabled ? c.strokeById(stroke) : null;
    if (local == null || s == null) return;
    // Change the component first: the other way round, its change would clear the new selection.
    ref.read(selectedComponentIdProvider.notifier).set(component);
    state = StrokeSelection(
      stroke: (local: local, component: component, id: stroke, radius: s.radius),
      picking: state.picking,
    );
  }

  /// "Previous stroke": the last one of [previousStrokeTarget], or the one before the selected
  /// stroke when that is in this component. Wraps around at the first.
  void selectPrevious() {
    final local = _editLocal;
    final l = local == null ? null : _local(local);
    final target = l == null ? null : previousStrokeTarget(l, ref.read(selectedComponentIdProvider));
    if (target == null) return;
    final strokes = target.strokes, cur = state.stroke;
    final i = cur != null && cur.component == target.id ? strokes.indexWhere((s) => s.id == cur.id) : -1;
    select(target.id, strokes[i > 0 ? i - 1 : strokes.length - 1].id);
  }

  /// Turns "Select stroke" on or off without changing the selection. Cannot be turned on without
  /// selectable strokes. Turning it on closes the color picker.
  void togglePicking() {
    if (state.picking != null) return _stopPicking();
    final local = _editLocal;
    final l = local == null ? null : _local(local);
    if (l == null || pickableBrushes(l).isEmpty) return;
    ref.read(colorPickerModeProvider.notifier).set(false);
    state = StrokeSelection(stroke: state.stroke, picking: local);
  }

  void _stopPicking() {
    if (state.picking != null) state = StrokeSelection(stroke: state.stroke);
  }

  /// Clears only the selection.
  void deselect() {
    if (state.stroke != null) state = StrokeSelection(picking: state.picking);
  }

  /// Turns both off.
  void close() {
    if (state.local != null) state = const StrokeSelection();
  }
}

final strokeSelectionProvider = NotifierProvider<StrokeSelectionNotifier, StrokeSelection>(
  StrokeSelectionNotifier.new,
);
