import 'dart:math' as math;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/color/color_distance.dart';
import '../../../../core/document/document.dart';
import '../../../../core/keybindings/app_action.dart';
import '../../../../core/geometry/vec.dart';
import '../../../../core/registry/registry.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../core/theme/app_typography.dart';
import '../../../../services/local/sam_session.dart';
import '../../../../state/providers.dart';
import '../../../../utils/signed_text.dart';
import '../shared.dart';
import 'local_section.dart';
import 'pressure_controls.dart';
import 'stroke_edit_controls.dart';

/// 组件类型的名字（翻译键）
String componentTitleKey(MaskComponent c) => switch (c) {
  BrushComponent() => 'brush',
  LinearGradientComponent() => 'linear',
  RadialGradientComponent() => 'radial',
  RasterComponent(:final provenance) => switch (provenance?.producer) {
    'sam' => 'localBrushSubject',
    'smartRegion' => 'localBrushIntellgentArea',
    _ => 'localComponentRaster',
  },
  LuminanceRangeComponent() => 'localComponentLumRange',
  ColorRangeComponent() => 'localComponentColorRange',
  UnknownComponent(:final missingAsset) =>
    missingAsset ? 'localComponentMissingAsset' : 'localUnknownItem',
};

IconData componentIcon(MaskComponent c) => switch (c) {
  BrushComponent() => Icons.brush,
  LinearGradientComponent() => Icons.gradient,
  RadialGradientComponent() => Icons.brightness_5,
  RasterComponent() => Icons.center_focus_strong,
  LuminanceRangeComponent() => Icons.contrast,
  ColorRangeComponent() => Icons.palette_outlined,
  UnknownComponent() => Icons.help_outline,
};

/// 选中局部调整的蒙版：数量、反相、组件列表（加 / 减 / 交、开关、删除）、添加组件，
/// 以及选中组件自己的设置（§3.2.6 5b 改动表「局部调整面板显示组件列表」）
class LocalMaskControls extends ConsumerWidget {
  final LocalAdjustment local;
  final bool readOnly;
  const LocalMaskControls({super.key, required this.local, this.readOnly = false});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final actions = LocalAdjustmentActions(ref);
    final selectedComp = ref.watch(selectedComponentIdProvider);
    void update(LocalAdjustment Function(LocalAdjustment l) f) =>
        actions.updateLocal(local.id, f);
    void apply(LocalAdjustment Function(LocalAdjustment l) f) => ref
        .read(documentProvider.notifier)
        .apply((d) => d.updateLocal(local.id, f), labelKeys: const ['local']);

    // 选中的组件；没有选中时：有画笔组件就是最后一个画笔组件（画笔落到那里）
    MaskComponent? current = selectedComp == null
        ? null
        : local.componentById(selectedComp);
    current ??= local.components.whereType<BrushComponent>().lastOrNull;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        MiniSlider(
          label: tr('localAmount'),
          value: local.amount,
          min: 0,
          max: 1,
          formatter: (v) => (v * 100).round().toString(),
          onChanged: readOnly ? null : (v) => update((l) => l.copyWith(amount: v)),
        ),
        _switchRow(
          context,
          tr('invert'),
          local.invert,
          readOnly ? null : (v) => apply((l) => l.copyWith(invert: v)),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 8, 2),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  tr('localComponents'),
                  style: AppTypography.caption.copyWith(
                    color: AppColors.text3,
                  ),
                ),
              ),
              if (!readOnly) _AddComponentMenu(local: local),
            ],
          ),
        ),
        for (final c in local.components)
          _ComponentRow(
            local: local,
            component: c,
            isCurrent: identical(c, current),
            readOnly: readOnly,
          ),
        if (current != null && !readOnly)
          _ComponentControls(local: local, component: current),
      ],
    );
  }
}

Widget _switchRow(BuildContext context, String label, bool value, ValueChanged<bool>? onChanged) =>
    Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        children: [
          SizedBox(
            width: textCellWidth(context, 64),
            child: Text(label, style: AppTypography.label.copyWith(color: AppColors.text2)),
          ),
          Switch(
            value: value,
            onChanged: onChanged,
            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
        ],
      ),
    );

