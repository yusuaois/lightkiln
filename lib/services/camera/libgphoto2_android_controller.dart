import 'dart:async';
import 'dart:io';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/services.dart';

import 'camera_controller.dart';

/// Android 端 USB 联机
class LibGphoto2AndroidController implements CameraController {
  static const _channel = MethodChannel('e4pix/camera');

  /// 所有控制器共用一个：各开一个的话，前一个收尾时会把后一个的也关掉
  static final Stream<dynamic> _nativeEvents = const EventChannel(
    'e4pix/camera/events',
  ).receiveBroadcastStream();

  /// 每次联机一个号，事件里带着：停得慢的上一次，它的事件会在这一次开始之后才到
  static int _lastSession = 0;
  int _session = 0;

  StreamController<CameraEvent>? _events;
  StreamSubscription<dynamic>? _eventSub;
  bool _active = false;

  @override
  bool get isActive => _active;

  // 探测相机
  @override
  Future<List<DetectedCamera>> detectCameras() async {
    if (!Platform.isAndroid) {
      throw CameraException(tr('cameraAndroidOnly'));
    }
    try {
      final list = await _channel
          .invokeListMethod<dynamic>('detectCameras')
          .timeout(const Duration(seconds: 5));
      if (list == null) return const [];
      return list
          .map((e) {
            final m = Map<String, dynamic>.from(e as Map);
            return DetectedCamera(
              model: (m['model'] as String?) ?? 'USB Camera',
              port: (m['port'] as String?) ?? 'usb:?',
            );
          })
          .toList(growable: false);
    } on TimeoutException {
      throw CameraException(tr('cameraUsbTimeout'));
    } on PlatformException catch (e) {
      throw CameraException(
        tr('cameraDetectFailed', args: [e.message ?? e.code]),
      );
    }
  }

  // 启动 tether
  @override
  Stream<CameraEvent> startTether({
    required DetectedCamera camera,
    required String saveFolder,
  }) {
    if (_active) {
      throw CameraException(tr('cameraActiveSession'));
    }
    _active = true;
    _session = ++_lastSession;
    _events = StreamController<CameraEvent>.broadcast();
    _eventSub = _nativeEvents.listen(
      _onNativeEvent,
      onError: (Object err, StackTrace _) {
        _events?.add(
          CameraError(tr('cameraEventChannelError', args: ['$err'])),
        );
      },
    );

    _channel
        .invokeMethod<void>('startTether', {
          'session': _session,
          'port': camera.port,
          'saveFolder': saveFolder,
        })
        .catchError((Object e) {
          _events?.add(CameraError(_startError(e)));
          _events?.add(const CameraDisconnected());
          _cleanup();
        });

    return _events!.stream;
  }

  static String _startError(Object e) => switch (e) {
    PlatformException(code: 'E_NO_CAMERA') => tr('cameraNotFound'),
    PlatformException(code: 'E_BUSY') => tr('cameraActiveSession'),
    PlatformException(code: 'E_PERM') => tr('cameraNoPermission'),
    PlatformException(code: 'E_OPEN' || 'E_CAMERA') => tr('cameraCannotConnect'),
    _ => tr('cameraStartFailed', args: [e is PlatformException ? e.message ?? e.code : '$e']),
  };

  void _onNativeEvent(dynamic data) {
    if (data is! Map || data['session'] != _session) return;
    final m = Map<String, dynamic>.from(data);
    final type = m['type'] as String?;
    if (type == null) return;

    final ev = _toCameraEvent(type, m);
    if (ev == null) return;

    _events?.add(ev);
    if (ev is CameraDisconnected) {
      scheduleMicrotask(_cleanup);
    }
  }

  CameraEvent? _toCameraEvent(String type, Map<String, dynamic> data) {
    switch (type) {
      case 'connected':
        return CameraConnected((data['model'] as String?) ?? 'Camera');
      case 'takingShot':
        return const CameraTakingShot();
      case 'shotSaved':
        return CameraShotSaved((data['filename'] as String?) ?? '');
      case 'error':
        return CameraError((data['message'] as String?) ?? 'Unknown error');
      case 'notSaved':
        return CameraError(tr('cameraReceiveFailed', args: ['${data['filename']}']));
      case 'disconnected':
        return const CameraDisconnected();
    }
    return null;
  }

  // 停止
  @override
  Future<void> stopTether() async {
    if (!_active) return;
    try {
      await _channel.invokeMethod('stopTether');
    } on PlatformException catch (e) {
      _events?.add(
        CameraError(tr('cameraStopFailed', args: [e.message ?? e.code])),
      );
    }
    _events?.add(const CameraDisconnected());
    _cleanup();
  }

  void _cleanup() {
    _eventSub?.cancel();
    _eventSub = null;
    final ev = _events;
    if (ev != null && !ev.isClosed) {
      ev.close();
    }
    _events = null;
    _active = false;
  }

  /// 同步清理资源
  void dispose() {
    _cleanup();
  }

  @override
  Future<void> triggerCapture() async {
    try {
      await _channel.invokeMethod('triggerCapture');
    } on PlatformException catch (e) {
      throw CameraException(tr('cameraCaptureFailed', args: [e.message ?? e.code]));
    }
  }

  /// libgphoto2 版本字符串
  Future<String> getLibraryVersion() async {
    return (await _channel.invokeMethod<String>('getLibraryVersion')) ?? '';
  }
}
