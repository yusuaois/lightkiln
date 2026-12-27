import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Whether the histogram is collapsed in landscape.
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
