import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/theme/app_colors.dart';
import '../../../../core/theme/app_typography.dart';
import '../../../../state/providers.dart';
import 'local_section.dart';

/// 压感的选项（`pressureOptionsProvider`：这台设备的设置，局部调整的画笔和修饰工具共用一套）：压力控制大小、
/// 压力控制流量，开着哪一项才显示灵敏度和它的最小值。这台设备收到过笔的事件之后才显示（`penSeenProvider`）。
/// 选项在落笔时读：改了之后新画的一笔用新的，已经画的不变
class PressureControls extends ConsumerWidget {
  /// 这种工具用不用「压力控制流量」（修复、污点修复不用）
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
          Expanded(child: Text(tr(key), style: AppTypography.labelMedium)),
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
        if (defaultTargetPlatform == TargetPlatform.windows)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
            child: Text(
              tr('pressureWindowsUnverified'),
              key: const ValueKey('pressureWindowsUnverified'),
              style: AppTypography.labelSmall.copyWith(color: AppColors.semanticWarning),
            ),
          ),
      ],
    );
  }
}