class _AddComponentMenu extends ConsumerWidget {
  final LocalAdjustment local;
  const _AddComponentMenu({required this.local});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return PopupMenuButton<String>(
      tooltip: tr('localAddComponent'),
      icon: const Icon(Icons.add, size: 16),
      onSelected: (v) => _add(ref, v),
      itemBuilder: (_) => [
        PopupMenuItem(value: 'brush', child: Text(tr('brush'))),
        PopupMenuItem(value: 'linear', child: Text(tr('linear'))),
        PopupMenuItem(value: 'radial', child: Text(tr('radial'))),
        PopupMenuItem(value: 'lumRange', child: Text(tr('localComponentLumRange'))),
        PopupMenuItem(value: 'colorRange', child: Text(tr('localComponentColorRange'))),
      ],
    );
  }

  void _add(WidgetRef ref, String type) {
    final doc = ref.read(documentProvider).doc;
    if (doc == null) return;
    final chain = doc.chain;
    final out = chain.outputSize;
    Vec2 toC(double x, double y) =>
        chain.toCanonical(Vec2(x * out.width, y * out.height)) ??
        Vec2(x * doc.source.width, y * doc.source.height);
    final id = NodeId.generate(NodeId.component);
    // 新组件默认「减去」以外的组合方式：第一个是加，之后渐变和范围默认交（在已有蒙版里收窄）
    final first = doc.localById(local.id)?.components.isEmpty ?? true;
    final MaskComponent c = switch (type) {
      'linear' => LinearGradientComponent(
        id: id,
        op: first ? MaskOp.add : MaskOp.intersect,
        start: toC(0.5, 0),
        end: toC(0.5, 0.5),
      ),
      'radial' => () {
        final center = toC(0.5, 0.5);
        final s = chain.similarityAt(center)?.scale ?? 1.0;
        final r = 0.25 * (out.width < out.height ? out.width : out.height) / s;
        return RadialGradientComponent(
          id: id,
          op: first ? MaskOp.add : MaskOp.intersect,
          center: center,
          rx: r,
          ry: r,
        );
      }(),
      'lumRange' => LuminanceRangeComponent(
        id: id,
        op: first ? MaskOp.add : MaskOp.intersect,
        curve: const LumPresetCurve(LumPreset.midtones),
      ),
      'colorRange' => ColorRangeComponent(id: id, op: first ? MaskOp.add : MaskOp.intersect),
      _ => BrushComponent(id: id),
    };
    ref.read(documentProvider.notifier).apply(
      (d) => d.updateLocal(local.id, (l) => l.addComponent(c)),
      labelKeys: const ['local'],
    );
    ref.read(selectedComponentIdProvider.notifier).set(id);
    // 还没有颜色的颜色范围什么都不选：加上就开着取样
    if (c is ColorRangeComponent && ref.read(documentProvider).doc?.localById(local.id)?.componentById(id) != null) {
      ref.read(componentSampleProvider.notifier).toggle(local.id, id);
    }
  }
}

