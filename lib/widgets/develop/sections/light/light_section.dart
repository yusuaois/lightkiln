import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/models/adjustment_params.dart';
import '../../../../state/providers.dart';
import '../shared.dart';
import 'curve_section.dart';

/// 曲线展示模式
enum CurveMode {
  /// 横屏：曲线 inline 嵌入，替换滑块区域
  inline,

  /// 竖屏：曲线以浮层 overlay 展示
  overlay,
}

class LightSection extends ConsumerStatefulWidget {
  final AdjustmentParams params;
  final ValueChanged<AdjustmentParams> onChanged;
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

  /// 打开曲线之前直方图是不是收着；没有打开曲线时为 null
  bool? _collapsedBefore;

  void _enterCurve() {
    if (widget.curveMode == CurveMode.inline) {
      // 横屏：inline 嵌入曲线面板，开着的时候收起柱状图
      setState(() => _collapsedBefore = ref.read(histogramCollapsedProvider));
      _histogram.set(true);
    } else {
      // 竖屏：打开浮层 overlay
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
    // 曲线开着就换到了别的页面。卸载途中不能改 provider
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
          onChanged: (v) => widget.onChanged(p.copyWith(exposure: v)),
          suffix: ' EV',
          fractionDigits: 2,
        ),
        DevelopSliderTile(
          label: tr("contrast"),
          value: p.contrast,
          min: -100,
          max: 100,
          onChanged: (v) => widget.onChanged(p.copyWith(contrast: v)),
        ),
        DevelopSliderTile(
          label: tr("highlight"),
          value: p.highlights,
          min: -100,
          max: 100,
          onChanged: (v) => widget.onChanged(p.copyWith(highlights: v)),
        ),
        DevelopSliderTile(
          label: tr("shadow"),
          value: p.shadows,
          min: -100,
          max: 100,
          onChanged: (v) => widget.onChanged(p.copyWith(shadows: v)),
        ),
        DevelopSliderTile(
          label: tr("white"),
          value: p.whites,
          min: -100,
          max: 100,
          onChanged: (v) => widget.onChanged(p.copyWith(whites: v)),
        ),
        DevelopSliderTile(
          label: tr("black"),
          value: p.blacks,
          min: -100,
          max: 100,
          onChanged: (v) => widget.onChanged(p.copyWith(blacks: v)),
        ),
      ],
    );
  }
}
