import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 横屏柱状图是不是收着
class HistogramCollapseNotifier extends Notifier<bool> {
  @override
  bool build() => false;

  void toggle() => state = !state;
  void set(bool collapsed) => state = collapsed;
}

final histogramCollapsedProvider =
    NotifierProvider<HistogramCollapseNotifier, bool>(
      HistogramCollapseNotifier.new,
    );
