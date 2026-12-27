// The update notice at the bottom of the home page. On a low screen it does not cover the import
// button and can be scrolled to when it does not fit. When it fits, the import button does not move
// as it appears and closes.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/theme/app_theme.dart';
import 'package:lightkiln/screens/develop_screen.dart';
import 'package:lightkiln/services/app/update_service.dart';
import 'package:lightkiln/services/camera/camera_controller.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/app/changelog_dialog.dart';
import 'package:lightkiln/widgets/app/update_notice.dart';
import 'package:lightkiln/widgets/preview/preview_area.dart';

import '../helpers/fake_camera.dart';
import '../helpers/translations.dart';

const _asset = UpdateAsset(name: 'setup.exe', url: 'https://example.com/setup.exe', size: 115000000, sha256: '');
const _info = UpdateInfo(
  latestVersion: '3.0.1',
  tagName: 'v3.0.1',
  releaseUrl: '',
  body: '',
  assets: [_asset],
  hasUpdate: true,
);
const _states = {
  'new version found': UpdateFound(_info, _asset, installs: true),
  'downloading': UpdateDownloading(_info, _asset, 48000000),
  'downloaded': UpdateReady(_info, _asset, installsOnExit: true),
};

class _Update extends UpdateNotifier {
  @override
  UpdateState build() => const UpdateNone();
  @override
  Future<void> start() async {}
  void show(UpdateState s) => state = s;
}

class _NoImage extends ImageNotifier {
  @override
  Future<DecodedImageState?> build() async => null;
}

void main() {
  setUp(() {
    loadTranslations('zh-CN');
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'Lightkiln',
      packageName: 'lightkiln',
      version: '3.0.0',
      buildNumber: '1',
      buildSignature: '',
    );
  });

  Future<_Update> open(WidgetTester tester, Size size, double textScale, {FakeCamera? camera}) async {
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(paths, (_) => Completer<Object?>().future);
    addTearDown(() => messenger.setMockMethodCallHandler(paths, null));
    tester.view.physicalSize = size * tester.view.devicePixelRatio;
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final update = _Update();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          updateProvider.overrideWith(() => update),
          imageNotifierProvider.overrideWith(_NoImage.new),
          if (camera != null) newCameraControllerProvider.overrideWithValue(() => camera),
        ],
        child: MaterialApp(theme: appTheme(customColorScheme(0xFF888888)), home: const DevelopScreen()),
      ),
    );
    await tester.pump();
    return update;
  }

  final button = find.descendant(
    of: find.byType(PreviewArea),
    matching: find.byWidgetPredicate((w) => w is FilledButton),
  );
  final card = find.descendant(of: find.byType(UpdateNotice), matching: find.byType(DecoratedBox)).first;
  final actions = find.descendant(of: find.byType(UpdateNotice), matching: find.byType(TextButton));

  for (final (name, size, textScale) in [
    ('phone, landscape', const Size(780, 360), 1.0),
    ('phone, landscape, font 2×', const Size(780, 360), 2.0),
    ('split screen', const Size(360, 400), 1.0),
    ('low split screen', const Size(390, 300), 1.0),
    ('small window', const Size(400, 520), 1.0),
    ('phone, portrait, font 2×', const Size(360, 720), 2.0),
  ]) {
    testWidgets('$name: does not cover the import button', (tester) async {
      final update = await open(tester, size, textScale);
      for (final MapEntry(key: state, :value) in _states.entries) {
        update.show(value);
        await tester.pump();
        expect(tester.getRect(button).overlaps(tester.getRect(card)), isFalse, reason: state);
        expect(button.hitTestable(), findsOneWidget, reason: state);
        await tester.ensureVisible(actions.last);
        await tester.pump();
        expect(actions.last.hitTestable(), findsOneWidget, reason: state);
        await tester.ensureVisible(button);
        await tester.pump();
      }
      expect(tester.takeException(), isNull);
    });
  }

  for (final size in const [Size(1440, 900), Size(1100, 700), Size(412, 915)]) {
    testWidgets('$size: a camera connected now shows its message above the update notice, clear of its buttons', (tester) async {
      final camera = FakeCamera()..found = const [DetectedCamera(model: 'DC-S5', port: 'usb:04da,2382')];
      final update = await open(tester, size, 1, camera: camera);
      update.show(_states['new version found']!);
      await tester.pump();
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'lightkiln/devices',
        const StandardMethodCodec().encodeMethodCall(const MethodCall('changed')),
        null,
      );
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      final bar = find.descendant(of: find.byType(SnackBar), matching: find.byType(Material)).first;
      expect(tester.getRect(bar).overlaps(tester.getRect(card)), isFalse);
      expect(tester.getRect(bar).overlaps(tester.getRect(button)), isFalse);
      for (final action in actions.evaluate()) {
        expect(find.byWidget(action.widget).hitTestable(), findsOneWidget);
      }
      await tester.pump(const Duration(seconds: 11));
      await tester.pump(const Duration(seconds: 1));
    });
  }

  testWidgets('release notes: the title and its line open them anywhere, the empty space beside them does not', (tester) async {
    final update = await open(tester, const Size(412, 915), 1);
    update.show(_states['new version found']!);
    await tester.pump();
    final title = tester.getRect(find.textContaining('发现新版本').first);
    final line = tester.getRect(find.textContaining('更新内容').first);
    final dialog = find.byType(ChangelogDialog);
    // The start page waits for a possible second tap, so one tap counts only after that time.
    Future<void> tap(Offset at) async {
      await tester.tapAt(at);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
    }

    await tap(Offset(tester.getRect(card).right - 20, title.center.dy));
    expect(dialog, findsNothing);
    for (final at in [title.center, line.centerLeft + const Offset(4, 0), line.centerRight - const Offset(4, 0)]) {
      await tap(at);
      expect(dialog, findsOneWidget);
      await tap(Offset.zero);
      expect(dialog, findsNothing);
    }
  });

  testWidgets('fits: the import button does not move when it appears and closes', (tester) async {
    final update = await open(tester, const Size(1100, 700), 1);
    final at = tester.getRect(button);
    expect(at.center.dy, closeTo(tester.getRect(find.byType(PreviewArea)).center.dy, 30));
    for (final MapEntry(key: state, :value) in _states.entries) {
      update.show(value);
      await tester.pump();
      expect(tester.getRect(button), at, reason: state);
      expect(tester.getRect(card).top, greaterThan(at.bottom), reason: state);
    }
    update.show(const UpdateNone());
    await tester.pump();
    expect(tester.getRect(button), at);
  });
}
