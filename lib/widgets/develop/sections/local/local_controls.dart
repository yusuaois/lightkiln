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

/// Translation key for the name of a component type.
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

/// Mask of the selected local adjustment: amount, invert, list of components (add, subtract,
/// intersect, on/off, delete), adding components, and the settings of the selected one.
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

    // The selected component, or by default the last brush, which gets the next stroke. Without a
    // brush, the first one: the shape the adjustment was created with.
    MaskComponent? current = selectedComp == null
        ? null
        : local.componentById(selectedComp);
    current ??= local.components.whereType<BrushComponent>().lastOrNull ?? local.components.firstOrNull;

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
        SwitchTile.tile(
          label: tr('invert'),
          value: local.invert,
          onChanged: readOnly ? null : (v) => apply((l) => l.copyWith(invert: v)),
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
    // The first component adds; later gradients and ranges intersect, to narrow the mask.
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
    // A color range without colors selects nothing: start sampling at once.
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
                // A dropdown does not inherit the font around it.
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

/// Settings of the selected component: brush (mode, size, hardness, flow, Auto Mask, smart select,
/// subject), radial (feather, invert), luminance range (preset curves), color range (colors,
/// range), raster (clear).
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
            SwitchTile.tile(
              label: tr('invert'),
              value: c.inverted,
              onChanged: (v) => edit(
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
        // Changes only the dragged value and makes the curve a custom one. The others come from the
        // document as it is now.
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
                // Removes the clicked one. The others keep their order.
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

/// Hint of a component with the "Sample" button. While sampling, the button is lit and the hint
/// becomes [samplingHint].
class _SampleRow extends ConsumerWidget {
  final NodeId local, component;
  final String hint, samplingHint;

  /// Whether it can still be sampled. If not, only the hint is shown.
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

/// Colors of a color range as swatches, with ✕ to remove each.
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

/// Settings of a brush component. In the modes "Smart select" and "Subject" a click on the photo
/// creates a raster component, replacing the one from the same producer.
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
                label: SegmentLabel(tr('brush')),
                icon: const Icon(Icons.brush_outlined, size: 14),
              ),
              ButtonSegment(
                value: BrushMode.wand,
                label: SegmentLabel(tr('localBrushIntellgentArea')),
                icon: const Icon(Icons.auto_fix_normal_outlined, size: 14),
              ),
              ButtonSegment(
                value: BrushMode.subject,
                label: SegmentLabel(tr('localBrushSubject')),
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
      SwitchTile.tile(
        label: tr('localBrushInverse'),
        value: brush.wandInvert,
        onChanged: (v) => ref.read(brushSettingsProvider.notifier).setWandInvert(v),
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
            ButtonSegment(value: false, label: SegmentLabel(tr('localBrushSubjectExcludeAdd')), icon: const Icon(Icons.add, size: 14)),
            ButtonSegment(value: true, label: SegmentLabel(tr('localBrushSubjectExcludeSubtract')), icon: const Icon(Icons.remove, size: 14)),
          ],
          selected: {brush.samNegative},
          showSelectedIcon: false,
          style: const ButtonStyle(visualDensity: VisualDensity.compact),
          onSelectionChanged: (s) => ref.read(brushSettingsProvider.notifier).setSamNegative(s.first),
        ),
      ),
      SwitchTile.tile(
        label: tr('localBrushInverse'),
        value: brush.wandInvert,
        onChanged: (v) => ref.read(brushSettingsProvider.notifier).setWandInvert(v),
      ),
    ],
  );
}

/// Number of strokes of a brush, with buttons to clear a raster selection or the strokes. The only
/// part of the panel that rebuilds with every stroke.
class _StrokeCount extends ConsumerWidget {
  final NodeId local, component;

  /// Whether there is a smart select or subject result to clear.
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

/// Brush settings shared by the local brush and the dodge, burn and sponge presets: paint or erase,
/// size, hardness, flow, and optionally Auto Mask.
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
                      ButtonSegment(value: false, label: SegmentLabel(tr('localBrushModePaint')), icon: const Icon(Icons.add, size: 14)),
                      ButtonSegment(value: true, label: SegmentLabel(tr('localBrushModeErase')), icon: const Icon(Icons.remove, size: 14)),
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
        // Size: the slider has a position in 0–1 mapped logarithmically to the radius. The label
        // shows the radius itself.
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
        if (showAutoMask) const _AutoMaskControls(),
      ],
    );
  }
}

