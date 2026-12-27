// The UI while tethering: shutter button, status bar when disconnected, and the dialog to choose a
// camera.
import 'dart:async';
import 'dart:io';

import 'package:lightkiln/core/theme/app_theme.dart';
import 'package:lightkiln/services/camera/camera_controller.dart';
import 'package:lightkiln/services/notifications/tether_notification_service.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/tether/camera_picker_dialog.dart';
import 'package:lightkiln/widgets/tether/camera_shutter_button.dart';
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

  for (final (name, size) in const [('wide', Size(1400, 900)), ('narrow', Size(406, 902))]) {
    testWidgets('develop screen ($name): the shutter works; when disconnected it says that it is waiting and the shutter is disabled; works as before once the camera is back', (tester) async {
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
        expect(find.text(failed), findsNothing, reason: 'the message closes itself');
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

  group('notice when a camera is plugged in', () {
    late DevelopHarness h;
    late FakeCamera camera;

    Future<void> plug(WidgetTester tester) async {
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'lightkiln/devices',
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

    testWidgets('tapping the start button: connects at once with a default folder set, and gives no more notices while connected', (tester) async {
      final folder = Directory.systemTemp.createTempSync('lightkiln_camera_');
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

    testWidgets('no default folder, or the folder is gone: opens the dialog', (tester) async {
      for (final folder in [null, '/lightkiln-missing']) {
        await open(tester, folder: folder);
        await plug(tester);
        await tester.tap(find.text('开始联机'));
        await h.until(() => find.byType(CameraPickerDialog).evaluate().isNotEmpty);
        expect(camera.starts, 0);

        camera.found = const [_r10];
        await plug(tester);
        expect(find.text('已连接 Canon EOS R10'), findsNothing, reason: 'covered by the dialog');
        await tester.pump(const Duration(seconds: 1));
        await tester.tap(find.text('取消'));
        await tester.pump(const Duration(seconds: 1));
        await tester.pumpWidget(const SizedBox());
      }
    });

    testWidgets('does not look for cameras while the window is minimized', (tester) async {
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

  group('dialog to choose a camera', () {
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

    testWidgets('the row of every camera is 44 high, and a tap above the text selects it too', (tester) async {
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

    testWidgets('a camera appears when plugged in, and the selected one does not change; stops looking once closed', (tester) async {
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

    testWidgets('narrow screen with twice the font size: everything fits', (tester) async {
      tester.view.physicalSize = const Size(320, 700) * tester.view.devicePixelRatio;
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      if (!await loadRoboto(tester)) return;
      camera.found = const [_s5, DetectedCamera(model: 'Panasonic DC-S1M2ES (Tether)', port: 'usb:04da,2382')];
      await open(tester);
      expect(find.text('usb:04da,2382'), findsNWidgets(2));
    });

    testWidgets('shows the reason when it cannot look for cameras, and lists them as usual once it can', (tester) async {
      camera.error = CameraException('missing component');
      await open(tester);
      expect(find.text('missing component'), findsOneWidget);
      camera
        ..error = null
        ..found = const [_s5];
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(find.text('missing component'), findsNothing);
      expect(find.text('DC-S5'), findsOneWidget);
    });

    testWidgets('an error in a detection that repeats on its own keeps the list; an error after Refresh shows the reason, and there are never two at once', (tester) async {
      camera.found = const [_s5];
      await open(tester);
      camera.error = CameraException('missing component');
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(find.text('DC-S5'), findsOneWidget);
      expect(find.text('missing component'), findsNothing);

      final hold = camera.hold = Completer<void>();
      await tester.pump(const Duration(seconds: 2));
      final detects = camera.detects;
      await tester.tap(find.byIcon(Icons.refresh));
      await tester.pump();
      expect(camera.detects, detects, reason: 'the running one counts as this one');
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      hold.complete();
      await tester.pump();
      await tester.pump();
      expect(find.text('missing component'), findsOneWidget);
      expect(find.text('DC-S5'), findsNothing);
    });
  });
}
