import 'dart:async';
import 'dart:io';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../debug/file_facts.dart';
import 'camera_controller.dart';

/// USB tethering on Android.
class LibGphoto2AndroidController implements CameraController {
  static const _channel = MethodChannel('lightkiln/camera');

  /// Shared by all controllers: with one stream each, closing the first would also close the next.
  static final Stream<dynamic> _nativeEvents = const EventChannel(
    'lightkiln/camera/events',
  ).receiveBroadcastStream();

  /// Number of the session, carried by its events: those of a slow previous session can arrive
  /// after this one starts.
  static int _lastSession = 0;
  int _session = 0;

  StreamController<CameraEvent>? _events;
  StreamSubscription<dynamic>? _eventSub;
  bool _active = false;

  @override
  bool get isActive => _active;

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
      final found = list
          .map((e) {
            final m = Map<String, dynamic>.from(e as Map);
            return DetectedCamera(
              model: (m['model'] as String?) ?? 'USB Camera',
              port: (m['port'] as String?) ?? 'usb:?',
            );
          })
          .toList(growable: false);
      logCameraSearch(found.isEmpty ? 'no camera' : 'found ${found.join(', ')}');
      return found;
    } on TimeoutException {
      logCameraSearch('failed to answer within 5 s');
      throw CameraException(tr('cameraUsbTimeout'));
    } on PlatformException catch (e) {
      logCameraSearch('failed: ${e.code}, ${e.message}');
      throw CameraException(
        tr('cameraDetectFailed', args: [e.message ?? e.code]),
      );
    }
  }

  @override
  Stream<CameraEvent> startTether({
    required DetectedCamera camera,
    required String saveFolder,
  }) {
    if (_active) {
      throw CameraException(tr('cameraActiveSession'));
    }
    debugPrint('[Camera] connecting to $camera');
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
          debugPrint('[Camera] cannot connect: ${e is PlatformException ? '${e.code}, ${e.message}' : e}');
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
    final file = m['filename'] as String?;
    debugPrint('[Camera] ${[
      type == 'notSaved' ? 'cannot save' : type,
      if (file != null) logName(file),
      for (final key in ['model', 'message', 'code']) ?m[key],
    ].join(' ')}');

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

  @override
  Future<void> stopTether() async {
    if (!_active) return;
    debugPrint('[Camera] disconnect');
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

  /// Releases resources synchronously.
  void dispose() {
    _cleanup();
  }

  @override
  Future<void> triggerCapture() async {
    debugPrint('[Camera] take a photo');
    try {
      await _channel.invokeMethod('triggerCapture');
    } on PlatformException catch (e) {
      debugPrint('[Camera] failed to take a photo: ${e.code}, ${e.message}');
      throw CameraException(tr('cameraCaptureFailed', args: [e.message ?? e.code]));
    }
  }

  /// Version string of libgphoto2.
  Future<String> getLibraryVersion() async {
    return (await _channel.invokeMethod<String>('getLibraryVersion')) ?? '';
  }
}