class _ComponentRow extends ConsumerWidget {
  final LocalAdjustment local;
  final MaskComponent component;
  final bool isCurrent;
  final bool readOnly;
  const _ComponentRow({
    required this.local,
    required this.component,
    required this.isCurrent,
    required this.readOnly,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = component;
    final unknown = c is UnknownComponent;
    final color = isCurrent ? AppColors.text : AppColors.text2;
    final primary = Theme.of(context).colorScheme.primary;
    void apply(MaskComponent Function(MaskComponent c) f) => ref
        .read(documentProvider.notifier)
        .apply(
          (d) => d.updateLocal(local.id, (l) => l.updateComponent(c.id, f)),
          labelKeys: const ['local'],
        );
    return InkWell(
      onTap: unknown
          ? null
          : () => ref.read(selectedComponentIdProvider.notifier).set(c.id),
      child: Container(
        padding: const EdgeInsets.fromLTRB(22, 0, 8, 0),
        decoration: BoxDecoration(
          color: isCurrent ? AppColors.hairline : null,
          border: Border(left: BorderSide(color: isCurrent ? primary : Colors.transparent, width: 2)),
        ),
        child: Row(
          children: [
            Icon(componentIcon(c), size: 13, color: color),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                tr(componentTitleKey(c)),
                style: AppTypography.caption.copyWith(color: color),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (!unknown)
              DropdownButton<MaskOp>(
                value: c.op,
                isDense: true,
                underline: const SizedBox.shrink(),
                // 下拉框不接着用外面的字体，要自己带上
                style: DefaultTextStyle.of(context).style.merge(AppTypography.caption),
                onChanged: readOnly
                    ? null
                    : (op) {
                        if (op != null) apply((x) => x.withHeader(op: op));
                      },
                items: [
                  for (final op in MaskOp.values)
                    DropdownMenuItem(value: op, child: Text(tr(_opKey(op)))),
                ],
              ),
            if (!unknown && !readOnly)
              IconButton(
                icon: Icon(
                  c.enabled ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                  size: 14,
                  color: AppColors.text3,
                ),
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                padding: EdgeInsets.zero,
                onPressed: () => apply((x) => x.withHeader(enabled: !x.enabled)),
              ),
            if (!readOnly)
              IconButton(
                icon: const Icon(Icons.close, size: 14, color: AppColors.text3),
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                padding: EdgeInsets.zero,
                onPressed: () {
                  ref.read(documentProvider.notifier).apply(
                    (d) => d.updateLocal(local.id, (l) => l.removeComponent(c.id)),
                    labelKeys: const ['local'],
                  );
                  if (c is RasterComponent) SamSession.instance.resetPoints();
                },
              ),
          ],
        ),
      ),
    );
  }

  static String _opKey(MaskOp op) => switch (op) {
    MaskOp.add => 'localOpAdd',
    MaskOp.subtract => 'localOpSubtract',
    MaskOp.intersect => 'localOpIntersect',
  };
}

/// 选中组件的设置：画笔（模式 / 大小 / 硬度 / 流量 / 自动蒙版、智能选区、主体）、径向（羽化 / 反相）、
/// 明亮度范围（预设曲线）、颜色范围（取的颜色、范围）、栅格（清除）
class _ComponentControls extends ConsumerWidget {
  final LocalAdjustment local;
  final MaskComponent component;
  const _ComponentControls({required this.local, required this.component});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = component;
    void edit(MaskComponent Function(MaskComponent c) f) => ref
        .read(documentProvider.notifier)
        .edit(
          (d) => d.updateLocal(local.id, (l) => l.updateComponent(c.id, f)),
          labelKeys: const ['local'],
        );
    switch (c) {
      case BrushComponent():
        return BrushControls(local: local, component: c);
      case RadialGradientComponent():
        return Column(
          children: [
            MiniSlider(
              label: tr('feather'),
              value: c.feather,
              min: 0,
              max: 1,
              formatter: (v) => (v * 100).round().toString(),
              onChanged: (v) => edit(
                (x) => (x as RadialGradientComponent).copyWith(feather: v),
              ),
            ),
            _switchRow(
              context,
              tr('invert'),
              c.inverted,
              (v) => edit(
                (x) => (x as RadialGradientComponent).copyWith(inverted: v),
              ),
            ),
          ],
        );
      case LuminanceRangeComponent():
        final preset = switch (c.curve) {
          LumPresetCurve(:final preset) => preset,
          LumCustomCurve() => null,
        };
        final shown = shownLumRange(c.curve);
        // 拖哪一个数就换哪一个，曲线变成自己定的；别的两个照当下文档里的
        void setCurve({double? lo, double? hi, double? feather}) => edit((x) {
          final now = shownLumRange((x as LuminanceRangeComponent).curve);
          return x.copyWith(
            curve: LumCustomCurve(lo: lo ?? now.lo, hi: hi ?? now.hi, feather: feather ?? now.feather),
          );
        });
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: _SampleRow(
                      local: local.id,
                      component: c.id,
                      hint: tr('localComponentLumRangeHint'),
                      samplingHint: tr('localSampleLumHint'),
                    ),
                  ),
                  _lumPresetButtons(ref, local, c, preset),
                ],
              ),
            ),
            MiniRangeSlider(
              label: tr('localRange'),
              lo: shown.lo,
              hi: shown.hi,
              feather: shown.feather,
              onChanged: (lo, hi) {
                final a = _hundredth(lo), b = _hundredth(hi);
                if (a != shown.lo || b != shown.hi) setCurve(lo: a, hi: b);
              },
            ),
            MiniSlider(
              label: tr('feather'),
              value: shown.feather,
              min: 0,
              max: 1,
              formatter: (v) => (v * 100).round().toString(),
              onChanged: (v) {
                final f = _hundredth(v);
                if (f != shown.feather) setCurve(feather: f);
              },
            ),
          ],
        );
      case ColorRangeComponent():
        final full = c.samples.length >= kColorRangeMaxSamples;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
              child: _SampleRow(
                local: local.id,
                component: c.id,
                hint: tr(
                  full
                      ? 'localColorRangeFull'
                      : (c.samples.isEmpty ? 'localColorRangeEmpty' : 'localComponentColorRangeHint'),
                ),
                samplingHint: tr('localSampleColorHint'),
                canSample: !full,
              ),
            ),
            if (c.samples.isNotEmpty) ...[
              _ColorSwatches(
                samples: c.samples,
                // 去掉的是点的那一个，别的次序不变
                onRemove: (i) => ref
                    .read(documentProvider.notifier)
                    .apply(
                      (d) => d.updateLocal(
                        local.id,
                        (l) => l.updateComponent(
                          c.id,
                          (x) => x is ColorRangeComponent && i < x.samples.length
                              ? x.copyWith(samples: [...x.samples]..removeAt(i))
                              : x,
                        ),
                      ),
                      labelKeys: const ['local'],
                    ),
              ),
              MiniSlider(
                label: tr('localRange'),
                value: c.range,
                min: 0,
                max: 1,
                formatter: (v) => (v * 100).round().toString(),
                onChanged: (v) {
                  final r = _hundredth(v);
                  if (r != c.range) edit((x) => x is ColorRangeComponent ? x.copyWith(range: r) : x);
                },
              ),
            ],
          ],
        );
      case LinearGradientComponent() || RasterComponent() || UnknownComponent():
        return const SizedBox.shrink();
    }
  }
}

