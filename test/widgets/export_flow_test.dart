// The export flow: it says how long super-resolution will take when that is on, remembers the last
// format and folder, reports photos that failed or lack their selection data with a button to view
// them, and closes the message after a while.
import 'dart:io';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/models/export_config.dart';
import 'package:lightkiln/core/models/export_job.dart';
import 'package:lightkiln/core/models/watermark_config.dart';
import 'package:lightkiln/native/raw_bridge.dart';
import 'package:lightkiln/render/export/exporter.dart';
import 'package:lightkiln/services/notifications/export_notification_service.dart';
import 'package:lightkiln/services/sr/sr_service.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/export/export_dialog.dart';
import 'package:lightkiln/widgets/export/export_queue_panel.dart';
import 'package:file_picker/file_picker.dart';
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/develop_harness.dart';
import '../helpers/fake_permissions.dart';
import '../helpers/translations.dart';

class _Picker extends FilePickerPlatform {
  final asked = <String?>[];
  String? folder;

  @override
  Future<String?> getDirectoryPath({
    String? dialogTitle,
    bool lockParentWindow = false,
    String? initialDirectory,
    AndroidSAFOptions? androidSafOptions,
  }) async {
    asked.add(initialDirectory);
    return folder;
  }
}

/// A queue with one exported photo whose selection data is missing.
class _Done extends ExportQueueNotifier {
  @override
  List<ExportJob> build() => const [
    ExportJob(
      id: '1',
      inputPath: 'a.jpg',
      displayName: 'a.jpg',
      document: null,
      config: ExportConfig(
        format: ExportFormat.jpeg,
        jpegQuality: 90,
        filenameTemplate: '{name}',
        outputDir: 'out',
        writeExif: false,
      ),
      seq: 0,
      status: ExportJobStatus.done,
      outputPath: 'out/a.jpg',
      selectionMissing: true,
    ),
  ];
}

