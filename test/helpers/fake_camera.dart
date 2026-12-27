import 'dart:async';

import 'package:e4pix/services/camera/camera_controller.dart';

/// 假的相机：[found] 是插着的，[error] 是探测时抛的，有 [hold] 时等它完成了才回；事件由测试发到 [events]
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