/// 组件的说明和右边的「取样」按钮：开着时按钮亮着，说明换成 [samplingHint]。这一行自己听取样的开关
class _SampleRow extends ConsumerWidget {
  final NodeId local, component;
  final String hint, samplingHint;

  /// 现在还能不能取：不能时没有按钮，只有说明
  final bool canSample;
  const _SampleRow({
    required this.local,
    required this.component,
    required this.hint,
    required this.samplingHint,
    this.canSample = true,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final on = canSample && ref.watch(componentSampleProvider) == ComponentSampleTarget(local, component);
    return Row(
      children: [
        Expanded(
          child: Text(on ? samplingHint : hint, style: AppTypography.caption.copyWith(color: AppColors.text3)),
        ),
        if (canSample) ...[
          const SizedBox(width: 8),
          PillChip(
            icon: Icons.colorize_outlined,
            label: tr('localSample'),
            isActive: on,
            onTap: () => ref.read(componentSampleProvider.notifier).toggle(local, component),
          ),
        ],
      ],
    );
  }
}

/// 颜色范围取的颜色：一格一个色块，右边的 ✕ 去掉它
class _ColorSwatches extends StatelessWidget {
  final List<List<double>> samples;
  final void Function(int index) onRemove;
  const _ColorSwatches({required this.samples, required this.onRemove});

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 0, 8, 2),
    child: Wrap(
      spacing: 4,
      children: [
        for (final (i, s) in samples.indexed)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 22,
                height: 22,
                decoration: BoxDecoration(
                  color: Color.from(alpha: 1, red: s[0], green: s[1], blue: s[2]),
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: AppColors.hairline),
                ),
              ),
              IconButton(
                icon: const Icon(Icons.close, size: 14, color: AppColors.text3),
                tooltip: tr('localColorRemove'),
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                padding: EdgeInsets.zero,
                onPressed: () => onRemove(i),
              ),
            ],
          ),
      ],
    ),
  );
}

