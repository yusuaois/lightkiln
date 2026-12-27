import 'dart:async';

import 'package:lightkiln/services/camera/camera_controller.dart';

/// Fake camera. [found] is the connected camera, [error] is thrown when probing, and [hold] delays
/// the answer until it completes. Tests send events to [events].
class FakeCamera implements CameraController {
  final events = StreamController<CameraEvent>();
  List<DetectedCamera> found = const [];
  CameraException? error;
  Completer<void>? hold;
  int detects = 0, starts = 0, stops = 0, shots = 0;

  @override
  Future<List<DetectedCamera>> detectCameras() async {
    detects++;
    await hold?.future;
    if (error != null) throw error!;
    return found;
  }

  @override
  Stream<CameraEvent> startTether({required DetectedCamera camera, required String saveFolder}) {
    starts++;
    return events.stream;
  }

  @override
  Future<void> stopTether() async => stops++;

  @override
  Future<void> triggerCapture() async => shots++;

  @override
  bool get isActive => starts > stops;
}
