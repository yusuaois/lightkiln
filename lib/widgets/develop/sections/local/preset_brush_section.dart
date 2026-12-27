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

/// 减淡 / 加深 / 海绵 / 恢复历史画面：局部调整的画笔预设（D4、§3.1.5 ③）。
///
/// LR 式（2026-11-08 决定）：落笔时如果选中的不是同一预设（同一方向）生成的局部调整，就新建一个并选中；
/// 强度和范围改的是当前这一项（它的所有笔画一起变，多涂只会让蒙版趋近 100%）；「新建」另起一项。
/// 恢复历史画面新建时用历史面板里设的源，没有源不能画（[presetStrokePlacement]）
enum PresetBrush { dodge, burn, saturate, desaturate, restore }

extension PresetBrushSpec on PresetBrush {
  BrushToolPreset get preset => switch (this) {
    PresetBrush.dodge => _presetById(BrushToolPreset.dodgeId),
    PresetBrush.burn => _presetById(BrushToolPreset.burnId),
    PresetBrush.saturate || PresetBrush.desaturate => _presetById(BrushToolPreset.spongeId),
    PresetBrush.restore => _presetById(BrushToolPreset.historyRestoreId),
  };

  /// 参数的正负：减淡 +EV，加深 −EV；海绵加饱和 +，降饱和 −
  double get sign => this == PresetBrush.burn || this == PresetBrush.desaturate ? -1 : 1;

  bool get isSponge => this == PresetBrush.saturate || this == PresetBrush.desaturate;
}

BrushToolPreset _presetById(String id) =>
    brushToolPresets.firstWhere((p) => p.id == id);

@immutable
class PresetBrushState {
  final PresetBrush dodgeBurn;
  final PresetBrush sponge;

  /// 新建时的强度（绝对值）：减淡 / 加深的 EV，海绵的饱和度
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

/// 当前工具对应的预设画笔（减淡 / 加深页、海绵页、恢复历史画面页）；其他工具为 null
final activePresetBrushProvider = Provider<PresetBrush?>((ref) {
  final st = ref.watch(presetBrushProvider);
  return switch (ref.watch(developToolProvider)) {
    DevelopTool.dodgeBurn => st.dodgeBurn,
    DevelopTool.sponge => st.sponge,
    DevelopTool.historyRestore => PresetBrush.restore,
    _ => null,
  };
});

/// 这一页（减淡 / 加深页或海绵页）的画笔里，生成 [l] 的那一支；不是这一页的项时为 null
PresetBrush? presetBrushOf(LocalAdjustment l, {required bool sponge}) {
  final pages = sponge
      ? const [PresetBrush.saturate, PresetBrush.desaturate]
      : const [PresetBrush.dodge, PresetBrush.burn];
  for (final b in pages) {
    if (isPresetLocal(l, b)) return b;
  }
  return null;
}

/// [l] 是不是 [b] 这支预设画笔（同一预设、同一方向）生成的。恢复历史画面按效果类型认
bool isPresetLocal(LocalAdjustment l, PresetBrush b) {
  if (l.isPlaceholder) return false;
  if (b == PresetBrush.restore) return l.effect is HistoryRestoreEffect;
  if (l.presetId != b.preset.id) return false;
  final key = b.preset.paramKey;
  final v = key == null ? 0.0 : (l.paramValues?.valueOf(key) ?? 0);
  // 海绵：加饱和 / 降饱和是同一个预设，按参数的正负区分
  return !b.isSponge || v == 0 || v.sign == b.sign;
}

/// 提交一笔预设画笔：选中的是同一预设生成的局部调整就加到它里面，否则新建一个（带着这一笔，
/// 同一次编辑）并选中
void commitPresetStroke(WidgetRef ref, PresetBrush b, Stroke stroke) => commitPresetStrokeWith(ref.read, b, stroke);

/// 同 [commitPresetStroke]，不经过控件的 `ref`（[read] 可以是 `ProviderContainer.read`：画到一半 overlay 被卸载时
/// 用它把这一笔提交进去）
void commitPresetStrokeWith(ProviderReader read, PresetBrush b, Stroke stroke) {
  final p = presetStrokePlacement(read, b);
  if (p != null) LocalAdjustmentActions.reading(read).commitStroke(p, stroke);
}

/// 预设画笔 [b] 的一笔能接着画进去的局部调整：选中的那一个（[selected]）是同一预设生成的，恢复历史画面的还要快照能用。
/// 没有时为 null：这一笔要新建一项
LocalAdjustment? presetStrokeLocal(EditDocument doc, NodeId? selected, PresetBrush b) {
  final cur = selected == null ? null : doc.localById(selected);
  if (cur == null || !isPresetLocal(cur, b)) return null;
  return switch (cur.effect) {
    HistoryRestoreEffect(:final snapshotId) when doc.snapshotRefStatus(snapshotId) != SnapshotRefStatus.ok => null,
    _ => cur,
  };
}

/// 预设画笔 [b] 现在画一笔会落在哪里：选中的是同一预设生成的局部调整就加到它里面，否则新建一个（带着这一笔，
/// 同一次编辑）并选中。没有文档时为 null。涂抹中的画面和提交用同一个放法（阶段 7b）。
///
/// 恢复历史画面：选中的那一个的快照能用就画进它，不看现在的源是哪一个；否则用源（[HistoryPanelState.brushSource]）的
/// 快照新建，快照和它引用的在同一次编辑里写进文档；没有源时为 null，不能画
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

/// 减淡 / 加深页和海绵页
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
    // 选中的那一项是这支画笔画出来的：它的强度和范围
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
    // 亮着哪一档：选中项的范围是自己定的时候一档都不亮；没有选中项时是新建用的那一档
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

    // 这一页画出来的项（减淡和加深、加饱和和降饱和都列出）：选中哪一项，强度和范围就改哪一项，
    // 并切到它的方向（之后的笔画加到它里面）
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
                  ButtonSegment(value: b, label: Text(tr(k), style: AppTypography.caption)),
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
                  ButtonSegment(value: LumPreset.shadows, label: Text(tr('dodgeBurnShadows'), style: AppTypography.caption)),
                  ButtonSegment(value: LumPreset.midtones, label: Text(tr('dodgeBurnMidtones'), style: AppTypography.caption)),
                  ButtonSegment(value: LumPreset.highlights, label: Text(tr('dodgeBurnHighlights'), style: AppTypography.caption)),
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