/// 画笔组件的设置；模式里的「智能选区」「主体」点画面生成栅格组件（替换同一来源的那个）
class BrushControls extends ConsumerWidget {
  final LocalAdjustment local;
  final BrushComponent component;
  const BrushControls({super.key, required this.local, required this.component});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final brush = ref.watch(brushSettingsProvider);
    final mode = brush.mode;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
          child: SegmentedButton<BrushMode>(
            segments: [
              ButtonSegment(
                value: BrushMode.paint,
                label: Text(tr('brush'), style: AppTypography.caption),
                icon: const Icon(Icons.brush_outlined, size: 14),
              ),
              ButtonSegment(
                value: BrushMode.wand,
                label: Text(tr('localBrushIntellgentArea'), style: AppTypography.caption),
                icon: const Icon(Icons.auto_fix_normal_outlined, size: 14),
              ),
              ButtonSegment(
                value: BrushMode.subject,
                label: Text(tr('localBrushSubject'), style: AppTypography.caption),
                icon: const Icon(Icons.center_focus_strong_outlined, size: 14),
              ),
            ],
            selected: {mode},
            showSelectedIcon: false,
            style: const ButtonStyle(visualDensity: VisualDensity.compact),
            onSelectionChanged: (s) {
              ref.read(brushSettingsProvider.notifier).setMode(s.first);
              if (s.first != BrushMode.subject) SamSession.instance.resetPoints();
            },
          ),
        ),
        if (mode == BrushMode.wand) _wandControls(context, ref, brush),
        if (mode == BrushMode.subject) _subjectControls(context, ref, brush),
        if (mode == BrushMode.paint) const StrokeAwareBrushSettings(showAutoMask: true),
        _StrokeCount(
          local: local.id,
          component: component.id,
          hasRaster: local.components.any((c) => c is RasterComponent),
        ),
      ],
    );
  }

  Widget _hint(IconData icon, String text) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 4, 16, 2),
    child: Row(
      children: [
        Icon(icon, size: 13, color: AppColors.text3),
        const SizedBox(width: 6),
        Expanded(
          child: Text(text, style: AppTypography.caption.copyWith(color: AppColors.text3)),
        ),
      ],
    ),
  );

  Widget _wandControls(BuildContext context, WidgetRef ref, BrushSettings brush) => Column(
    children: [
      _hint(
        brush.wandBusy ? Icons.hourglass_top : Icons.touch_app,
        brush.wandBusy ? tr('localBrushIntellgentAreaCalculating') : tr('localBrushIntellgentAreaHint'),
      ),
      MiniSlider(
        label: tr('localBrushAutoMaskTolerance'),
        value: brush.wandTolerance,
        min: 0.02,
        max: 0.4,
        formatter: (v) => (v * 100).round().toString(),
        onChanged: (v) => ref.read(brushSettingsProvider.notifier).setWandTolerance(v),
      ),
      _switchRow(
        context,
        tr('localBrushInverse'),
        brush.wandInvert,
        (v) => ref.read(brushSettingsProvider.notifier).setWandInvert(v),
      ),
    ],
  );

  Widget _subjectControls(BuildContext context, WidgetRef ref, BrushSettings brush) => Column(
    children: [
      _hint(
        brush.samBusy ? Icons.hourglass_top : Icons.touch_app,
        brush.samUnavailable
            ? tr('localBrushSubjectUnavailable')
            : brush.samBusy
            ? tr('localBrushSubjectDividing')
            : brush.samNegative
            ? tr('localBrushSubjectExcludeHint')
            : tr('localBrushSubjectHint'),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 2),
        child: SegmentedButton<bool>(
          segments: [
            ButtonSegment(value: false, label: Text(tr('localBrushSubjectExcludeAdd'), style: AppTypography.caption), icon: const Icon(Icons.add, size: 14)),
            ButtonSegment(value: true, label: Text(tr('localBrushSubjectExcludeSubtract'), style: AppTypography.caption), icon: const Icon(Icons.remove, size: 14)),
          ],
          selected: {brush.samNegative},
          showSelectedIcon: false,
          style: const ButtonStyle(visualDensity: VisualDensity.compact),
          onSelectionChanged: (s) => ref.read(brushSettingsProvider.notifier).setSamNegative(s.first),
        ),
      ),
      _switchRow(
        context,
        tr('localBrushInverse'),
        brush.wandInvert,
        (v) => ref.read(brushSettingsProvider.notifier).setWandInvert(v),
      ),
    ],
  );
}

/// 画笔组件有几笔、清除智能选区 / 笔画的按钮。面板里跟着每一笔变的只有它
class _StrokeCount extends ConsumerWidget {
  final NodeId local, component;

