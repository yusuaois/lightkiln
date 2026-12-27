// 导出这一路：记住上次的格式和文件夹；有没导出的说一声，带「查看」；提示到时间自己收起
import 'dart:io';

import 'package:e4pix/core/models/watermark_config.dart';
import 'package:e4pix/render/export/exporter.dart';
import 'package:e4pix/services/notifications/export_notification_service.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/export/export_queue_panel.dart';
import 'package:file_picker/file_picker.dart';
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/develop_harness.dart';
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

void main() {
  late _Picker picker;
  setUp(() {
    loadTranslations('zh-CN');
    final before = FilePickerPlatform.instance;
    FilePickerPlatform.instance = picker = _Picker();
    addTearDown(() => FilePickerPlatform.instance = before);
    ExportNotificationService.debugShow = (_, _) {};
    addTearDown(() => ExportNotificationService.debugShow = null);
  });

  /// 打开导出对话框，选 [format]（null：不动），按「导出」
  Future<void> export(WidgetTester tester, DevelopHarness h, {String? format}) async {
    await tester.tap(find.byIcon(Icons.ios_share_rounded).first);
    await h.settle();
    if (format != null) await tester.tap(find.text(format));
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, '导出'));
    // 问文件夹在不在、入队、失败都在真的时钟里
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets('记住上次的格式和文件夹；文件夹没有了就不从它开始', (tester) async {
    final h = await DevelopHarness.pump(tester);
    final out = Directory.systemTemp.createTempSync('e4pix_out_');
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

  testWidgets('开着水印：设置和界面的语言一起排进去', (tester) async {
    // 界面是英文，系统不是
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

  /// 前一条提示（加进了队列）收起之后才轮到它
  Future<void> failed(WidgetTester tester) async {
    for (var i = 0; i < 60 && find.text('1 张照片未能导出').evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('1 张照片未能导出'), findsOneWidget);
  }

  testWidgets('没有导出的说一声，「查看」打开队列；过一会儿自己收起', (tester) async {
    final h = await DevelopHarness.pump(tester);
    picker.folder = Directory.systemTemp.path;
    // 照片是坏的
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
}
