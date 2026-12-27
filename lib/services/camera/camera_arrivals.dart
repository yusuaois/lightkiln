import 'package:flutter/services.dart';

import '../../utils/debouncer.dart';
import 'camera_controller.dart';

/// Reports a camera that was plugged in, only on Windows.
///
/// The window reports device changes (`windows/runner/flutter_window.cpp`). One second after the
/// last change the connected cameras are listed. Each model is reported once per run of the app.
class CameraArrivals {
  CameraArrivals({required this.detect, required this.isWanted, required this.onArrived}) {
    _channel.setMethodCallHandler((_) async => _debouncer.run(const Duration(seconds: 1), _look));
  }

  static const _channel = MethodChannel('lightkiln/devices');

  final Future<List<DetectedCamera>> Function() detect;

  /// Whether a prompt is wanted now. If not, nothing is looked up or marked as reported.
  final bool Function() isWanted;
  final void Function(DetectedCamera camera) onArrived;

  final _debouncer = Debouncer();
  final _known = <String>{};

  /// Marks a camera in use as already reported.
  void markKnown(DetectedCamera camera) => _known.add(camera.model);

  Future<void> _look() async {
    if (!isWanted()) return;
    final List<DetectedCamera> cameras;
    try {
      cameras = await detect();
    } on CameraException {
      return;
    }
    if (!isWanted()) return;
    for (final camera in cameras) {
      if (_known.add(camera.model)) return onArrived(camera);
    }
  }

  /// The channel is not released: when the page is rebuilt, the new object connects before the old
  /// one is disposed.
  void dispose() => _debouncer.dispose();
}
