import 'package:flutter_riverpod/flutter_riverpod.dart';

/// How the original is compared.
enum CompareViewMode { off, hold, split }

class CompareModeNotifier extends Notifier<CompareViewMode> {
  CompareViewMode _preHoldMode = CompareViewMode.off;

  @override
  CompareViewMode build() {
    return CompareViewMode.off;
  }

  void turnOff() {
    state = CompareViewMode.off;
  }

  /// Turns the split view on or off.
  void toggleSplit() {
    if (state == CompareViewMode.hold) return;
    state = state == CompareViewMode.split
        ? CompareViewMode.off
        : CompareViewMode.split;
  }

  /// Starts holding and remembers the mode before. Does nothing when already holding.
  void startHold() {
    if (state == CompareViewMode.hold) return;
    _preHoldMode = state;
    state = CompareViewMode.hold;
  }

  /// Ends holding and restores the mode before. Does nothing when not holding.
  void endHold() {
    if (state == CompareViewMode.hold) state = _preHoldMode;
  }
}

final compareViewModeProvider =
    NotifierProvider<CompareModeNotifier, CompareViewMode>(
      CompareModeNotifier.new,
    );

/// Position of the split divider, 0 = left, 1 = right.
class SplitDividerNotifier extends Notifier<double> {
  @override
  double build() => 0.5;
  void set(double v) => state = v;
}

final splitDividerProvider = NotifierProvider<SplitDividerNotifier, double>(
  SplitDividerNotifier.new,
);
