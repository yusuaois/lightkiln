import 'dart:async';

import 'package:flutter/foundation.dart';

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
/// The camera is gone and may come back, which is reported by [CameraConnected].
class CameraLost          extends CameraEvent { const CameraLost(); }
/// The session has ended.
class CameraDisconnected  extends CameraEvent { const CameraDisconnected(); }

class CameraException implements Exception {
  final String message;
  CameraException(this.message);
  @override
  String toString() => 'CameraException: $message';
}

abstract class CameraController {
  /// Lists the available cameras.
  Future<List<DetectedCamera>> detectCameras();

  /// Starts tethering. The stream reports the events of the camera.
  Stream<CameraEvent> startTether({
    required DetectedCamera camera,
    required String saveFolder,
  });

  /// Takes a photo while tethering.
  Future<void> triggerCapture();

  /// Ends the tethering session.
  Future<void> stopTether();

  bool get isActive;
}

/// Logs what a search for cameras found. The search repeats every two seconds while the list of cameras is open, so
/// only changes are logged.
void logCameraSearch(String result) {
  if (result == _lastSearch) return;
  _lastSearch = result;
  debugPrint('[Camera] search: $result');
}

String? _lastSearch;