  /// 有智能选区、主体的结果可以清除
  final bool hasRaster;
  const _StrokeCount({required this.local, required this.component, required this.hasRaster});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final count = ref.watch(
      documentProvider.select(
        (s) => switch (s.doc?.localById(local)?.componentById(component)) {
          BrushComponent(:final strokes) => strokes.length,
          _ => 0,
        },
      ),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 2, 16, 4),
      child: Row(
        children: [
          Expanded(
            child: Text(
              tr('localBrushStroke', args: ['$count']),
              style: AppTypography.caption.copyWith(color: AppColors.text3),
            ),
          ),
          if (hasRaster)
            TextButton(
              onPressed: () {
                LocalAdjustmentActions(ref).clearRasters(local);
                SamSession.instance.resetPoints();
              },
              child: Text(tr('localBrushIntellgentAreaClear'), style: AppTypography.caption),
            ),
          if (count > 0)
            TextButton(
              onPressed: () => LocalAdjustmentActions(ref).clearBrushStrokes(local),
              child: Text(tr('localBrushStrokeClear'), style: AppTypography.caption),
            ),
        ],
      ),
    );
  }
}

/// 画笔的笔刷设置（局部画笔、减淡 / 加深 / 海绵预设共用）：涂抹 / 擦除、大小、硬度、流量，
/// 可选的自动蒙版（边缘感知：参数照常写进笔画，阶段 7 才渲染，开关旁注明）
class BrushStrokeSettings extends ConsumerWidget {
  final bool showAutoMask;
  final bool showErase;
  const BrushStrokeSettings({super.key, this.showAutoMask = false, this.showErase = true});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final brush = ref.watch(brushSettingsProvider);
    final n = ref.read(brushSettingsProvider.notifier);
    final hud = ref.read(brushHudProvider.notifier);
    return Column(
      children: [
        if (showErase)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 2),
            child: Row(
              children: [
                SizedBox(
                  width: textCellWidth(context, 64),
                  child: Text(tr('localBrushMode'), style: AppTypography.label.copyWith(color: AppColors.text2)),
                ),
                Expanded(
                  child: SegmentedButton<bool>(
                    segments: [
                      ButtonSegment(value: false, label: Text(tr('localBrushModePaint'), style: AppTypography.caption), icon: const Icon(Icons.add, size: 14)),
                      ButtonSegment(value: true, label: Text(tr('localBrushModeErase'), style: AppTypography.caption), icon: const Icon(Icons.remove, size: 14)),
                    ],
                    selected: {brush.erase},
                    showSelectedIcon: false,
                    style: const ButtonStyle(visualDensity: VisualDensity.compact),
                    onSelectionChanged: (s) => n.setErase(s.first),
                  ),
                ),
              ],
            ),
          ),
        // 大小：滑块走的是位置 0..1，对数映射到半径（小的一端分得细）；显示的是半径本身，不是位置换回来的数
        MiniSlider(
          label: tr('localBrushSize'),
          value: brushRadiusToSlider(brush.radius),
          min: 0,
          max: 1,
          formatter: (_) => formatBrushSize(brush.radius),
          onChanged: (t) {
            n.setRadius(brushRadiusFromSlider(t));
            hud.size();
          },
        ),
        MiniSlider(
          label: tr('localBrushHardness'),
          value: brush.hardness,
          min: 0,
          max: 1,
          formatter: (v) => (v * 100).round().toString(),
          onChanged: (v) {
            n.setHardness(v);
            hud.hardness();
          },
        ),
        MiniSlider(
          label: tr('localBrushFlow'),
          value: brush.flow,
          min: 0.05,
          max: 1.0,
          formatter: (v) => (v * 100).round().toString(),
          onChanged: n.setFlow,
        ),
        MiniSlider(
          label: tr('strokeSmoothing'),
          value: ref.watch(strokeSmoothingProvider),
          min: 0,
          max: 1,
          formatter: (v) => (v * 100).round().toString(),
          onChanged: ref.read(strokeSmoothingProvider.notifier).set,
        ),
        const PressureControls(),
        if (showAutoMask) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 2),
            child: Row(
              children: [
                SizedBox(
                  width: textCellWidth(context, 64),
                  child: Text(tr('localBrushAutoMask'), style: AppTypography.label.copyWith(color: AppColors.text2)),
                ),
                Switch(
                  value: brush.autoMask,
                  onChanged: n.setAutoMask,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    tr('localBrushAutoMaskPending'),
                    style: AppTypography.caption.copyWith(color: AppColors.text2),
                    maxLines: 2,
                  ),
                ),
              ],
            ),
          ),
          if (brush.autoMask) ...[
            MiniSlider(
              label: tr('localBrushAutoMaskTolerance'),
              value: brush.tolerance,
              min: 0.02,
              max: 0.6,
              formatter: (v) => (v * 100).round().toString(),
              onChanged: n.setTolerance,
            ),
            MiniSlider(
              label: tr('localBrushAutoMaskEdgeStrength'),
              value: brush.edgeStrength,
              min: 0.0,
              max: 1.0,
              formatter: (v) => (v * 100).round().toString(),
              onChanged: n.setEdgeStrength,
            ),
          ],
        ],
      ],
    );
  }
}

