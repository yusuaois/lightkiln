// 导入页的缩略图：只留看得见的那几行附近的，滚远了就放掉；不是 RAW 的标出格式
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:e4pix/core/models/tethered_shot.dart';
import 'package:e4pix/screens/folder_import_screen.dart';
import 'package:e4pix/widgets/app/format_label.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img_pkg;
import 'package:path/path.dart' as p;

import '../helpers/temp_dir.dart';

void main() {
  const count = 80;

  final photo = img_pkg.encodeJpg(img_pkg.Image(width: 640, height: 480));
  final many = {for (var i = 0; i < count; i++) '${'$i'.padLeft(3, '0')}.jpg': photo};

  /// 打开一个有 [files] 的文件夹，回它的滚动位置
  Future<ScrollPosition> open(WidgetTester tester, Map<String, List<int>> files) async {
    tester.view.physicalSize = const Size(700, 600) * tester.view.devicePixelRatio;
    addTearDown(tester.view.resetPhysicalSize);
    final dir = Directory.systemTemp.createTempSync('e4pix_folder_import_');
    addTearDown(() => deleteTempDir(dir));
    for (final MapEntry(key: name, value: bytes) in files.entries) {
      File(p.join(dir.path, name)).writeAsBytesSync(bytes);
    }
    const picker = MethodChannel('miguelruivo.flutter.plugins.filepicker');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(picker, (_) async => dir.path);
    addTearDown(() => messenger.setMockMethodCallHandler(picker, null));
    final nav = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(navigatorKey: nav, home: const SizedBox()));
    unawaited(openFolderImport(nav.currentState!));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    for (var i = 0; i < 100 && find.byType(GridView).evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    return tester.state<ScrollableState>(find.byType(Scrollable).last).position;
  }

  /// 真的读文件、解码在真的时钟里走，画面在假时钟里动：轮流来，到 [done]
  Future<void> waitFor(WidgetTester tester, bool Function() done) async {
    await tester.pump(const Duration(milliseconds: 100));
    for (var i = 0; i < 100 && !done(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(done(), isTrue);
  }

  /// 树上的格子都解完了（不在画面里的也算）
  bool loaded() => find.byType(CircularProgressIndicator, skipOffstage: false).evaluate().isEmpty;

  /// 树上现在有的图
  List<ui.Image> images(WidgetTester tester) => [
    for (final w in tester.widgetList<RawImage>(find.byType(RawImage, skipOffstage: false))) ?w.image,
  ];

  testWidgets('滚过去的格子放掉图，滚回来再解', (tester) async {
    final position = await open(tester, many);
    await waitFor(tester, loaded);
    final first = images(tester);
    expect(first, isNotEmpty);
    expect(first.length, lessThan(count));
    expect({for (final i in first) (i.width, i.height)}, {(320, 240)});

    for (final part in [0.35, 0.7, 1.0]) {
      position.jumpTo(position.maxScrollExtent * part);
      await waitFor(tester, loaded);
    }
    expect(find.text('079.jpg'), findsOneWidget);
    expect(images(tester).length, lessThanOrEqualTo(first.length + 10), reason: '看过的不越攒越多');
    expect([for (final i in first) i.debugDisposed], everyElement(isTrue));

    position.jumpTo(0);
    await waitFor(tester, loaded);
    expect(find.text('000.jpg'), findsOneWidget);
    expect(images(tester).length, first.length);
    expect([for (final i in images(tester)) i.debugDisposed], everyElement(isFalse));
  });

  testWidgets('没解完就滚过去的，解完也放掉', (tester) async {
    final decoded = <ui.Image>[];
    final release = Completer<void>();
    TetheredShot.debugThumbnailGate = (_, image) {
      decoded.add(image!);
      return release.future;
    };
    addTearDown(() => TetheredShot.debugThumbnailGate = null);
    final position = await open(tester, many);
    final tiles = find.byType(CircularProgressIndicator, skipOffstage: false).evaluate().length;
    await waitFor(tester, () => decoded.length == tiles);
    final passed = [...decoded];

    position.jumpTo(position.maxScrollExtent);
    await waitFor(tester, () => decoded.length > tiles);
    release.complete();
    await waitFor(tester, loaded);
    expect([for (final i in passed) i.debugDisposed], everyElement(isTrue));
    expect([for (final i in images(tester)) i.debugDisposed], everyElement(isFalse));
  });

  testWidgets('不是 RAW 的标出格式', (tester) async {
    await open(tester, {'a.arw': [0, 1, 2, 3], 'b.JPG': photo, 'c.png': [0, 1, 2, 3], 'd.dng': [0, 1, 2, 3]});
    await waitFor(tester, loaded);
    final shown = {
      for (final e in find.byType(FormatLabel).evaluate())
        p.basename((e.widget as FormatLabel).path): [
          for (final t in tester.widgetList<Text>(
            find.descendant(of: find.byWidget(e.widget), matching: find.byType(Text)),
          ))
            t.data,
        ],
    };
    expect(shown, {
      'a.arw': isEmpty,
      'b.JPG': ['JPG'],
      'c.png': ['PNG'],
      'd.dng': isEmpty,
    });
  });
}
