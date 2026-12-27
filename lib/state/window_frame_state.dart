import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Look of a window button. window_frame.h has the same order.
enum WindowButtonState { idle, hovered, pressed }

@immutable
class WindowFrameState {
  const WindowFrameState({
    this.isCustom = false,
    this.isMaximized = false,
    this.maximizeButton = WindowButtonState.idle,
  });

  /// Whether the app draws the title bar. Otherwise the system does: on macOS, and on Linux where the window manager
  /// has title bars.
  final bool isCustom;

  final bool isMaximized;

  /// Look of the maximize button on Windows, which keeps the mouse there for itself to show the snap layouts.
  final WindowButtonState maximizeButton;

  WindowFrameState copyWith({bool? isMaximized, WindowButtonState? maximizeButton}) => WindowFrameState(
    isCustom: isCustom,
    isMaximized: isMaximized ?? this.isMaximized,
    maximizeButton: maximizeButton ?? this.maximizeButton,
  );
}

final windowFrameProvider = NotifierProvider<WindowFrameNotifier, WindowFrameState>(WindowFrameNotifier.new);

/// The window of the desktop app, for `WindowFrame`. The other end is window_frame.cpp and window_frame.cc.
class WindowFrameNotifier extends Notifier<WindowFrameState> {
  static const _channel = MethodChannel('lightkiln/window');

  late Future<void> _loaded;
  List<int> _areas = const [];

  /// Completes when it is known who draws the title bar.
  Future<void> get loaded => _loaded;

  @override
  WindowFrameState build() {
    _loaded = _load();
    return const WindowFrameState();
  }

  Future<void> _load() async {
    try {
      final isMaximized = await _channel.invokeMethod<bool>('isMaximized');
      if (!ref.mounted) return;
      state = WindowFrameState(isCustom: true, isMaximized: isMaximized!);
      debugPrint('[Window] the app draws the title bar');
      _channel.setMethodCallHandler(_onCall);
      ref.onDispose(() => _channel.setMethodCallHandler(null));
    } on MissingPluginException {
      // The title bar of the system stays.
    }
  }

  Future<void> _onCall(MethodCall call) async {
    switch (call.method) {
      case 'maximized':
        state = state.copyWith(isMaximized: call.arguments as bool);
      case 'maximizeButton':
        state = state.copyWith(maximizeButton: WindowButtonState.values[call.arguments as int]);
    }
  }

  /// Removes the title bar of the system. Called with the first frame, so that the window has a title bar even if the
  /// app fails to start.
  void attach() => _channel.invokeMethod<void>('attach');

  /// Tells where the window [buttons] are and which areas [drag] the window, in physical pixels.
  void setAreas(Rect buttons, List<Rect> drag) {
    final areas = [
      for (final Rect(:left, :top, :right, :bottom) in [buttons, ...drag])
        for (final edge in [left, top, right, bottom]) edge.round(),
    ];
    if (listEquals(areas, _areas)) return;
    _areas = areas;
    _channel.invokeMethod<void>('setAreas', Int32List.fromList(areas));
  }

  void minimize() => _channel.invokeMethod<void>('minimize');

  void toggleMaximize() => _channel.invokeMethod<void>('toggleMaximize');

  /// Asks the app like the close button of the system does, see `AppExitGuard`.
  void close() => _channel.invokeMethod<void>('close');
}
