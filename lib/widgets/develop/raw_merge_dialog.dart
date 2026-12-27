import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_typography.dart';
import '../../native/raw_merge.dart';
import '../../services/hdr/raw_merge_job.dart';
import '../../state/providers.dart';

/// 合成 HDR 的选择。[dng] 为 false 是存成 PNG，另外两样用不上
typedef RawMergeOptions = ({bool dng, RawMergeDeghost deghost, bool auto});

/// 选了 [count] 张 RAW：问存成什么、怎么合。窄的窗口上是底部面板，宽的是对话框；取消了回 null。
/// 打开时是上次的选择，点「合成」才记下新的
Future<RawMergeOptions?> showRawMergeDialog(BuildContext context, {required int count}) =>
    MediaQuery.sizeOf(context).width < 600
    ? showModalBottomSheet(
        context: context,
        showDragHandle: true,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (_) => _RawMergeForm(count, sheet: true),
      )
    : showDialog(context: context, builder: (_) => _RawMergeForm(count, sheet: false));

class _RawMergeForm extends ConsumerStatefulWidget {
  const _RawMergeForm(this.count, {required this.sheet});
  final int count;
  final bool sheet;

  @override
  ConsumerState<_RawMergeForm> createState() => _RawMergeFormState();
}

class _RawMergeFormState extends ConsumerState<_RawMergeForm> {
  late final _fitsDng = widget.count <= kRawMergeMaxFrames;
  late var _dng = _fitsDng && ref.read(rawMergeDngProvider);
  late var _deghost = ref.read(rawMergeDeghostProvider);
  late var _auto = ref.read(rawMergeAutoProvider);

  void _start() {
    // 张数太多、只能存成 PNG 的，不算是选的
    if (_fitsDng) ref.read(rawMergeDngProvider.notifier).set(_dng);
    if (_dng) {
      ref.read(rawMergeDeghostProvider.notifier).set(_deghost);
      ref.read(rawMergeAutoProvider.notifier).set(_auto);
    }
    Navigator.pop(context, (dng: _dng, deghost: _deghost, auto: _auto));
  }

  @override
  Widget build(BuildContext context) {
    final title = Text('${tr('hdrMerge')}  ·  ${widget.count}');
    final actions = [
      TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('cancel'))),
      FilledButton(onPressed: _start, child: Text(tr('rawMergeStart'))),
    ];
    if (!widget.sheet) {
      return AlertDialog(
        title: title,
        content: SizedBox(width: 360, child: SingleChildScrollView(child: _options())),
        actions: actions,
      );
    }
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(AppSpacing.inset, 0, AppSpacing.inset, AppSpacing.sm),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DefaultTextStyle.merge(
              style: AppTypography.headline.copyWith(color: AppColors.text),
              child: title,
            ),
            const SizedBox(height: AppSpacing.lg),
            Flexible(child: SingleChildScrollView(child: _options())),
            const SizedBox(height: AppSpacing.lg),
            OverflowBar(alignment: MainAxisAlignment.end, spacing: AppSpacing.sm, children: actions),
          ],
        ),
      ),
    );
  }

  Widget _options() => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _label('rawMergeSaveAs'),
      _choice({true: 'rawMergeDng', false: 'rawMergePng'}, _dng, (v) => _dng = v, disabled: {if (!_fitsDng) true}),
      if (!_fitsDng)
        Padding(
          padding: const EdgeInsets.only(top: AppSpacing.xs),
          child: Text(
            tr('rawMergeTooMany', args: ['$kRawMergeMaxFrames']),
            style: AppTypography.caption.copyWith(color: AppColors.text3),
          ),
        ),
      if (_dng) ...[
        const SizedBox(height: AppSpacing.lg),
        _label('rawMergeDeghost'),
        _choice(
          const {
            RawMergeDeghost.off: 'rawMergeDeghostOff',
            RawMergeDeghost.low: 'qualityLow',
            RawMergeDeghost.medium: 'qualityMedium',
            RawMergeDeghost.high: 'qualityHigh',
          },
          _deghost,
          (v) => _deghost = v,
        ),
        const SizedBox(height: AppSpacing.sm),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(tr('rawMergeAuto'), style: AppTypography.title),
          subtitle: Text(tr('rawMergeAutoHint'), style: AppTypography.label.copyWith(color: AppColors.text3)),
          value: _auto,
          onChanged: (v) => setState(() => _auto = v),
        ),
      ],
    ],
  );

  Widget _label(String key) => Padding(
    padding: const EdgeInsets.only(bottom: AppSpacing.sm),
    child: Text(tr(key), style: AppTypography.label.copyWith(color: AppColors.text2)),
  );

  /// 几选一；[labels] 是翻译键。字号大得一行放不下的，缩到放得下：折行会超出按钮的高度
  Widget _choice<T>(Map<T, String> labels, T value, void Function(T v) set, {Set<T> disabled = const {}}) =>
      SegmentedButton<T>(
        segments: [
          for (final MapEntry(key: v, value: label) in labels.entries)
            ButtonSegment(
              value: v,
              enabled: !disabled.contains(v),
              label: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(tr(label), style: AppTypography.label, maxLines: 1),
              ),
            ),
        ],
        selected: {value},
        showSelectedIcon: false,
        onSelectionChanged: (s) => setState(() => set(s.first)),
      );
}
