// 开始联机要等文件夹监听就绪。等着的时候又点了一次：只开一个，停得掉
import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/services/camera/camera_controller.dart';
import 'package:e4pix/services/notifications/tether_notification_service.dart';
import 'package:e4pix/state/providers.dart';

import 'helpers/temp_dir.dart';

class _Camera implements CameraController {
  final _events = StreamController<CameraEvent>();
  int starts = 0;

  @override
  Future<List<DetectedCamera>> detectCameras() async => const [];

  @override
  Stream<CameraEvent> startTether({required DetectedCamera camera, required String saveFolder}) {
    starts++;
    return _events.stream;
  }

  @override
  Future<void> stopTether() async {}

  @override
  bool get isActive => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ProviderContainer c;
  late Directory dir;

  setUp(() {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    TetherNotificationService.debugDisabled = true;
    addTearDown(() => TetherNotificationService.debugDisabled = false);
    dir = Directory.systemTemp.createTempSync('e4pix_tether_start_');
    addTearDown(() => deleteTempDir(dir));
    c = ProviderContainer();
    addTearDown(c.dispose);
  });

  test('文件夹监听：连着点两次只开一个，停了就真的停了', () async {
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
    expect(sessions, hasLength(2), reason: '停了之后还能再开');
    await tether.stop();
  });

  test('没有开成的不挡住下一次', () async {
    final tether = c.read(tetherSessionNotifierProvider.notifier);
    await expectLater(tether.start(p.join(dir.path, 'missing')), throwsException);
    await tether.start(dir.path);
    expect(isTethering(c), isTrue);
    await tether.stop();
  });

  test('相机：连着点两次只连一次', () async {
    final first = _Camera(), second = _Camera();
    final notifier = c.read(cameraNotifierProvider.notifier);
    Future<void> start(_Camera camera) => notifier.start(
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
