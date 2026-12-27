import 'dart:async';

class DetectedCamera {
  final String model;     // "Panasonic DC-S5"
  final String port;      // "usb:001,003"
  const DetectedCamera({required this.model, required this.port});

  @override
  String toString() => '$model ($port)';
}

sealed class CameraEvent {
  const CameraEvent();
}
class CameraConnected     extends CameraEvent { final String model; const CameraConnected(this.model); }
class CameraTakingShot    extends CameraEvent { const CameraTakingShot(); }
class CameraShotSaved     extends CameraEvent { final String filename; const CameraShotSaved(this.filename); }
class CameraError         extends CameraEvent { final String message;  const CameraError(this.message); }
/// 相机断开了，还在等它回来（回来时是 [CameraConnected]）
class CameraLost          extends CameraEvent { const CameraLost(); }
/// 这一次联机结束了
class CameraDisconnected  extends CameraEvent { const CameraDisconnected(); }

class CameraException implements Exception {
  final String message;
  CameraException(this.message);
  @override
  String toString() => 'CameraException: $message';
}

abstract class CameraController {
  /// 探测当前可用相机
  Future<List<DetectedCamera>> detectCameras();

  /// 启动 tether 捕获
  /// 返回的 stream 反映相机事件
  Stream<CameraEvent> startTether({
    required DetectedCamera camera,
    required String saveFolder,
  });

  /// 正在联机时拍一张
  Future<void> triggerCapture();

  /// 停止当前 tether 会话
  Future<void> stopTether();

  bool get isActive;
}