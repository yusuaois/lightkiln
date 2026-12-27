import 'dart:math' as math;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/document/document.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../core/theme/app_typography.dart';
import '../../../../state/providers.dart';
import '../shared.dart';
import 'local_controls.dart';
import 'local_section.dart';

/// 改一笔的大小：相对选中时的百分比，[kStrokeSizeMin]–[kStrokeSizeMax]。滑块走的是位置 0..1，对数刻度，中点是 100
const int kStrokeSizeMin = 25, kStrokeSizeMax = 400;

int strokeSizeFromSlider(double t) =>
    (kStrokeSizeMin * math.pow(kStrokeSizeMax / kStrokeSizeMin, t.clamp(0.0, 1.0))).round();

/// [strokeSizeFromSlider] 的反函数；范围之外的落在两端
double strokeSizeToSlider(num percent) =>
    math.log(percent.clamp(kStrokeSizeMin, kStrokeSizeMax) / kStrokeSizeMin) / math.log(kStrokeSizeMax / kStrokeSizeMin);

/// 画笔设置，连同改画过的笔画（局部画笔、减淡 / 加深、海绵、恢复历史画面共用）。第一行「选择笔画」「上一笔」一直在；
/// 有选中的一笔时下面是它的设置，代替画笔自己的；开着「选择笔画」、还没选中时只有一句说明
class StrokeAwareBrushSettings extends ConsumerWidget {
  final bool showAutoMask;
  final bool showErase;
  const StrokeAwareBrushSettings({super.key, this.showAutoMask = false, this.showErase = true});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (selected, picking) = ref.watch(strokeSelectionProvider.select((s) => (s.stroke, s.picking != null)));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _StrokePickRow(),
        if (selected != null)
          // 换了选中的一笔就换一套滑块：拖到一半的那一条卸载时照常提交，新的不会接着被拖
          _SelectedStrokeControls(key: ValueKey(selected.id), selected: selected)
        else if (picking)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
            child: Text(tr('localStrokePickHint'), style: AppTypography.caption.copyWith(color: AppColors.text3)),
          )
        else
          BrushStrokeSettings(showAutoMask: showAutoMask, showErase: showErase),
      ],
    );
  }
}

/// 「选择笔画」「上一笔」。没有笔画可选时变淡、点不动；跟着每一笔变的只有它
class _StrokePickRow extends ConsumerWidget {
  const _StrokePickRow();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final local = ref.watch(strokeEditLocalProvider);
    final component = ref.watch(selectedComponentIdProvider);
    final picking = ref.watch(strokeSelectionProvider.select((s) => s.picking != null));
    final (canPick, hasPrevious) = ref.watch(
      documentProvider.select((s) {
        final l = local == null ? null : s.doc?.localById(local);
        return l == null
            ? (false, false)
            : (pickableBrushes(l).isNotEmpty, previousStrokeTarget(l, component) != null);
      }),
    );
    final n = ref.read(strokeSelectionProvider.notifier);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 2),
      child: Wrap(
        spacing: 8,
        runSpacing: 4,
        children: [
          PillChip(
            icon: Icons.touch_app_outlined,
            label: tr('localStrokePick'),
            isActive: picking,
            onTap: picking || canPick ? n.togglePicking : null,
          ),
          PillChip(
            icon: Icons.skip_previous_outlined,
            label: tr('localStrokePrevious'),
            isActive: false,
            onTap: hasPrevious ? n.selectPrevious : null,
          ),
        ],
      ),
    );
  }
}

/// 选中的一笔的设置：删除、完成，大小、硬度、流量。它现在的数自己从文档里看；出了滑块范围的只在显示时收住。
/// 刚选中时面板滚到整块看得见的地方，本来就看得见时不动
class _SelectedStrokeControls extends ConsumerStatefulWidget {
  final SelectedStroke selected;
  const _SelectedStrokeControls({super.key, required this.selected});

  @override
  ConsumerState<_SelectedStrokeControls> createState() => _SelectedStrokeControlsState();
}

class _SelectedStrokeControlsState extends ConsumerState<_SelectedStrokeControls> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      context.findRenderObject()?.showOnScreen(
        duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 200),
        curve: Curves.easeOut,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final selected = widget.selected;
    final (:local, :component, :id, radius: _) = selected;
    final now = ref.watch(
      documentProvider.select((s) {
        final c = s.doc?.localById(local)?.componentById(component);
        final stroke = c is BrushComponent ? c.strokeById(id) : null;
        return stroke == null
            ? null
            : (radius: stroke.radius, hardness: stroke.hardness, flow: stroke.opacity, erase: stroke.mode == StrokeMode.erase);
      }),
    );
    if (now == null) return const SizedBox.shrink();
    final actions = LocalAdjustmentActions(ref);
    void edit(Stroke Function(Stroke s) f) => actions.editStroke(local, component, id, f);
    String percent(double v) => (v * 100).round().toString();
    final size = (now.radius / selected.radius * 100).round().clamp(kStrokeSizeMin, kStrokeSizeMax);

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 2),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  tr(now.erase ? 'localStrokeSelectedErase' : 'localStrokeSelected'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.label.copyWith(color: AppColors.text2),
                ),
              ),
              const SizedBox(width: 8),
              PillChip(
                icon: Icons.delete_outline,
                label: tr('delete'),
                isActive: false,
                onTap: () => actions.deleteStroke(local, component, id),
              ),
              const SizedBox(width: 8),
              PillChip(
                icon: Icons.check,
                label: tr('done'),
                isActive: false,
                onTap: ref.read(strokeSelectionProvider.notifier).close,
              ),
            ],
          ),
        ),
        MiniSlider(
          label: tr('localStrokeSize'),
          value: strokeSizeToSlider(size),
          min: 0,
          max: 1,
          neutral: 0.5,
          formatter: (_) => '$size%',
          onChanged: (t) => edit((s) => s.copyWith(radius: selected.radius * (strokeSizeFromSlider(t) / 100))),
        ),
        MiniSlider(
          label: tr('localBrushHardness'),
          value: now.hardness.clamp(0.0, 1.0),
          min: 0,
          max: 1,
          formatter: percent,
          onChanged: (v) => edit((s) => s.copyWith(hardness: (v * 100).round() / 100)),
        ),
        MiniSlider(
          label: tr('localBrushFlow'),
          value: now.flow.clamp(0.05, 1.0),
          min: 0.05,
          max: 1.0,
          formatter: percent,
          onChanged: (v) => edit((s) => s.copyWith(opacity: (v * 100).round() / 100)),
        ),
      ],
    );
  }
}
