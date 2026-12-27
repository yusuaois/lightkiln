import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/theme/app_colors.dart';
import '../../../../core/theme/app_typography.dart';
import '../../../../state/providers.dart';
import 'local_section.dart';

/// Pressure options (`pressureOptionsProvider`), stored per device and shared by local brushes and
/// retouch tools: pressure for size and for flow, each with sensitivity and minimum while it is on.
///
/// Shown once this device has had a stylus event (`penSeenProvider`). Read at pointer down, so a
/// change applies to new strokes only.
class PressureControls extends ConsumerWidget {
  /// Whether the tool uses pressure for flow. Heal and spot heal do not.
  final bool flow;
  const PressureControls({super.key, this.flow = true});

  static String _percent(double v) => (v * 100).round().toString();

  static String _signed(double v) {
    final s = (v * 100).round();
    return s > 0 ? '+$s' : '$s';
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!ref.watch(penSeenProvider)) return const SizedBox.shrink();
    final o = ref.watch(pressureOptionsProvider);
    final n = ref.read(pressureOptionsProvider.notifier);
    final flowOn = flow && o.flow;
    Widget toggle(String key, bool value, ValueChanged<bool> onChanged) => Padding(
      padding: const EdgeInsets.fromLTRB(16, 2, 16, 0),
      child: Row(
        children: [
          Expanded(child: Text(tr(key), style: AppTypography.label.copyWith(color: AppColors.text2))),
          Switch(
            key: ValueKey(key),
            value: value,
            onChanged: onChanged,
            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
        ],
      ),
    );
    return Column(
      key: const ValueKey('pressureControls'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        toggle('pressureSize', o.size, n.setSize),
        if (flow) toggle('pressureFlow', o.flow, n.setFlow),
        if (o.size || flowOn)
          MiniSlider(
            key: const ValueKey('pressureSensitivity'),
            label: tr('pressureSensitivity'),
            value: pressureGammaToSlider(o.gamma),
            min: -1,
            max: 1,
            formatter: _signed,
            onChanged: (s) => n.setGamma(pressureGammaFromSlider(s)),
          ),
        if (o.size)
          MiniSlider(
            key: const ValueKey('pressureMinSize'),
            label: tr('pressureMinSize'),
            value: o.minSize,
            min: kPressureMinSizeFloor,
            max: 1,
            formatter: _percent,
            onChanged: n.setMinSize,
          ),
        if (flowOn)
          MiniSlider(
            key: const ValueKey('pressureMinFlow'),
            label: tr('pressureMinFlow'),
            value: o.minFlow,
            min: kPressureMinFlowFloor,
            max: 1,
            formatter: _percent,
            onChanged: n.setMinFlow,
          ),
      ],
    );
  }
}
