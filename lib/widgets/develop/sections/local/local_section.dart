import 'dart:math' as math;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/constants/math_constants.dart';
import '../../../../core/document/document.dart';
import '../../../../core/registry/registry.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../core/theme/app_typography.dart';
import '../../../../core/theme/neutral_slider.dart';
import '../../../../services/local/sam_session.dart';
import '../../../../state/providers.dart';
import '../../tracked_slider.dart';
import '../shared.dart';
import 'history_restore_section.dart';
import 'local_controls.dart';
import 'local_view.dart';

/// Panel of the local adjustments: the list, and the mask (amount, invert, components) and
/// parameters of the selected one.
///
/// Items with an empty name (new or migrated) show a translated default name from the preset or the
/// type of the first component (`display_names.dart`).
class LocalPanel extends ConsumerStatefulWidget {
  const LocalPanel({super.key});

  @override
  ConsumerState<LocalPanel> createState() => _LocalPanelState();
}

class _LocalPanelState extends ConsumerState<LocalPanel> {
  final _lastRow = GlobalKey(), _mask = GlobalKey();

  /// Scrolls the new last item [id] to the top of the panel, unless everything from its row to the
  /// mask components is visible. When the panel cannot show that part and sampling is on, makes the
  /// "Sample" row at the bottom visible first.
  void _showAdded(NodeId? id) {
    if (id == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final row = _lastRow.currentContext, mask = _mask.currentContext?.findRenderObject();
      if (row == null || mask == null) return;
      final box = row.findRenderObject()!, viewport = RenderAbstractViewport.of(box);
      final position = Scrollable.of(row).position;
      final top = viewport.getOffsetToReveal(box, 0).offset, bottom = viewport.getOffsetToReveal(mask, 1).offset;
      if (bottom <= position.pixels && position.pixels <= top) return;
      position.moveTo(
        ref.read(componentSampleProvider) == null ? top : math.max(top, bottom),
        duration: MediaQuery.disableAnimationsOf(context) ? null : const Duration(milliseconds: 200),
        curve: Curves.easeOut,
        clamp: true,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final items = watchLocalItems(ref);
    final readOnly = ref.watch(documentProvider.select((s) => s.readOnly));
    final selectedId = ref.watch(selectedLocalIdProvider);
    final selected = watchSelectedLocal(ref);

    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SectionLabel(title: SectionTags.local),
          const SizedBox(height: 6),
          if (!readOnly) _AddButtons(ref: ref, onAdded: _showAdded),
          if (items.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              child: Text(
                tr('notAddedLocalAdjustment'),
                style: AppTypography.caption.copyWith(
                  color: AppColors.text3,
                ),
              ),
            ),
          for (final item in items)
            LocalRow(
              key: item == items.last ? _lastRow : null,
              index: item.index,
              isSelected: item.id == selectedId,
              readOnly: readOnly,
            ),
          if (selected != null && !selected.isPlaceholder) ...[
            const SizedBox(height: 6),
            const Divider(height: 1, color: AppColors.hairline),
            const MaskOverlayToggle(),
            LocalMaskControls(key: _mask, local: selected, readOnly: readOnly),
            const Divider(height: 1, color: AppColors.hairline),
            if (selected.effect is HistoryRestoreEffect)
              HistoryRestoreControls(id: selected.id, readOnly: readOnly)
            else
              LocalParamsControls(local: selected, readOnly: readOnly),
            const SizedBox(height: 8),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: TextButton(
                onPressed: () =>
                    ref.read(selectedLocalIdProvider.notifier).set(null),
                child: Text(tr('done'), style: AppTypography.caption),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _AddButtons extends StatelessWidget {
  final WidgetRef ref;
  final ValueChanged<NodeId?> onAdded;
  const _AddButtons({required this.ref, required this.onAdded});

  Widget _button(String label, NodeId? Function() add) => Expanded(
    child: OutlinedButton(
      style: OutlinedButton.styleFrom(
        visualDensity: VisualDensity.compact,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: const EdgeInsets.symmetric(horizontal: 6),
      ),
      onPressed: () => onAdded(add()),
      child: SegmentLabel(label),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final actions = LocalAdjustmentActions(ref);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
      child: Row(
        children: [
          _button(tr('linear'), actions.addLinear),
          const SizedBox(width: 6),
          _button(tr('radial'), actions.addRadial),
          const SizedBox(width: 6),
          _button(tr('brush'), actions.addBrush),
          const SizedBox(width: 6),
          _button(tr('localColor'), actions.addColorRange),
        ],
      ),
    );
  }
}

/// Icon of a local adjustment: by effect type for a history restore, otherwise by preset, then by
/// the type of the first component.
IconData localIcon(LocalAdjustment l) {
  if (l.effect is HistoryRestoreEffect) return Icons.settings_backup_restore_outlined;
  switch (l.presetId) {
    case BrushToolPreset.dodgeId:
      return Icons.wb_sunny_outlined;
    case BrushToolPreset.burnId:
      return Icons.nights_stay_outlined;
    case BrushToolPreset.spongeId:
      return Icons.water_drop_outlined;
  }
  for (final c in l.components) {
    switch (c) {
      case LinearGradientComponent():
        return Icons.gradient;
      case RadialGradientComponent():
        return Icons.brightness_5;
      case BrushComponent():
        return Icons.brush;
      case RasterComponent():
        return Icons.center_focus_strong;
      case ColorRangeComponent():
        return Icons.palette_outlined;
      case LuminanceRangeComponent() || UnknownComponent():
        continue;
    }
  }
  return Icons.layers_outlined;
}

/// What a row shows: [shown] is the displayed name, [given] the one set by the user (empty without
/// one), and [missing] means that the snapshot it needs is missing or unreadable.
typedef _RowView = ({
  NodeId id,
  String shown,
  String given,
  bool placeholder,
  bool enabled,
  bool missing,
  IconData icon,
});

_RowView? _rowView(EditDocument? doc, int index) {
  if (doc == null || index >= doc.locals.length) return null;
  final local = doc.locals[index];
  final placeholder = local.isPlaceholder;
  final effect = local.effect;
  final snapshot = effect is HistoryRestoreEffect ? doc.snapshots[effect.snapshotId] : null;
  final missing = effect is HistoryRestoreEffect && snapshot is! HistorySnapshot;
  return (
    id: local.id,
    shown: placeholder
        ? tr('localUnknownItem')
        : localDisplayName(
            doc.locals,
            index,
            historyName: (_) => snapshot is HistorySnapshot ? snapshotName(snapshot, tr) : null,
          ).resolve((k, a) => tr(k, args: a)),
    given: local.name,
    placeholder: placeholder,
    enabled: local.enabled,
    missing: missing,
    icon: placeholder ? Icons.help_outline : (missing ? Icons.warning_amber_rounded : localIcon(local)),
  );
}

/// A row in the list of local adjustments: icon, name, rename, visibility and delete. Shared by the
/// panels of local adjustments, dodge and burn, sponge and history restore.
///
/// A history restore whose snapshot is missing or unreadable shows a warning icon. Rebuilds only
/// when what it shows changes.
class LocalRow extends ConsumerWidget {
  /// Position in `locals` of the document.
  final int index;
  final bool isSelected;
  final bool readOnly;

  /// Tap on the row. By default selects or deselects it.
  final VoidCallback? onTap;
  const LocalRow({
    super.key,
    required this.index,
    required this.isSelected,
    required this.readOnly,
    this.onTap,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final row = ref.watch(documentProvider.select((s) => _rowView(s.doc, index)));
    if (row == null) return const SizedBox.shrink();
    final placeholder = row.placeholder;
    final color = isSelected ? AppColors.text : AppColors.text2;
    final primary = Theme.of(context).colorScheme.primary;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: placeholder
            ? null
            : onTap ??
                  () {
                    ref
                        .read(selectedLocalIdProvider.notifier)
                        .set(isSelected ? null : row.id);
                    SamSession.instance.resetPoints();
                  },
        // Selected: a bar in the accent color on the left, 2 wide, as in the toolbar.
        child: Container(
          padding: const EdgeInsets.fromLTRB(14, 4, 16, 4),
          decoration: BoxDecoration(
            color: isSelected ? AppColors.hairline : null,
            border: Border(left: BorderSide(color: isSelected ? primary : Colors.transparent, width: 2)),
          ),
          child: Row(
            children: [
              Icon(row.icon, size: 14, color: row.missing ? AppColors.warning : color),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  row.shown,
                  style: AppTypography.label.copyWith(color: color),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (!readOnly && !placeholder) ...[
                _icon(Icons.edit_outlined, () => _rename(context, ref, row)),
                _icon(
                  row.enabled ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                  () => ref.read(documentProvider.notifier).apply(
                    (d) => d.updateLocal(
                      row.id,
                      (l) => l.copyWith(enabled: !l.enabled),
                    ),
                    labelKeys: const ['local'],
                  ),
                ),
              ],
              if (!readOnly)
                _icon(Icons.close, () {
                  LocalAdjustmentActions(ref).deleteLocal(row.id);
                  SamSession.instance.resetPoints();
                }),
            ],
          ),
        ),
      ),
    );
  }

  Widget _icon(IconData icon, VoidCallback onPressed) => IconButton(
    icon: Icon(icon, size: 14, color: AppColors.text3),
    onPressed: onPressed,
    padding: EdgeInsets.zero,
    visualDensity: VisualDensity.compact,
    constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
  );

  Future<void> _rename(BuildContext context, WidgetRef ref, _RowView row) async {
    // When the dialog closes, the photo may have changed and this row may be gone.
    final docs = ref.read(documentProvider.notifier), path = ref.read(documentProvider).path;
    final newName = await showDialog<String>(
      context: context,
      builder: (_) => _RenameDialog(initial: row.given.isEmpty ? row.shown : row.given),
    );
    // Same as the default name shown: keep it empty, so that no language gets into the file.
    if (newName == null || newName == row.given) return;
    final value = newName == row.shown ? '' : newName;
    if (value == row.given) return;
    docs.applyTo(
      path,
      (d) => d.updateLocal(row.id, (l) => l.copyWith(name: value)),
      labelKeys: const ['rename'],
    );
  }
}

/// Rename dialog. Returns the trimmed name, or null when cancelled. It owns the text controller,
/// which its closing animation still needs.
class _RenameDialog extends StatefulWidget {
  const _RenameDialog({required this.initial});
  final String initial;

  @override
  State<_RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<_RenameDialog> {
  late final _ctrl = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _done() => Navigator.pop(context, _ctrl.text.trim());

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(tr('rename')),
    scrollable: true,
    content: TextField(
      controller: _ctrl,
      autofocus: true,
      textInputAction: TextInputAction.done,
      onSubmitted: (_) => _done(),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('cancel'))),
      TextButton(onPressed: _done, child: Text(tr('confirm'))),
    ],
  );
}

/// Small slider in one row, for the local adjustments panel.
class MiniSlider extends StatelessWidget {
  final String label;
  final double value;
  final double min;
  final double max;
  final ValueChanged<double>? onChanged;
  final String Function(double)? formatter;

  /// Start of the fill, the neutral value of the parameter. By default 0 for two-sided parameters
  /// and the minimum for others.
  final double? neutral;
  const MiniSlider({
    super.key,
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
    this.formatter,
    this.neutral,
  });

  @override
  Widget build(BuildContext context) {
    final origin = neutral ?? (min < 0 && max > 0 ? 0.0 : min);
    final span = max - min;
    final neutralAt = span > 0 ? ((origin - min) / span).clamp(0.0, 1.0) : 0.0;
    final isNeutral = (value - origin).abs() < kParamEpsilon;
    return _MiniRow(
      label: label,
      slider: SliderTheme(
        data: SliderTheme.of(context).copyWith(trackHeight: 2, trackShape: NeutralTrackShape(neutral: neutralAt)),
        // When read-only (geometry mismatch) it is shown but cannot be dragged.
        child: IgnorePointer(
          ignoring: onChanged == null,
          child: Opacity(
            opacity: onChanged == null ? 0.4 : 1,
            child: TrackedSlider(value: value.clamp(min, max), min: min, max: max, onChanged: onChanged ?? (_) {}),
          ),
        ),
      ),
      value: Text(
        formatter != null ? formatter!(value) : value.round().toString(),
        textAlign: TextAlign.right,
        style: AppTypography.value.copyWith(color: isNeutral ? AppColors.text3 : AppColors.text),
      ),
    );
  }
}

/// Small slider with two handles in one row, looking like [MiniSlider]. The ends are in 0–1 and
/// shown as integers from 0 to 100.
class MiniRangeSlider extends StatelessWidget {
  final String label;
  final double lo;
  final double hi;

  /// Feather drawn on both sides of the range, 0–1.
  final double feather;
  final void Function(double lo, double hi) onChanged;
  const MiniRangeSlider({
    super.key,
    required this.label,
    required this.lo,
    required this.hi,
    required this.onChanged,
    this.feather = 0,
  });

  /// Text on the right. A single number when both ends round to the same.
  static String text(double lo, double hi) {
    final a = (lo * 100).round(), b = (hi * 100).round();
    return a == b ? '$a' : '$a–$b';
  }

  @override
  Widget build(BuildContext context) => _MiniRow(
    label: label,
    slider: SliderTheme(
      data: SliderTheme.of(context).copyWith(trackHeight: 2),
      child: TrackedRangeSlider(
        values: RangeValues(lo, hi),
        feather: feather,
        onChanged: (v) => onChanged(v.start, v.end),
      ),
    ),
    // The widest text is "99–100": shrink it with a large system font instead of wrapping.
    value: FittedBox(
      fit: BoxFit.scaleDown,
      alignment: Alignment.centerRight,
      child: Text(
        text(lo, hi),
        maxLines: 1,
        softWrap: false,
        style: AppTypography.value.copyWith(color: AppColors.text),
      ),
    ),
  );
}

/// Layout of a small slider row: label, slider, value.
class _MiniRow extends StatelessWidget {
  final String label;
  final Widget slider;
  final Widget value;
  const _MiniRow({required this.label, required this.slider, required this.value});

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16),
    child: Row(
      children: [
        SizedBox(
          width: textCellWidth(context, 64),
          child: Text(label, style: AppTypography.label.copyWith(color: AppColors.text2)),
        ),
        Expanded(child: slider),
        SizedBox(width: textCellWidth(context, 42), child: value),
      ],
    ),
  );
}
