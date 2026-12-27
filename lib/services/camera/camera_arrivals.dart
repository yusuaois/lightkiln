import 'package:flutter/services.dart';

import '../../utils/debouncer.dart';
import 'camera_controller.dart';

/// 插上了一台相机。只有 Windows 有：窗口收到「设备有变化」就说一声（`windows/runner/flutter_window.cpp`），
/// 停了 1 秒再看接着哪些相机。每个型号从打开应用起只说一次
class CameraArrivals {
  CameraArrivals({required this.detect, required this.isWanted, required this.onArrived}) {
    _channel.setMethodCallHandler((_) async => _debouncer.run(const Duration(seconds: 1), _look));
  }

  static const _channel = MethodChannel('e4pix/devices');

  final Future<List<DetectedCamera>> Function() detect;

  /// 现在提示合不合适。不合适时不看，也不算说过
  final bool Function() isWanted;
  final void Function(DetectedCamera camera) onArrived;

  final _debouncer = Debouncer();
  final _known = <String>{};

  /// 这台已经在用了，不用再说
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

  /// 通道不放掉：页面重建时，新的那个先接上，旧的后拆
  void dispose() => _debouncer.dispose();
}
