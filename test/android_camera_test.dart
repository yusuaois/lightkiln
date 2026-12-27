// The Dart side of Android tethering: events reach the controller of their own session, and a
// session that is slow to stop does not affect the next one. The plugin and the camera are fakes.
import 'dart:async';

import 'package:lightkiln/services/camera/camera_controller.dart';
import 'package:lightkiln/services/camera/libgphoto2_android_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/log_lines.dart';

const _camera = MethodChannel('lightkiln/camera');
const _events = MethodChannel('lightkiln/camera/events');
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
  Future<void> native(int session, String type, [Map<String, String?> facts = const {'model': 'Fake'}]) async {
    await messenger.handlePlatformMessage(
      _events.name,
      const StandardMethodCodec().encodeSuccessEnvelope({'type': type, 'session': session, ...facts}),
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

  test("connecting, taking a photo and unplugging delivers only the session's own events and cleans up", () async {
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

  test("a session started before the previous one has stopped keeps its events and is not closed by the previous one's cleanup", () async {
    final (first, _) = start();
    await pumpEventQueue();
    await native(sessions[0], 'connected');

    final held = stopping = Completer<void>();
    final stopped = first.stopTether();
    await pumpEventQueue();
    final (second, got) = start();
    await pumpEventQueue();

    await native(sessions[0], 'disconnected');
    expect(got, isEmpty, reason: "the previous session's disconnect does not concern this one");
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

  test('a stop counts once the plugin replies, even without a disconnect event, and stopping again does not call the plugin', () async {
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

  test('a camera that fails to open reports the reason, then a disconnect', () async {
    refuse = PlatformException(code: 'E_CAMERA', message: 'no');
    final (c, got) = start();
    await pumpEventQueue();
    expect(got, ['CameraError', 'CameraDisconnected', 'done']);
    expect(c.isActive, isFalse);
  });

  test('the log has every event with its details, and codes that the messages leave out', () async {
    final lines = await logLines(() async {
      refuse = PlatformException(code: 'E_CAMERA', message: 'Could not claim the USB device (-53)');
      start();
      await pumpEventQueue();
      refuse = null;
      final (c, _) = start();
      await pumpEventQueue();
      final me = sessions.last;
      await native(me, 'connected', {'model': 'DC-S5'});
      await c.triggerCapture();
      await native(me, 'takingShot', {});
      await native(me, 'shotSaved', {'filename': 'P1000123.RW2', 'path': '/storage/emulated/0/Bob/P1000123.RW2'});
      await native(me, 'notSaved', {'filename': 'P1000124.RW2'});
      await native(me, 'disconnected', {'code': '-52'});
    });
    expect(lines, [
      '[Camera] connecting to Fake (usb:001,002)',
      '[Camera] cannot connect: E_CAMERA, Could not claim the USB device (-53)',
      '[Camera] connecting to Fake (usb:001,002)',
      '[Camera] connected DC-S5',
      '[Camera] take a photo',
      '[Camera] takingShot',
      '[Camera] shotSaved "P1000123.RW2"',
      '[Camera] cannot save "P1000124.RW2"',
      '[Camera] disconnected -52',
    ]);
  });

  test('the reason follows the error code and texts of the plugin are not shown; photos that were not received are named', () async {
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
