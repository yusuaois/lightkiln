// Starting to tether waits until the folder watcher is ready. Tapping again meanwhile starts only
// one, and it can be stopped.
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/services/camera/camera_controller.dart';
import 'package:lightkiln/services/notifications/tether_notification_service.dart';
import 'package:lightkiln/state/providers.dart';

import 'helpers/fake_camera.dart';
import 'helpers/temp_dir.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ProviderContainer c;
  late Directory dir;

  setUp(() {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    TetherNotificationService.debugDisabled = true;
    addTearDown(() => TetherNotificationService.debugDisabled = false);
    dir = Directory.systemTemp.createTempSync('lightkiln_tether_start_');
    addTearDown(() => deleteTempDir(dir));
    c = ProviderContainer();
    addTearDown(c.dispose);
  });

  test('folder watcher: two quick taps start only one, and a stop really stops it', () async {
    final sessions = <TetherSession>[];
    c.listen(tetherSessionNotifierProvider, (_, s) => s == null ? null : sessions.add(s));
    final tether = c.read(tetherSessionNotifierProvider.notifier);
    await Future.wait([tether.start(dir.path), tether.start(dir.path)]);
    expect(sessions, hasLength(1));
    expect(sessions.single.watcher.isRunning, isTrue);

    await tether.stop();
    expect(isTethering(c), isFalse);
    expect(sessions.single.watcher.isRunning, isFalse);

    await tether.start(dir.path);
    expect(sessions, hasLength(2), reason: 'can be started again after a stop');
    await tether.stop();
  });

  test('a failed start does not block the next one', () async {
    final tether = c.read(tetherSessionNotifierProvider.notifier);
    await expectLater(tether.start(p.join(dir.path, 'missing')), throwsException);
    await tether.start(dir.path);
    expect(isTethering(c), isTrue);
    await tether.stop();
  });

  test('camera: two quick taps connect only once', () async {
    final first = FakeCamera(), second = FakeCamera();
    final notifier = c.read(cameraNotifierProvider.notifier);
    Future<void> start(FakeCamera camera) => notifier.start(
      controller: camera,
      camera: const DetectedCamera(model: 'Test', port: 'usb:1'),
      saveFolder: dir.path,
    );
    await Future.wait([start(first), start(second)]);
    expect((first.starts, second.starts), (1, 0));
    await stopTethering(c);
    expect(isTethering(c), isFalse);
  });
}