void main() {
  late _Picker picker;
  late FakePermissions permissions;
  setUp(() {
    loadTranslations('zh-CN');
    permissions = FakePermissions();
    final before = FilePickerPlatform.instance;
    FilePickerPlatform.instance = picker = _Picker();
    addTearDown(() => FilePickerPlatform.instance = before);
    ExportNotificationService.debugShow = (_, _) {};
    addTearDown(() => ExportNotificationService.debugShow = null);
  });

  /// Opens the export dialog, chooses [format] (null: leaves it) and presses the export button.
  Future<void> export(WidgetTester tester, DevelopHarness h, {String? format}) async {
    await tester.tap(find.byIcon(Icons.ios_share_rounded).first);
    await h.settle();
    if (format != null) await tester.tap(find.text(format));
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, '导出'));
    // Checking the folder, queuing and failing all happen on the real clock.
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets('remembers the last format and folder; does not start from a folder that is gone', (tester) async {
    final h = await DevelopHarness.pump(tester);
    final out = Directory.systemTemp.createTempSync('lightkiln_out_');
    picker.folder = out.path;
    await export(tester, h, format: 'JPEG');
    expect(h.c.read(exportFormatProvider), ExportFormat.jpeg);
    expect(h.c.read(exportFolderProvider), out.path);
    await export(tester, h);
    out.deleteSync(recursive: true);
    await export(tester, h);
    expect(picker.asked, [null, out.path, null]);
    expect(h.c.read(exportQueueProvider).map((j) => j.config.format), everyElement(ExportFormat.jpeg));
    await h.finish();
  });

  testWidgets('iOS: into the photo library unless switched off, which is remembered', (tester) async {
    final calls = <String>[];
    var allowed = false;
    void mock(String channel, Object? Function(MethodCall call) answer) {
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(MethodChannel(channel), (call) async {
        calls.add(call.method);
        return answer(call);
      });
      addTearDown(() => messenger.setMockMethodCallHandler(MethodChannel(channel), null));
    }

    mock('lightkiln/photo_saver', (call) => call.method == 'access' ? allowed : null);
    mock('lightkiln/folders', (_) => Directory.systemTemp.path);
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    try {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final h = await DevelopHarness.pump(tester);
      List<String?> queued() => [for (final job in h.c.read(exportQueueProvider)) job.config.outputDir];

      await export(tester, h);
      expect(find.widgetWithText(SnackBar, '需要「照片」权限才能保存到相册'), findsOneWidget);
      expect(calls, ['access']);
      expect(queued(), isEmpty);

      allowed = true;
      await export(tester, h);
      expect(calls, isNot(contains('pick')));
      expect(queued(), [null]);

      await tester.tap(find.byIcon(Icons.ios_share_rounded).first);
      await h.settle();
      await tester.tap(find.text('保存到相册'));
      await tester.pump();
      await tester.tap(find.text('取消'));
      await h.settle();
      expect(h.c.read(exportToPhotosProvider), isTrue, reason: 'cancelled');

      h.c.read(exportToPhotosProvider.notifier).set(false);
      await export(tester, h);
      expect(calls.last, 'pick');
      expect(queued(), [null, Directory.systemTemp.path]);
      while (h.c.read(exportQueueProvider).any((job) => !job.isFinished)) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump();
      }
      await h.finish();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('elsewhere there is only the folder', (tester) async {
    final h = await DevelopHarness.pump(tester);
    await tester.tap(find.byIcon(Icons.ios_share_rounded).first);
    await h.settle();
    expect(find.text('保存到相册'), findsNothing);
    await tester.tap(find.text('取消'));
    await h.finish();
  });

  testWidgets('the file name in the preview has the date, camera and ISO of the photo, unless another one comes first', (tester) async {
    final h = await DevelopHarness.pump(
      tester,
      metadata: RawMetadata(
        iso: 640,
        shutter: 0.01,
        aperture: 4,
        focalLength: 50,
        cameraMake: 'Panasonic',
        cameraModel: 'DC-S5',
        lensModel: '',
        timestamp: DateTime(2026, 4, 18, 9, 30),
        cameraWhiteBalance: const [2, 1, 1.5, 1],
      ),
    );
    h.c.read(exportTemplateProvider.notifier).set('{date}_{camera}_{iso}_{name}');
    Future<void> shows(String name) async {
      await tester.tap(find.byIcon(Icons.ios_share_rounded).first);
      await h.settle();
      expect(find.text('预览：$name'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await h.settle();
    }

    await shows('2026-04-18_DC-S5_640_a.png');
    h.c.read(exportSelectionNotifierProvider.notifier)
      ..toggleMode()
      ..toggleShot(h.b);
    await h.settle();
    await shows('_b.png');
    await h.finish();
  });

  testWidgets('asks for the permission to show notifications', (tester) async {
    final h = await DevelopHarness.pump(tester);
    expect(permissions.asked, isEmpty);
    await export(tester, h);
    expect(permissions.asked, isEmpty, reason: 'no folder chosen');
    picker.folder = Directory.systemTemp.path;
    await export(tester, h);
    expect(permissions.asked, [Permission.notification]);
    await h.finish();
  });

  testWidgets('watermark on: its settings are queued together with the language of the UI', (tester) async {
    // The UI is in English and the system is not.
    tester.platformDispatcher.localeTestValue = const Locale('ja', 'JP');
    addTearDown(tester.platformDispatcher.clearLocaleTestValue);
    final h = await DevelopHarness.pump(tester);
    picker.folder = Directory.systemTemp.path;
    const watermark = WatermarkConfig(enabled: true, borderWidth: 30);
    h.c.read(watermarkConfigProvider.notifier).set(watermark);
    await export(tester, h);
    h.c.read(watermarkConfigProvider.notifier).set(const WatermarkConfig());
    await export(tester, h);
    expect(h.c.read(exportQueueProvider).map((j) => j.config.watermark), [
      watermark.copyWith(locale: const Locale('en', 'US')),
      null,
    ]);
    await h.finish();
  });

  testWidgets('exported without selection data: names the photo or gives the number, View opens the queue, and its row is marked', (tester) async {
    final h = await DevelopHarness.pump(tester, overrides: [exportQueueProvider.overrideWith(_Done.new)]);
    Future<void> said(String text, {int count = 0, String? name}) async {
      EditNotices.add(EditNoticeKind.exportSelectionMissing, count: count, name: name);
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.widgetWithText(SnackBar, text), findsOneWidget);
    }

    await said('3 张照片的选区数据缺失', count: 3);
    ScaffoldMessenger.of(tester.element(find.byType(SnackBar))).removeCurrentSnackBar();
    await h.settle();
    await said('a.jpg：选区数据缺失', count: 1, name: 'a.jpg');
    await tester.tap(find.text('查看'));
    await h.settle();
    expect(find.descendant(of: find.byType(ExportQueuePanel), matching: find.text('选区数据缺失')), findsOneWidget);
    Navigator.of(tester.element(find.byType(ExportQueuePanel))).pop();
    await h.settle();
    await h.finish();
  });

  testWidgets('exported: names the photo or gives the number', (tester) async {
    final h = await DevelopHarness.pump(tester);
    for (final (count, name, text) in [(1, 'a.jpg', '已导出 a.jpg'), (3, null, '已导出 3 张')]) {
      EditNotices.add(EditNoticeKind.exportDone, count: count, name: name);
      await h.settle();
      expect(find.widgetWithText(SnackBar, text), findsOneWidget);
      ScaffoldMessenger.of(tester.element(find.byType(SnackBar))).removeCurrentSnackBar();
      await h.settle();
    }
    await h.finish();
  });

  /// It comes only after the previous message (added to the queue) closes.
  Future<void> failed(WidgetTester tester) async {
    for (var i = 0; i < 60 && find.text('1 张照片未能导出').evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('1 张照片未能导出'), findsOneWidget);
  }

  testWidgets('reports what was not exported, and its button opens the queue; closes itself after a while', (tester) async {
    final h = await DevelopHarness.pump(tester);
    picker.folder = Directory.systemTemp.path;
    // The photo is broken.
    await export(tester, h);
    await failed(tester);
    await tester.tap(find.text('查看'));
    await h.settle();
    expect(find.byType(ExportQueuePanel), findsOneWidget);
    Navigator.of(tester.element(find.byType(ExportQueuePanel))).pop();
    await h.settle();

    await export(tester, h);
    await failed(tester);
    await tester.pump(const Duration(seconds: 11));
    await h.settle();
    expect(find.text('1 张照片未能导出'), findsNothing);
    await h.finish();
  });

  group('says before the export how long super-resolution will take', () {
    const plain = EditDocument(source: SourceInfo(6000, 4000));
    final sr = plain.copyWith(output: const OutputParams(srEnabled: true));
    // 31.3 million pixels of inference.
    final pixels = SrService.inferredPixels(6000, 4000);

    Future<ProviderContainer> open(WidgetTester tester, List<EditDocument?> docs, {double? pace}) async {
      SharedPreferences.setMockInitialValues({'sr_pace': ?pace});
      final c = ProviderContainer();
      addTearDown(c.dispose);
      await tester.runAsync(() => loadSettings(c));
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: c,
          child: MaterialApp(
            home: Builder(
              builder: (context) => TextButton(
                onPressed: () => showExportDialog(
                  context,
                  tasks: [for (final doc in docs) ExportTask(path: 'a.jpg', document: doc, filename: 'a.jpg')],
                  initialFormat: ExportFormat.png,
                  initialQuality: 90,
                  initialTemplate: '{name}',
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      return c;
    }

    testWidgets('uses the last speed of this device; adds up a batch and leaves out photos without super-resolution', (tester) async {
      await open(tester, [sr], pace: 60e6 * 8.5 / pixels);
      expect(find.text('超分辨率预计需要约 9 分钟'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await open(tester, [sr, plain, null, sr], pace: 60e6 * 75 / pixels);
      expect(find.text('超分辨率预计需要约 2.5 小时'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await open(tester, [plain, null], pace: 100);
      expect(find.textContaining('超分'), findsNothing);
    });

    testWidgets('the part that is cropped away does not count', (tester) async {
      final half = sr.copyWith(geometry: sr.geometry.copyWith(crop: const CropBox(width: 0.5)));
      await open(tester, [half], pace: 60e6 * 60 / pixels);
      expect(find.text('超分辨率预计需要约 30 分钟'), findsOneWidget);
    });

    testWidgets('not measured yet: measures a small piece first and stores the result; says nothing if it cannot measure', (tester) async {
      final c = await open(tester, [sr]);
      expect(find.text('正在估算超分辨率用时…'), findsOneWidget);
      SrService.instance.pace.value = 60e6 * 5.5 / pixels;
      addTearDown(() => SrService.instance.pace.value = null);
      await tester.pump();
      await tester.pump();
      expect(find.text('超分辨率预计需要约 6 分钟'), findsOneWidget);
      expect(c.read(srPaceProvider), SrService.instance.pace.value);
      await tester.pumpWidget(const SizedBox());

      // There is no model here.
      await open(tester, [sr]);
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.textContaining('超分'), findsNothing);
    });
  });
}
