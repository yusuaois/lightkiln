// 退出时停掉联机：存完盘再停，停的时候又改的也存上；停不下来、出错都不拦着退出；没有在联机时什么都不碰。
// 等得久了盖一个「正在保存」；正在退出时又来一次退出，不再走一遍
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/services/camera/camera_controller.dart';
import 'package:e4pix/services/export/sidecar_service.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/services/notifications/tether_notification_service.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/app/app_exit_guard.dart';

import 'helpers/temp_dir.dart';

const _grid = SourceInfo(800, 600);

/// 假的相机。[onStop]：停的时候做什么
class _Camera implements CameraController {
  _Camera(this.onStop);
  final Future<void> Function() onStop;
  final _events = StreamController<CameraEvent>();
  int stops = 0;

  @override
  Future<List<DetectedCamera>> detectCameras() async => const [];

  @override
  Stream<CameraEvent> startTether({required DetectedCamera camera, required String saveFolder}) => _events.stream;

  @override
  Future<void> stopTether() {
    stops++;
    return onStop();
  }

  @override
  Future<void> triggerCapture() async {}

  @override
  bool get isActive => true;
}

void main() {
  late ProviderContainer c;
  late Directory dir;
  late String photo;

  setUp(() {
    SharedPreferences.setMockInitialValues({'skip_exit_confirm': true});
    TetherNotificationService.debugDisabled = true;
    addTearDown(() => TetherNotificationService.debugDisabled = false);
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    addTearDown(() => SourceProbe.debugOverride = null);
    dir = Directory.systemTemp.createTempSync('e4pix_exit_tether_');
    photo = p.join(dir.path, 'a.jpg');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
      ],
    );
    c.listen(documentProvider, (_, _) {});
  });

  /// 让真实的异步（文件读写）走一段，再把假时钟区里排着的微任务走完。假时钟不动
  Future<void> step(WidgetTester tester) async {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump();
  }

  Future<void> until(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 500 && !done(); i++) {
      await step(tester);
    }
    expect(done(), isTrue);
  }

  /// 打开一张照片，摆出退出的那一层
  Future<void> open(WidgetTester tester) async {
    await tester.runAsync(() async {
      File(photo).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([photo]);
      c.read(skipExitConfirmProvider);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(photo)!);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: AppExitGuard(child: Scaffold())),
      ),
    );
  }

  /// 用假的相机开始联机
  Future<_Camera> tether(WidgetTester tester, {Future<void> Function()? onStop}) async {
    final camera = _Camera(onStop ?? () async {});
    await tester.runAsync(
      () => c
          .read(cameraNotifierProvider.notifier)
          .start(
            controller: camera,
            camera: const DetectedCamera(model: 'Test', port: 'usb:1'),
            saveFolder: dir.path,
          ),
    );
    expect(isTethering(c), isTrue);
    return camera;
  }

  void setExposure(double v) => c
      .read(documentProvider.notifier)
      .apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: v)));

  double? exposureOnDisk() {
    final f = File(SidecarService.sidecarPath(photo));
    if (!f.existsSync()) return null;
    final json = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
    return (((json['document'] as Map)['develop'] as Map)['exposure'] as num?)?.toDouble();
  }

  /// 发出退出请求，答复写进回的列表
  List<AppExitResponse> requestExit(WidgetTester tester) {
    final responses = <AppExitResponse>[];
    unawaited(tester.binding.handleRequestAppExit().then(responses.add));
    return responses;
  }

  /// 让存盘一直没有结果，直到回的 [Completer] 放行：照片只打了星、还没有文档，写之前要先读出尺寸
  Completer<SourceInfo?> stallSaving() {
    final probe = Completer<SourceInfo?>();
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) => probe.future;
    c.read(shotsNotifierProvider.notifier).updateRating(photo, 4);
    return probe;
  }

  /// 走假时钟，对话框的动画也走完
  Future<void> elapse(WidgetTester tester, int ms) async {
    await step(tester);
    await tester.pump(Duration(milliseconds: ms));
    await step(tester);
  }

  /// 测试结束之前把容器和临时文件夹收拾掉（监听文件夹的要在这里停）
  Future<void> finish(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    c.dispose();
    await tester.pump(const Duration(seconds: 1));
    await deleteTempDirIn(tester, dir);
  }

  testWidgets('在联机：存完盘才停相机和监听，停好了才退出', (tester) async {
    await open(tester);
    double? atStop;
    final camera = await tether(tester, onStop: () async => atStop = exposureOnDisk());
    setExposure(0.7);
    final responses = requestExit(tester);
    await until(tester, () => responses.isNotEmpty);
    expect(responses, [AppExitResponse.exit]);
    expect(camera.stops, 1);
    expect(atStop, 0.7);
    expect(isTethering(c), isFalse);
    expect(c.read(tetherSessionNotifierProvider), isNull);
    await finish(tester);
  });

  testWidgets('停的时候又改了一下：也存上', (tester) async {
    await open(tester);
    final stopping = Completer<void>();
    final camera = await tether(tester, onStop: () => stopping.future);
    setExposure(0.7);
    final responses = requestExit(tester);
    await until(tester, () => camera.stops == 1);
    setExposure(1.1);
    stopping.complete();
    await until(tester, () => responses.isNotEmpty);
    expect(exposureOnDisk(), 1.1);
    await finish(tester);
  });

  testWidgets('相机一直停不下来：5 秒之后照样退出', (tester) async {
    await open(tester);
    final camera = await tether(tester, onStop: () => Completer<void>().future);
    final responses = requestExit(tester);
    await until(tester, () => camera.stops == 1);
    await tester.pump(const Duration(milliseconds: 4900));
    await step(tester);
    expect(responses, isEmpty);
    await tester.pump(const Duration(milliseconds: 200));
    await until(tester, () => responses.isNotEmpty);
    expect(responses, [AppExitResponse.exit]);
    await finish(tester);
  });

  testWidgets('停的时候出错：监听照样停，照样退出', (tester) async {
    await open(tester);
    await tether(tester, onStop: () async => throw const SocketException('gone'));
    final responses = requestExit(tester);
    await until(tester, () => responses.isNotEmpty);
    expect(responses, [AppExitResponse.exit]);
    expect(isTethering(c), isFalse);
    await finish(tester);
  });

  testWidgets('没有在联机：不碰，没有用过的也不建出来', (tester) async {
    await open(tester);
    var responses = requestExit(tester);
    await until(tester, () => responses.isNotEmpty);
    expect(c.exists(cameraNotifierProvider), isFalse);

    // 用过一次、已经停了的
    final camera = await tether(tester);
    await tester.runAsync(() => stopTethering(c));
    expect(camera.stops, 1);
    responses = requestExit(tester);
    await until(tester, () => responses.isNotEmpty);
    expect(camera.stops, 1);
    await finish(tester);
  });

  testWidgets('选了「取消」：联机照旧', (tester) async {
    await open(tester);
    c.read(skipExitConfirmProvider.notifier).set(false);
    final camera = await tether(tester);
    final responses = requestExit(tester);
    await until(tester, () => find.text('cancel').evaluate().isNotEmpty);
    await tester.tap(find.text('cancel'));
    await until(tester, () => responses.isNotEmpty);
    expect(responses, [AppExitResponse.cancel]);
    expect(camera.stops, 0);
    expect(isTethering(c), isTrue);
    await tester.runAsync(() => stopTethering(c));
    await finish(tester);
  });

  testWidgets('正在退出时又来一次：确认、停联机都只有一次，几次拿到同一个结果', (tester) async {
    await open(tester);
    c.read(skipExitConfirmProvider.notifier).set(false);
    final stopping = Completer<void>();
    final camera = await tether(tester, onStop: () => stopping.future);
    final first = requestExit(tester);
    await until(tester, () => find.text('exit').evaluate().isNotEmpty);
    final second = requestExit(tester);
    await elapse(tester, 500);
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.text('exit'));
    await until(tester, () => camera.stops == 1);
    final third = requestExit(tester);
    await elapse(tester, 500);
    expect(find.byType(AlertDialog), findsNothing);
    stopping.complete();
    await until(tester, () => third.isNotEmpty);
    expect([first, second, third], everyElement([AppExitResponse.exit]));
    expect(camera.stops, 1);
    await finish(tester);
  });

  testWidgets('选了「取消」之后再来一次：照常重新问', (tester) async {
    await open(tester);
    c.read(skipExitConfirmProvider.notifier).set(false);
    for (final (button, response) in [('cancel', AppExitResponse.cancel), ('exit', AppExitResponse.exit)]) {
      final responses = requestExit(tester);
      await until(tester, () => find.text(button).evaluate().isNotEmpty);
      await tester.tap(find.text(button));
      await until(tester, () => responses.isNotEmpty);
      expect(responses, [response]);
      await elapse(tester, 500);
      expect(find.byType(AlertDialog), findsNothing);
    }
    await finish(tester);
  });

  testWidgets('存盘卡着：过了 1 秒盖上「正在保存」，返回键、点旁边都关不掉；存完就收起、退出', (tester) async {
    await open(tester);
    final probe = stallSaving();
    final responses = requestExit(tester);
    await elapse(tester, 900);
    expect(find.text('exitSaving'), findsNothing);
    await elapse(tester, 200);
    expect(find.text('exitSaving'), findsOneWidget);
    await elapse(tester, 500);
    await tester.binding.handlePopRoute();
    await tester.tapAt(const Offset(5, 5));
    await elapse(tester, 500);
    expect(find.text('exitSaving'), findsOneWidget);
    expect(responses, isEmpty);

    probe.complete(_grid);
    await until(tester, () => responses.isNotEmpty);
    expect(responses, [AppExitResponse.exit]);
    await elapse(tester, 500);
    expect(find.text('exitSaving'), findsNothing);
    await finish(tester);
  });

  testWidgets('15 秒到了：「正在保存」先收起，再问「仍然退出？」；还要停联机的，重新计时', (tester) async {
    await open(tester);
    final camera = await tether(tester, onStop: () => Completer<void>().future);
    stallSaving();
    final responses = requestExit(tester);
    await elapse(tester, 1100);
    expect(find.text('exitSaving'), findsOneWidget);
    await elapse(tester, 14000);
    await elapse(tester, 500);
    expect(find.text('exitSaving'), findsNothing);
    expect(find.text('exitStillSaving'), findsOneWidget);
    expect(camera.stops, 0);

    await tester.tap(find.text('exitAnyway'));
    await elapse(tester, 500);
    expect(find.text('exitSaving'), findsNothing);
    await elapse(tester, 600);
    expect(find.text('exitSaving'), findsOneWidget);
    // 停联机 5 秒、再存一次 5 秒，都等不到
    await elapse(tester, 5000);
    expect(camera.stops, 1);
    expect(responses, isEmpty);
    await elapse(tester, 5000);
    await until(tester, () => responses.isNotEmpty);
    expect(responses, [AppExitResponse.exit]);
    await elapse(tester, 500);
    expect(find.text('exitSaving'), findsNothing);
    await finish(tester);
  });

  testWidgets('马上就存完的：「正在保存」从头到尾没有出现', (tester) async {
    await open(tester);
    setExposure(0.7);
    final responses = requestExit(tester);
    await until(tester, () {
      expect(find.text('exitSaving'), findsNothing);
      return responses.isNotEmpty;
    });
    await elapse(tester, 2000);
    expect(find.text('exitSaving'), findsNothing);
    expect(exposureOnDisk(), 0.7);
    await finish(tester);
  });

  testWidgets('确认框的话说实情：编辑会自动保存；自动保存关着时说会没了', (tester) async {
    await open(tester);
    c.read(skipExitConfirmProvider.notifier).set(false);
    await tester.runAsync(() => c.read(sidecarEnabledProvider.notifier).loaded);
    for (final (enabled, body) in [(true, 'exitConfirmBody'), (false, 'exitConfirmBodyNoSave')]) {
      c.read(sidecarEnabledProvider.notifier).set(enabled);
      final responses = requestExit(tester);
      await until(tester, () => find.text('cancel').evaluate().isNotEmpty);
      expect(find.text(body), findsOneWidget);
      await tester.tap(find.text('cancel'));
      await until(tester, () => responses.isNotEmpty);
      await elapse(tester, 500);
    }
    await finish(tester);
  });
}
