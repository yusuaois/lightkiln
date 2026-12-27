import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/document/document.dart';
import '../../../../core/registry/registry.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../core/theme/app_typography.dart';
import '../../../../state/providers.dart';
import '../shared.dart';
import 'local_controls.dart';
import 'local_section.dart';
import 'local_view.dart';
import 'stroke_edit_controls.dart';

/// Dodge, burn, sponge and history restore: brush presets of local adjustments.
///
/// When the selected one was not made by the same preset (and direction), a stroke creates a new
/// local adjustment and selects it. Strength and range belong to the current item and change all
/// its strokes; painting over them again only brings the mask closer to 100%. "New" starts another
/// item.
///
/// A new history restore uses the source set in the history panel and cannot paint without one
/// ([presetStrokePlacement]).
enum PresetBrush { dodge, burn, saturate, desaturate, restore }

extension PresetBrushSpec on PresetBrush {
  BrushToolPreset get preset => switch (this) {
    PresetBrush.dodge => _presetById(BrushToolPreset.dodgeId),
    PresetBrush.burn => _presetById(BrushToolPreset.burnId),
    PresetBrush.saturate || PresetBrush.desaturate => _presetById(BrushToolPreset.spongeId),
    PresetBrush.restore => _presetById(BrushToolPreset.historyRestoreId),
  };

  /// Sign of the parameter: dodge +EV, burn −EV, sponge + to saturate and − to desaturate.
  double get sign => this == PresetBrush.burn || this == PresetBrush.desaturate ? -1 : 1;

  bool get isSponge => this == PresetBrush.saturate || this == PresetBrush.desaturate;
}

BrushToolPreset _presetById(String id) =>
    brushToolPresets.firstWhere((p) => p.id == id);

@immutable
class PresetBrushState {
  final PresetBrush dodgeBurn;
  final PresetBrush sponge;

  /// Strength of a new item as an absolute value: EV for dodge and burn, saturation for the sponge.
  final double ev;
  final double saturation;
  final LumPreset range;

  const PresetBrushState({
    this.dodgeBurn = PresetBrush.dodge,
    this.sponge = PresetBrush.desaturate,
    this.ev = 0.5,
    this.saturation = 40,
    this.range = LumPreset.midtones,
  });

  PresetBrushState copyWith({
    PresetBrush? dodgeBurn,
    PresetBrush? sponge,
    double? ev,
    double? saturation,
    LumPreset? range,
  }) => PresetBrushState(
    dodgeBurn: dodgeBurn ?? this.dodgeBurn,
    sponge: sponge ?? this.sponge,
    ev: ev ?? this.ev,
    saturation: saturation ?? this.saturation,
    range: range ?? this.range,
  );
}

class PresetBrushNotifier extends Notifier<PresetBrushState> {
  @override
  PresetBrushState build() => const PresetBrushState();
  void set(PresetBrushState s) => state = s;
}

final presetBrushProvider =
    NotifierProvider<PresetBrushNotifier, PresetBrushState>(PresetBrushNotifier.new);

/// Preset brush of the current tool (dodge and burn, sponge, history restore), null for other
/// tools.
final activePresetBrushProvider = Provider<PresetBrush?>((ref) {
  final st = ref.watch(presetBrushProvider);
  return switch (ref.watch(developToolProvider)) {
    DevelopTool.dodgeBurn => st.dodgeBurn,
    DevelopTool.sponge => st.sponge,
    DevelopTool.historyRestore => PresetBrush.restore,
    _ => null,
  };
});

/// The brush of this page (dodge and burn, or sponge) that made [l]. Null when none of them did.
PresetBrush? presetBrushOf(LocalAdjustment l, {required bool sponge}) {
  final pages = sponge
      ? const [PresetBrush.saturate, PresetBrush.desaturate]
      : const [PresetBrush.dodge, PresetBrush.burn];
  for (final b in pages) {
    if (isPresetLocal(l, b)) return b;
  }
  return null;
}

/// Whether [l] was made by the preset brush [b], with the same preset and direction. A history
/// restore is recognized by its effect type.
bool isPresetLocal(LocalAdjustment l, PresetBrush b) {
  if (l.isPlaceholder) return false;
  if (b == PresetBrush.restore) return l.effect is HistoryRestoreEffect;
  if (l.presetId != b.preset.id) return false;
  final key = b.preset.paramKey;
  final v = key == null ? 0.0 : (l.paramValues?.valueOf(key) ?? 0);
  // Saturate and desaturate are one preset, told apart by the sign of the parameter.
  return !b.isSponge || v == 0 || v.sign == b.sign;
}