/// Switch and tolerance of Auto Mask.
///
/// Changes the brush component that gets the next stroke when it has strokes
/// ([LocalAdjustmentActions.autoMaskTarget]), otherwise the settings of the brush, which are stored
/// in the component by the first stroke. The brush always remembers the last values.
class _AutoMaskControls extends ConsumerWidget {
  const _AutoMaskControls();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final brush = ref.watch(brushSettingsProvider.select((b) => (on: b.autoMask, tolerance: b.tolerance)));
    final local = ref.watch(selectedLocalIdProvider), component = ref.watch(selectedComponentIdProvider);
    final target = ref.watch(
      documentProvider.select((s) {
        final l = local == null ? null : s.doc?.localById(local);
        final t = l == null ? null : LocalAdjustmentActions.autoMaskTarget(l, component);
        return t == null ? null : (id: t.id, refine: t.refine);
      }),
    );
    final on = target == null ? brush.on : target.refine != null;
    final tolerance = target?.refine?.tolerance ?? brush.tolerance;
    void set({required bool on, required double tolerance}) {
      ref.read(brushSettingsProvider.notifier)
        ..setAutoMask(on)
        ..setTolerance(tolerance);
      if (target == null) return;
      LocalAdjustmentActions(ref).setAutoMask(local!, target.id, on ? EdgeRefine(tolerance: tolerance) : null);
    }

    return Column(
      children: [
        SwitchTile.tile(
          label: tr('localBrushAutoMask'),
          value: on,
          onChanged: (v) => set(on: v, tolerance: tolerance),
        ),
        if (on)
          MiniSlider(
            // Another component gets another slider: a running drag commits to the old one and does
            // not go on with the new one.
            key: ValueKey(target?.id),
            label: tr('localBrushAutoMaskTolerance'),
            value: tolerance,
            min: 0.02,
            max: 0.6,
            formatter: (v) => (v * 100).round().toString(),
            onChanged: (v) => set(on: true, tolerance: (v * 100).round() / 100),
          ),
      ],
    );
  }
}

/// Parameters of a local adjustment (`localParamDefs`). Only for the parameter effect.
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

/// Switch for the mask hint, with its shortcut (O by default, configurable).
class MaskOverlayToggle extends ConsumerWidget {
  const MaskOverlayToggle({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final visible = ref.watch(maskOverlayVisibleProvider);
    final key = ref.watch(
      keybindingServiceProvider.select((k) => k.keyFor(AppAction.toggleMaskOverlay)),
    );
    final label = key == null ? tr('localShowMask') : tr('withShortcut', args: [tr('localShowMask'), keyDisplayName(key)]);
    return SwitchTile.tile(
      label: label,
      value: visible,
      onChanged: (v) => ref.read(maskOverlayVisibleProvider.notifier).set(v),
    );
  }
}

/// Ends and feather as shown in the panel, within 0–1 and in order. Display only: written back only
/// by dragging.
({double lo, double hi, double feather}) shownLumRange(LumCurve curve) {
  double unit(double v) => v.isNaN ? 0.0 : v.clamp(0.0, 1.0);
  final r = curve.range;
  final lo = unit(r.lo);
  return (lo: lo, hi: math.max(lo, unit(r.hi)), feather: unit(r.feather));
}

/// Store values rounded to 0.01, as shown.
double _hundredth(double v) => (v * 100).round() / 100;

/// The three presets of a luminance range.
Widget _lumPresetButtons(
  WidgetRef ref,
  LocalAdjustment local,
  LuminanceRangeComponent c,
  LumPreset? preset,
) => SegmentedButton<LumPreset>(
  segments: [
    ButtonSegment(value: LumPreset.shadows, label: SegmentLabel(tr('dodgeBurnShadows'))),
    ButtonSegment(value: LumPreset.midtones, label: SegmentLabel(tr('dodgeBurnMidtones'))),
    ButtonSegment(value: LumPreset.highlights, label: SegmentLabel(tr('dodgeBurnHighlights'))),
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
