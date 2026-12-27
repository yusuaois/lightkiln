// The Dart side of Android tethering: events reach the controller of their own session, and a
// session that is slow to stop does not affect the next one. The plugin and the camera are fakes.
import 'dart:async';

import 'package:e4pix/services/camera/camera_controller.dart';
import 'package:e4pix/services/camera/libgphoto2_android_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _camera = MethodChannel('e4pix/camera');
const _events = MethodChannel('e4pix/camera/events');
const _found = DetectedCamera(model: 'Fake', port: 'usb:001,002');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  /// Plugin methods called so far.
  late List<String> calls;

  /// Session number of every start.
  late List<int> sessions;

  /// Completes the reply to stop. Null replies at once.
  Completer<void>? stopping;

  /// Thrown by start.
  PlatformException? refuse;

  setUp(() {
    calls = [];
    sessions = [];
    stopping = null;
    refuse = null;
    messenger.setMockMethodCallHandler(_events, (c) async => calls.add(c.method));
    messenger.setMockMethodCallHandler(_camera, (c) async {
      calls.add(c.method);
      if (c.method == 'startTether') {
        sessions.add((c.arguments as Map)['session'] as int);
        if (refuse case final e?) throw e;
      }
      if (c.method == 'stopTether') await stopping?.future;
      return null;
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(_events, null);
    messenger.setMockMethodCallHandler(_camera, null);
  });

  /// Delivers an event from the plugin. The engine drops it when nothing listens.
  Future<void> native(int session, String type) async {
    await messenger.handlePlatformMessage(
      _events.name,
      const StandardMethodCodec().encodeSuccessEnvelope({'type': type, 'session': session, 'model': 'Fake'}),
      (_) {},
    );
    await pumpEventQueue();
  }

  (LibGphoto2AndroidController, List<String>) start() {
    final c = LibGphoto2AndroidController();
    final got = <String>[];
    c
        .startTether(camera: _found, saveFolder: '/shots')
        .listen((e) => got.add('${e.runtimeType}'), onDone: () => got.add('done'));
    return (c, got);
  }

  test('连上、拍一张、拔线：收到的都是自己的，断开之后收拾干净', () async {
    final (c, got) = start();
    await pumpEventQueue();
    final me = sessions.single;
    await native(me, 'connected');
    await native(me, 'shotSaved');
    await native(me + 1, 'disconnected');
    expect(got, ['CameraConnected', 'CameraShotSaved']);
    expect(c.isActive, isTrue);

    await native(me, 'disconnected');
    expect(got.skip(2), ['CameraDisconnected', 'done']);
    expect(c.isActive, isFalse);
    expect(calls, ['listen', 'startTether', 'cancel']);
  });

  test('前一次还没有停完就开下一次：各收各的，前一次收尾时不把后一次的关掉', () async {
    final (first, _) = start();
    await pumpEventQueue();
    await native(sessions[0], 'connected');

    final held = stopping = Completer<void>();
    final stopped = first.stopTether();
    await pumpEventQueue();
    final (second, got) = start();
    await pumpEventQueue();

    await native(sessions[0], 'disconnected');
    expect(got, isEmpty, reason: '前一次的「断开」不是说这一次');
    held.complete();
    await stopped;
    await pumpEventQueue();
    expect(first.isActive, isFalse);
    expect(calls, isNot(contains('cancel')));

    await native(sessions[1], 'connected');
    await native(sessions[1], 'disconnected');
    expect(got, ['CameraConnected', 'CameraDisconnected', 'done']);
    expect(second.isActive, isFalse);
    expect(calls.last, 'cancel');
  });

  test('停：插件答复了就算停了，没有收到「断开」也一样；再停不用再问', () async {
    final (c, got) = start();
    await pumpEventQueue();
    await c.stopTether();
    await pumpEventQueue();
    expect(got, ['CameraDisconnected', 'done']);
    expect(c.isActive, isFalse);
    await c.stopTether();
    expect(calls.where((m) => m == 'stopTether'), hasLength(1));

    // Events still arrive in a session started after both have stopped.
    final (_, again) = start();
    await pumpEventQueue();
    await native(sessions.last, 'connected');
    expect(again, ['CameraConnected']);
    await native(sessions.last, 'disconnected');
  });

  test('打不开：说明原因，然后是断开', () async {
    refuse = PlatformException(code: 'E_CAMERA', message: 'no');
    final (c, got) = start();
    await pumpEventQueue();
    expect(got, ['CameraError', 'CameraDisconnected', 'done']);
    expect(c.isActive, isFalse);
  });

  test('原因按错误码说，插件自己的话不拿给用户看；没有接下来的照片点名', () async {
    Future<String> reason() async {
      final c = LibGphoto2AndroidController();
      final errors = c.startTether(camera: _found, saveFolder: '/shots').where((e) => e is CameraError).cast<CameraError>();
      return errors.first.then((e) => e.message);
    }

    for (final (code, key) in [
      ('E_NO_CAMERA', 'cameraNotFound'),
      ('E_BUSY', 'cameraActiveSession'),
      ('E_PERM', 'cameraNoPermission'),
      ('E_OPEN', 'cameraCannotConnect'),
      ('E_CAMERA', 'cameraCannotConnect'),
      ('E_INIT', 'cameraStartFailed'),
    ]) {
      refuse = PlatformException(code: code, message: 'no');
      expect(await reason(), key, reason: code);
    }

    refuse = null;
    final lost = reason();
    await pumpEventQueue();
    await native(sessions.last, 'notSaved');
    expect(await lost, 'cameraReceiveFailed');
  });
}