/// Commits a stroke of a preset brush: adds it to the selected local adjustment when that was made
/// by the same preset, otherwise creates and selects a new one in the same edit.
void commitPresetStroke(WidgetRef ref, PresetBrush b, Stroke stroke) => commitPresetStrokeWith(ref.read, b, stroke);

/// Same as [commitPresetStroke], without the `ref` of a widget. [read] can be
/// `ProviderContainer.read`, to commit a stroke when the overlay is unmounted during it.
void commitPresetStrokeWith(ProviderReader read, PresetBrush b, Stroke stroke) {
  final p = presetStrokePlacement(read, b);
  if (p != null) LocalAdjustmentActions.reading(read).commitStroke(p, stroke);
}

/// Local adjustment that a stroke of [b] can continue: the one in [selected] when it was made by
/// the same preset, for a history restore only with a usable snapshot. Null when the stroke must
/// create a new one.
LocalAdjustment? presetStrokeLocal(EditDocument doc, NodeId? selected, PresetBrush b) {
  final cur = selected == null ? null : doc.localById(selected);
  if (cur == null || !isPresetLocal(cur, b)) return null;
  return switch (cur.effect) {
    HistoryRestoreEffect(:final snapshotId) when doc.snapshotRefStatus(snapshotId) != SnapshotRefStatus.ok => null,
    _ => cur,
  };
}

/// Where a stroke of [b] would go now: into the selected local adjustment when it was made by the
/// same preset, otherwise into a new one, created with the stroke in the same edit and then
/// selected. Null without a document. The live picture and the commit use the same placement.
///
/// A history restore paints into the selected item when its snapshot is usable, whatever the
/// current source is. Otherwise it creates one from the snapshot of the source
/// ([HistoryPanelState.brushSource]), writing the snapshot and its references into the document in
/// the same edit. Null without a source.
BrushStrokePlacement? presetStrokePlacement(ProviderReader read, PresetBrush b) {
  final doc = read(documentProvider).doc;
  if (doc == null) return null;
  final actions = LocalAdjustmentActions.reading(read);
  final cur = presetStrokeLocal(doc, read(selectedLocalIdProvider), b);
  if (cur != null) return actions.placementFor(cur.id);
  if (b == PresetBrush.restore) {
    final source = read(historyPanelProvider).brushSource;
    return source == null ? null : actions.historyRestorePlacement(b.preset, source);
  }
  final st = read(presetBrushProvider);
  return actions.presetPlacement(
    b.preset,
    paramValue: b.sign * (b.isSponge ? st.saturation : st.ev),
    range: b.isSponge ? null : st.range,
  );
}

/// The pages for dodge and burn, and for the sponge.
class PresetBrushSection extends ConsumerWidget {
  final bool sponge;
  const PresetBrushSection({super.key, required this.sponge});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final st = ref.watch(presetBrushProvider);
    final n = ref.read(presetBrushProvider.notifier);
    final brush = sponge ? st.sponge : st.dodgeBurn;
    final key = brush.preset.paramKey!;
    final selectedId = ref.watch(selectedLocalIdProvider);
    // Strength and range of the selected item, when this brush made it.
    final current = ref.watch(
      documentProvider.select((s) {
        final l = selectedId == null ? null : s.doc?.localById(selectedId);
        if (l == null || !isPresetLocal(l, brush)) return null;
        return (
          id: l.id,
          value: (l.paramValues?.valueOf(key) ?? 0).abs(),
          curve: l.components.whereType<LuminanceRangeComponent>().firstOrNull?.curve,
        );
      }),
    );
    final value = current?.value ?? (sponge ? st.saturation : st.ev);
    // Which preset is lit: none when the selected item has a custom range, and the one for new
    // items when nothing is selected.
    final range = switch (current?.curve) {
      LumPresetCurve(:final preset) => preset,
      LumCustomCurve() => null,
      null => st.range,
    };

    void setValue(double v) {
      if (current != null) {
        LocalAdjustmentActions(ref).updateLocal(current.id, (l) => l.withParam(key, brush.sign * v));
      } else {
        n.set(sponge ? st.copyWith(saturation: v) : st.copyWith(ev: v));
      }
    }