/// 局部参数（§3.1.5 ①，`localParamDefs`）。只对参数效果
class LocalParamsControls extends ConsumerWidget {
  final LocalAdjustment local;
  final bool readOnly;
  const LocalParamsControls({super.key, required this.local, this.readOnly = false});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final values = local.paramValues;
    if (values == null) return const SizedBox.shrink();
    final actions = LocalAdjustmentActions(ref);
    return Column(
      children: [
        for (final d in localParamDefs)
          MiniSlider(
            label: tr(d.labelKey),
            value: d.onSlider(values.valueOf(d.key, neutral: d.neutral)),
            min: d.min,
            max: d.max,
            neutral: d.neutral,
            formatter: d.key == 'exposure'
                ? (v) => signedText(v, 2, plus: true)
                : d.key == 'temperatureShift'
                ? (v) => signedText(v, 0, plus: true)
                : null,
            onChanged: readOnly
                ? null
                : (v) => actions.updateLocal(
                    local.id,
                    (l) => l.withParam(
                      d.key,
                      d.onSlider(d.key == 'temperatureShift' ? v.roundToDouble() : v),
                      neutral: d.neutral,
                    ),
                  ),
          ),
      ],
    );
  }
}

/// 蒙版提示（红色）的显隐开关，带快捷键提示（默认 O，可在快捷键设置里改）
class MaskOverlayToggle extends ConsumerWidget {
  const MaskOverlayToggle({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final visible = ref.watch(maskOverlayVisibleProvider);
    final key = ref.watch(
      keybindingServiceProvider.select((k) => k.keyFor(AppAction.toggleMaskOverlay)),
    );
    final label = key == null ? tr('localShowMask') : '${tr('localShowMask')}（${keyDisplayName(key)}）';
    return SwitchTile.tile(
      label: label,
      value: visible,
      onChanged: (v) => ref.read(maskOverlayVisibleProvider.notifier).set(v),
    );
  }
}

/// 面板上显示的两端和羽化：收进 0–1，两端不颠倒。只是显示，不拖就不写回文档
({double lo, double hi, double feather}) shownLumRange(LumCurve curve) {
  double unit(double v) => v.isNaN ? 0.0 : v.clamp(0.0, 1.0);
  final r = curve.range;
  final lo = unit(r.lo);
  return (lo: lo, hi: math.max(lo, unit(r.hi)), feather: unit(r.feather));
}

/// 写进文档的数取整到 0.01：显示的就是存的
double _hundredth(double v) => (v * 100).round() / 100;

/// 明亮度范围组件的三档预设
Widget _lumPresetButtons(
  WidgetRef ref,
  LocalAdjustment local,
  LuminanceRangeComponent c,
  LumPreset? preset,
) => SegmentedButton<LumPreset>(
  segments: [
    ButtonSegment(value: LumPreset.shadows, label: Text(tr('dodgeBurnShadows'), style: AppTypography.caption)),
    ButtonSegment(value: LumPreset.midtones, label: Text(tr('dodgeBurnMidtones'), style: AppTypography.caption)),
    ButtonSegment(value: LumPreset.highlights, label: Text(tr('dodgeBurnHighlights'), style: AppTypography.caption)),
  ],
  selected: {?preset},
  emptySelectionAllowed: true,
  showSelectedIcon: false,
  style: const ButtonStyle(visualDensity: VisualDensity.compact),
  onSelectionChanged: (s) {
    if (s.isEmpty) return;
    ref.read(documentProvider.notifier).apply(
      (d) => d.updateLocal(
        local.id,
        (l) => l.updateComponent(
          c.id,
          (x) => (x as LuminanceRangeComponent).copyWith(curve: LumPresetCurve(s.first)),
        ),
      ),
      labelKeys: const ['local'],
    );
  },
);
