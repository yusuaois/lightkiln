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

/// 局部调整面板（5c，文档 v2）：局部调整列表；选中项的蒙版（数量、反相、组件列表：加 / 减 / 交）
/// 和局部参数。名字为空的项（迁移生成的、新建的）按预设 / 第一个组件类型显示翻译后的默认名
/// （§3.5.11 决定 3，`display_names.dart`）
class LocalPanel extends ConsumerStatefulWidget {
  const LocalPanel({super.key});

  @override
  ConsumerState<LocalPanel> createState() => _LocalPanelState();
}

class _LocalPanelState extends ConsumerState<LocalPanel> {
  final _lastRow = GlobalKey(), _mask = GlobalKey();

  /// 新加的一项排在最后：它那一行到蒙版组件没有都看得见时，滚到那一行在面板顶上。面板放不下这一段、
  /// 又开着取样时，先让最下面「取样」那一行看得见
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

/// 局部调整的图标：恢复历史画面按效果类型，别的按预设，否则按第一个组件类型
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

/// 一行显示的东西：[shown] 是显示的名字，[given] 是用户起的（没有时为空），[missing] 是要用的快照缺失、读不懂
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

/// 局部调整列表的一行：图标、名字（空名按默认名显示）、改名、显隐、删除。局部调整面板和减淡 / 加深、
/// 海绵、恢复历史画面的面板共用。恢复历史画面的快照缺失、读不懂时图标换成提醒。只在自己显示的东西变了时重建
class LocalRow extends ConsumerWidget {
  /// 在文档的 `locals` 里排第几
  final int index;
  final bool isSelected;
  final bool readOnly;

  /// 点这一行（默认：选中 / 取消选中）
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
        // 选中：左边 2 的强调色条（和工具栏一样）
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
    // 对话框关掉时照片可能已经换了，这一行也不在了
    final docs = ref.read(documentProvider.notifier), path = ref.read(documentProvider).path;
    final newName = await showDialog<String>(
      context: context,
      builder: (_) => _RenameDialog(initial: row.given.isEmpty ? row.shown : row.given),
    );
    // 名字和界面显示的默认名相同：仍然留空（不把某种语言写进文件）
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

/// 改名的对话框：确定时返回去掉两头空白的名字，取消时返回 null。输入框的控制器跟着对话框走：关掉时的动画里还要用它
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

/// 一行小滑块（局部调整面板用）
class MiniSlider extends StatelessWidget {
  final String label;
  final double value;
  final double min;
  final double max;
  final ValueChanged<double>? onChanged;
  final String Function(double)? formatter;

  /// 填充的起点（参数的中性值）；不给时双向的参数从 0 填，单向的从最小值那一端填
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
        // 只读（几何不匹配）时显示但不能拖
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

/// 一行两个把手的小滑块，和 [MiniSlider] 一个样子。两端在 0–1 里，右边写 0–100 的整数
class MiniRangeSlider extends StatelessWidget {
  final String label;
  final double lo;
  final double hi;

  /// 轨道两边画出来的羽化，0–1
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

  /// 右边的字：两端取整之后是同一个数时只写一个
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
    // 最宽的是「99–100」：系统字号放大时缩小，不换行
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

/// 小滑块一行的排法：标签、滑块、数值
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