    void setRange(LumPreset r) {
      n.set(st.copyWith(range: r));
      if (current == null) return;
      ref.read(documentProvider.notifier).apply(
        (d) => d.updateLocal(current.id, (l) => l.copyWith(
          components: [
            for (final c in l.components)
              if (c is LuminanceRangeComponent) c.copyWith(curve: LumPresetCurve(r)) else c,
          ],
        )),
        labelKeys: [brush.preset.titleKey],
      );
    }

    final modes = sponge
        ? [(PresetBrush.saturate, 'spongeSaturate'), (PresetBrush.desaturate, 'spongeDesaturate')]
        : [(PresetBrush.dodge, 'dodgeBurnDodge'), (PresetBrush.burn, 'dodgeBurnBurn')];

    // Items made on this page, in both directions. Selecting one makes strength and range edit it,
    // and switches to its direction, so that later strokes are added to it.
    final items = watchLocalItems(ref, (l) => presetBrushOf(l, sponge: sponge) != null);
    final readOnly = ref.watch(documentProvider.select((s) => s.readOnly));

    void select(NodeId id) {
      if (id == selectedId) {
        ref.read(selectedLocalIdProvider.notifier).set(null);
        return;
      }
      final l = ref.read(documentProvider).doc?.localById(id);
      final b = l == null ? null : presetBrushOf(l, sponge: sponge);
      if (b == null) return;
      ref.read(selectedLocalIdProvider.notifier).set(id);
      n.set(sponge ? st.copyWith(sponge: b) : st.copyWith(dodgeBurn: b));
    }

    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SectionLabel(title: sponge ? SectionTags.sponge : SectionTags.dodgeBurn),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
            child: Text(
              tr(sponge ? 'spongeHint' : 'dodgeBurnHint'),
              style: AppTypography.caption.copyWith(color: AppColors.text3),
            ),
          ),
          if (items.isNotEmpty) ...[
            for (final item in items)
              LocalRow(
                key: ValueKey(item.id),
                index: item.index,
                isSelected: item.id == selectedId,
                readOnly: readOnly,
                onTap: () => select(item.id),
              ),
            const SizedBox(height: 4),
          ],
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
            child: SegmentedButton<PresetBrush>(
              segments: [
                for (final (b, k) in modes)
                  ButtonSegment(value: b, label: SegmentLabel(tr(k))),
              ],
              selected: {brush},
              showSelectedIcon: false,
              style: const ButtonStyle(visualDensity: VisualDensity.compact),
              onSelectionChanged: (s) =>
                  n.set(sponge ? st.copyWith(sponge: s.first) : st.copyWith(dodgeBurn: s.first)),
            ),
          ),
          if (!sponge)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
              child: SegmentedButton<LumPreset>(
                segments: [
                  ButtonSegment(value: LumPreset.shadows, label: SegmentLabel(tr('dodgeBurnShadows'))),
                  ButtonSegment(value: LumPreset.midtones, label: SegmentLabel(tr('dodgeBurnMidtones'))),
                  ButtonSegment(value: LumPreset.highlights, label: SegmentLabel(tr('dodgeBurnHighlights'))),
                ],
                selected: {?range},
                emptySelectionAllowed: true,
                showSelectedIcon: false,
                style: const ButtonStyle(visualDensity: VisualDensity.compact),
                onSelectionChanged: (s) {
                  if (s.isNotEmpty) setRange(s.first);
                },
              ),
            ),
          const MaskOverlayToggle(),
          DevelopSliderTile(
            label: tr(sponge ? 'saturation' : 'dodgeBurnExposure'),
            value: value,
            min: 0,
            max: sponge ? 100 : 2,
            fractionDigits: sponge ? 0 : 2,
            onChanged: setValue,
          ),
          const StrokeAwareBrushSettings(),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
            child: Text(
              current == null ? tr('localPresetNextNew') : tr('localPresetEditsCurrent'),
              style: AppTypography.caption.copyWith(color: AppColors.text3),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: current == null
                    ? null
                    : () => ref.read(selectedLocalIdProvider.notifier).set(null),
                icon: const Icon(Icons.add, size: 16),
                label: Text(tr('localPresetNew')),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
