// The UI while tethering: shutter button, status bar when disconnected, and the dialog to choose a
// camera.
import 'dart:async';
import 'dart:io';

import 'package:e4pix/core/theme/app_theme.dart';
import 'package:e4pix/services/camera/camera_controller.dart';
import 'package:e4pix/services/notifications/tether_notification_service.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/tether/camera_picker_dialog.dart';
import 'package:e4pix/widgets/tether/camera_shutter_button.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/develop_harness.dart';
import '../helpers/fake_camera.dart';
import '../helpers/roboto.dart';
import '../helpers/temp_dir.dart';
import '../helpers/translations.dart';

const _s5 = DetectedCamera(model: 'DC-S5', port: 'usb:04da,2382');
const _r10 = DetectedCamera(model: 'Canon EOS R10', port: 'usb:04a9,32f8');

void main() {
  setUp(() {
    loadTranslations('zh-CN');
    TetherNotificationService.debugDisabled = true;
    addTearDown(() => TetherNotificationService.debugDisabled = false);
  });

  for (final (name, size) in const [('宽', Size(1400, 900)), ('窄', Size(406, 902))]) {
    testWidgets('开发页（$name）：按快门；断开时说在等它，快门按不了；回来了照旧', (tester) async {
      final h = await DevelopHarness.pump(tester, size: size);
      expect(find.byType(CameraShutterButton), findsNothing);
      final camera = FakeCamera();
      await tester.runAsync(
        () => h.c
            .read(cameraNotifierProvider.notifier)
            .start(controller: camera, camera: _s5, saveFolder: p.dirname(h.a)),
      );
      await tester.pump();

      await tester.tap(find.byTooltip('拍摄'));
      expect(camera.shots, 1);

      Future<void> send(CameraEvent event) async {
        camera.events.add(event);
        await tester.pump(const Duration(milliseconds: 300));
      }

      const waiting = 'DC-S5 已断开，等待重新连接';
      expect(find.text(waiting), findsNothing);
      await send(const CameraLost());
      expect(find.text(waiting), findsOneWidget);
      await tester.tap(find.byType(CameraShutterButton));
      expect(camera.shots, 1);
      await send(const CameraConnected('DC-S5'));
      expect(find.text(waiting), findsNothing);
      await tester.tap(find.byType(CameraShutterButton));
      expect(camera.shots, 2);

      const failed = '相机错误：拍摄失败，请检查对焦和存储卡';
      for (var i = 0; i < 2; i++) {
        await send(const CameraError('拍摄失败，请检查对焦和存储卡'));
        expect(find.text(failed), findsOneWidget);
        for (var j = 0; j < 20; j++) {
          await tester.pump(const Duration(milliseconds: 500));
        }
        expect(find.text(failed), findsNothing, reason: '提示自己收起');
        await tester.tap(find.byType(CameraShutterButton));
        await tester.pump();
      }

      await tester.runAsync(() => stopTethering(h.c));
      await tester.pump();
      expect(camera.stops, 1);
      expect(find.byType(CameraShutterButton), findsNothing);
      await h.finish();
    });
  }

  group('插上相机时的提示', () {
    late DevelopHarness h;
    late FakeCamera camera;

    Future<void> plug(WidgetTester tester) async {
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'e4pix/devices',
        const StandardMethodCodec().encodeMethodCall(const MethodCall('changed')),
        null,
      );
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    }

    Future<void> open(WidgetTester tester, {String? folder}) async {
      camera = FakeCamera()..found = const [_s5];
      h = await DevelopHarness.pump(
        tester,
        prefs: {'tether_default_folder': ?folder},
        overrides: [newCameraControllerProvider.overrideWithValue(() => camera)],
      );
      if (folder != null) await h.until(() => h.c.read(tetherFolderProvider) == folder);
    }

    testWidgets('点「开始联机」：设过默认文件夹的直接连，连着时不再提示', (tester) async {
      final folder = Directory.systemTemp.createTempSync('e4pix_camera_');
      addTearDown(() => deleteTempDir(folder));
      await open(tester, folder: folder.path);
      await plug(tester);
      expect(find.text('已连接 DC-S5'), findsOneWidget);
      await tester.tap(find.text('开始联机'));
      await h.until(() => camera.starts == 1);
      expect(find.byType(CameraPickerDialog), findsNothing);
      expect(h.c.read(cameraNotifierProvider).modelName, 'DC-S5');

      camera.found = const [_s5, _r10];
      final detects = camera.detects;
      await plug(tester);
      expect(camera.detects, detects);
      await tester.runAsync(() => stopTethering(h.c));
      await tester.pump();
      await h.finish();
    });

    testWidgets('没有默认文件夹、文件夹不在了：打开对话框', (tester) async {
      for (final folder in [null, '/e4pix-missing']) {
        await open(tester, folder: folder);
        await plug(tester);
        await tester.tap(find.text('开始联机'));
        await h.until(() => find.byType(CameraPickerDialog).evaluate().isNotEmpty);
        expect(camera.starts, 0);

        camera.found = const [_r10];
        await plug(tester);
        expect(find.text('已连接 Canon EOS R10'), findsNothing, reason: '盖着对话框');
        await tester.pump(const Duration(seconds: 1));
        await tester.tap(find.text('取消'));
        await tester.pump(const Duration(seconds: 1));
        await tester.pumpWidget(const SizedBox());
      }
    });

    testWidgets('窗口最小化时不看', (tester) async {
      await open(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
      await plug(tester);
      expect(camera.detects, 0);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await plug(tester);
      expect(find.text('已连接 DC-S5'), findsOneWidget);
      await h.finish();
    });
  });

  group('选相机的对话框', () {
    late FakeCamera camera;
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      camera = FakeCamera();
    });

    Future<void> open(WidgetTester tester) async {
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: appTheme(customColorScheme(0xFF888888)),
            home: Builder(
              builder: (context) => TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => CameraPickerDialog(controller: camera),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    }

    bool picked(WidgetTester tester, String model) =>
        tester
            .widget<Icon>(find.descendant(of: find.widgetWithText(InkWell, model), matching: find.byType(Icon)))
            .icon ==
        Icons.radio_button_checked;

    testWidgets('每台相机那一行有 44 高，点在字的上面也选得中', (tester) async {
      camera.found = const [_s5, _r10];
      await open(tester);
      for (final model in ['DC-S5', 'Canon EOS R10']) {
        expect(tester.getSize(find.widgetWithText(InkWell, model)).height, greaterThanOrEqualTo(44));
      }
      await tester.tapAt(tester.getCenter(find.text('Canon EOS R10')) - const Offset(0, 18));
      await tester.pump();
      expect((picked(tester, 'DC-S5'), picked(tester, 'Canon EOS R10')), (false, true));
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
    });

    testWidgets('插上就出现，选着的那台不变；关了就不再看', (tester) async {
      await open(tester);
      expect(find.textContaining('未找到相机，请检查连接线和相机的 USB 模式'), findsOneWidget);
      camera.found = const [_s5];
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(picked(tester, 'DC-S5'), isTrue);

      camera.found = const [_r10, DetectedCamera(model: 'DC-S5', port: 'usb:04da,2382')];
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect((picked(tester, 'DC-S5'), picked(tester, 'Canon EOS R10')), (true, false));

      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      final detects = camera.detects;
      await tester.pump(const Duration(seconds: 10));
      expect(camera.detects, detects);
    });

    testWidgets('窄屏、字号两倍：都放得下', (tester) async {
      tester.view.physicalSize = const Size(320, 700) * tester.view.devicePixelRatio;
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      if (!await loadRoboto(tester)) return;
      camera.found = const [_s5, DetectedCamera(model: 'Panasonic DC-S1M2ES (Tether)', port: 'usb:04da,2382')];
      await open(tester);
      expect(find.text('usb:04da,2382'), findsNWidgets(2));
    });

    testWidgets('看不了的时候写原因；好了就照常列出来', (tester) async {
      camera.error = CameraException('缺少组件');
      await open(tester);
      expect(find.text('缺少组件'), findsOneWidget);
      camera
        ..error = null
        ..found = const [_s5];
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(find.text('缺少组件'), findsNothing);
      expect(find.text('DC-S5'), findsOneWidget);
    });

    testWidgets('自己看的那一次出错：列出来的不动；点「重新检测」出错才写原因，不同时看两次', (tester) async {
      camera.found = const [_s5];
      await open(tester);
      camera.error = CameraException('缺少组件');
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(find.text('DC-S5'), findsOneWidget);
      expect(find.text('缺少组件'), findsNothing);

      final hold = camera.hold = Completer<void>();
      await tester.pump(const Duration(seconds: 2));
      final detects = camera.detects;
      await tester.tap(find.byIcon(Icons.refresh));
      await tester.pump();
      expect(camera.detects, detects, reason: '还没回来的那一次就算这一次');
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      hold.complete();
      await tester.pump();
      await tester.pump();
      expect(find.text('缺少组件'), findsOneWidget);
      expect(find.text('DC-S5'), findsNothing);
    });
  });
}
