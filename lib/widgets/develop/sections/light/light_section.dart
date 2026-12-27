import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/models/adjustment_params.dart';
import '../../../../state/providers.dart';
import '../shared.dart';
import 'curve_section.dart';

/// How the curve editor is shown.
enum CurveMode {
  /// Landscape: replaces the sliders in the panel.
  inline,

  /// Portrait: over the preview.
  overlay,
}

class LightSection extends ConsumerStatefulWidget {
  final AdjustmentParams params;
  final ValueChanged<ParamsEdit> onChanged;
  final CurveMode curveMode;

  const LightSection({
    super.key,
    required this.params,
    required this.onChanged,
    required this.curveMode,
  });

  @override
  ConsumerState<LightSection> createState() => _LightSectionState();
}

class _LightSectionState extends ConsumerState<LightSection> {
  late final _histogram = ref.read(histogramCollapsedProvider.notifier);

  /// Whether the histogram was collapsed before the curve was opened, null while it is closed.
  bool? _collapsedBefore;

  void _enterCurve() {
    if (widget.curveMode == CurveMode.inline) {
      // Landscape: show the curve in the panel and collapse the histogram meanwhile.
      setState(() => _collapsedBefore = ref.read(histogramCollapsedProvider));
      _histogram.set(true);
    } else {
      // Portrait: open the overlay.
      ref
          .read(activeOverlayProvider.notifier)
          .open(const CurveActiveOverlay(channel: 0));
    }
  }

  void _exitCurve() {
    _histogram.set(_collapsedBefore!);
    setState(() => _collapsedBefore = null);
  }

  @override
  void dispose() {
    // The page changed while the curve was open. Providers must not change during unmounting.
    if (_collapsedBefore case final before?) Future(() => _histogram.set(before));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.params;

    if (_collapsedBefore != null) {
      return CurveSection(onDone: _exitCurve);
    }

    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SectionLabel(
            title: SectionTags.light,
            trailing: SectionAction(icon: Icons.show_chart, tooltip: tr('curve'), onPressed: _enterCurve),
          ),
          _buildSliders(p),
        ],
      ),
    );
  }

  Widget _buildSliders(AdjustmentParams p) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DevelopSliderTile(
          label: tr("exposure"),
          value: p.exposure,
          min: -5,
          max: 5,
          onChanged: (v) => widget.onChanged((p) => p.copyWith(exposure: v)),
          suffix: ' EV',
          fractionDigits: 2,
        ),
        DevelopSliderTile(
          label: tr("contrast"),
          value: p.contrast,
          min: -100,
          max: 100,
          onChanged: (v) => widget.onChanged((p) => p.copyWith(contrast: v)),
        ),
        DevelopSliderTile(
          label: tr("highlight"),
          value: p.highlights,
          min: -100,
          max: 100,
          onChanged: (v) => widget.onChanged((p) => p.copyWith(highlights: v)),
        ),
        DevelopSliderTile(
          label: tr("shadow"),
          value: p.shadows,
          min: -100,
          max: 100,
          onChanged: (v) => widget.onChanged((p) => p.copyWith(shadows: v)),
        ),
        DevelopSliderTile(
          label: tr("white"),
          value: p.whites,
          min: -100,
          max: 100,
          onChanged: (v) => widget.onChanged((p) => p.copyWith(whites: v)),
        ),
        DevelopSliderTile(
          label: tr("black"),
          value: p.blacks,
          min: -100,
          max: 100,
          onChanged: (v) => widget.onChanged((p) => p.copyWith(blacks: v)),
        ),
      ],
    );
  }
}
