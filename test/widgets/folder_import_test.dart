// The page on Android that imports from a folder. It keeps thumbnails only near the visible rows
// and lets go of those scrolled far away. Files that are not RAW are labeled with their format. It
// lists only what the import mode would import and says how many are not listed, so the number on
// the button is the number of photos added.
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:lightkiln/core/models/tethered_shot.dart';
import 'package:lightkiln/screens/folder_import_screen.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/app/file_name_text.dart';
import 'package:lightkiln/widgets/app/format_label.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img_pkg;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/log_lines.dart';
import '../helpers/temp_dir.dart';
import '../helpers/translations.dart';

void main() {
  setUp(() => loadTranslations('zh-CN'));

  const count = 80;

  final photo = img_pkg.encodeJpg(img_pkg.Image(width: 640, height: 480));
  final many = {for (var i = 0; i < count; i++) '${'$i'.padLeft(3, '0')}.jpg': photo};

  late Directory dir;

  /// What the page returns after the import button is pressed.
  late Future<List<String>?> picked;

  /// Opens a folder with [files] and returns its scroll position.
  Future<ScrollPosition> open(
    WidgetTester tester,
    Map<String, List<int>> files, {
    ImportMode mode = ImportMode.all,
  }) async {
    tester.view.physicalSize = const Size(700, 600) * tester.view.devicePixelRatio;
    addTearDown(tester.view.resetPhysicalSize);
    dir = Directory.systemTemp.createTempSync('lightkiln_folder_import_');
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
    picked = openFolderImport(nav.currentState!, mode);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    for (var i = 0; i < 100 && find.byType(RefreshIndicator).evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    return tester.state<ScrollableState>(find.byType(Scrollable).last).position;
  }

  /// Reading and decoding run on the real clock and the frames on the fake clock, so they take
  /// turns until [done].
  Future<void> waitFor(WidgetTester tester, bool Function() done) async {
    await tester.pump(const Duration(milliseconds: 100));
    for (var i = 0; i < 100 && !done(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(done(), isTrue);
  }

  /// All cells in the tree are decoded, also those off screen.
  bool loaded() => find.byType(CircularProgressIndicator, skipOffstage: false).evaluate().isEmpty;

  /// The images in the tree now.
  List<ui.Image> images(WidgetTester tester) => [
    for (final w in tester.widgetList<RawImage>(find.byType(RawImage, skipOffstage: false))) ?w.image,
  ];

  testWidgets('cells scrolled away let go of their image and decode it again when scrolled back', (tester) async {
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
    expect(images(tester).length, lessThanOrEqualTo(first.length + 10), reason: 'seen images do not pile up');
    expect([for (final i in first) i.debugDisposed], everyElement(isTrue));

    position.jumpTo(0);
    await waitFor(tester, loaded);
    expect(find.text('000.jpg'), findsOneWidget);
    expect(images(tester).length, first.length);
    expect([for (final i in images(tester)) i.debugDisposed], everyElement(isFalse));
  });

  testWidgets('images scrolled away before they are decoded are let go afterwards too', (tester) async {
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

  testWidgets('files that are not RAW are labeled with their format', (tester) async {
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

  /// The file names on the cells, in their order.
  List<String> names(WidgetTester tester) => [
    for (final w in tester.widgetList<FileNameText>(find.byType(FileNameText))) w.name,
  ];

  /// Fake photos: only the list matters, not the image.
  Map<String, List<int>> fake(List<String> names) => {for (final name in names) name: const [0, 1, 2, 3]};

  const folder = ['a.arw', 'a.arw.lightkiln.json', 'a.jpg', 'b.arw', 'b.JPG', 'b.png', 'c.jpg', 'd.tif', '说明.txt'];
  for (final (mode, listed, note) in const [
    (ImportMode.rawPriority, ['a.arw', 'b.arw', 'c.jpg', 'd.tif'], '未列出 3 张与 RAW 同名的照片'),
    (ImportMode.rawOnly, ['a.arw', 'b.arw'], '导入模式为「仅 RAW」，未列出 5 张照片'),
    (ImportMode.all, ['a.arw', 'a.jpg', 'b.arw', 'b.JPG', 'b.png', 'c.jpg', 'd.tif'], null),
  ]) {
    testWidgets('${mode.name}: lists only what would be imported; importing all of it adds the number of photos on the button', (tester) async {
      final lines = await logLines(() async {
        await open(tester, fake(folder), mode: mode);
        await waitFor(tester, loaded);
      });
      expect(names(tester), listed);
      expect(lines, contains('[Import] folder of 9 files: 7 photos, ${7 - listed.length} left out by ${mode.name}'));
      expect(find.textContaining('同名'), note?.contains('同名') ?? false ? findsOneWidget : findsNothing);
      expect(find.textContaining('未列出'), note?.contains('未列出') ?? false ? findsOneWidget : findsNothing);
      if (note != null) expect(find.text(note), findsOneWidget);

      await tester.tap(find.text('全选'));
      await tester.pump();
      await tester.tap(find.text('导入 ${listed.length} 张'));
      await tester.pumpAndSettle();
      final paths = (await picked)!;
      SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
      final c = ProviderContainer();
      addTearDown(c.dispose);
      await tester.runAsync(() async {
        await c.read(importModeProvider.notifier).set(mode);
        await c.read(shotsNotifierProvider.notifier).addFiles(paths);
      });
      expect([for (final s in c.read(shotsNotifierProvider)) s.filename], listed);
      expect(importSkips(paths, mode), isEmpty, reason: 'already said on the page, so not repeated after the import');
    });
  }

  testWidgets('nothing can be imported: says so, and how many are not listed', (tester) async {
    await open(tester, fake(['a.jpg', 'b.png']), mode: ImportMode.rawOnly);
    expect(find.text('此文件夹中没有可导入的照片'), findsOneWidget);
    expect(find.text('导入模式为「仅 RAW」，未列出 2 张照片'), findsOneWidget);
    expect(find.text('全选'), findsNothing);
  });

  Future<void> refresh(WidgetTester tester) async {
    var done = false;
    unawaited(tester.state<RefreshIndicatorState>(find.byType(RefreshIndicator)).show().then((_) => done = true));
    await waitFor(tester, () => done);
    await tester.pump(const Duration(seconds: 1));
  }

  testWidgets('pull to refresh: files that are gone no longer count on the button; a folder that cannot be read for a moment recovers once it can', (tester) async {
    await open(tester, fake(['a.arw', 'b.arw', 'c.arw', 'c.jpg']), mode: ImportMode.rawPriority);
    await waitFor(tester, loaded);
    await tester.tap(find.text('全选'));
    await tester.pump();
    expect(find.text('导入 3 张'), findsOneWidget);

    File(p.join(dir.path, 'b.arw')).deleteSync();
    await refresh(tester);
    expect(names(tester), ['a.arw', 'c.arw']);
    expect(find.text('导入 2 张'), findsOneWidget);
    expect(find.text('取消全选'), findsOneWidget);

    final away = dir.renameSync('${dir.path}_away');
    expect(await logLines(() => refresh(tester)), contains('[Import] the folder is gone'));
    expect(find.text('文件夹不存在或无法访问'), findsOneWidget);
    expect(find.textContaining('同名'), findsNothing);
    away.renameSync(dir.path);
    await refresh(tester);
    expect(find.text('文件夹不存在或无法访问'), findsNothing);
    expect(names(tester), ['a.arw', 'c.arw']);
    expect(find.text('未列出 1 张与 RAW 同名的照片'), findsOneWidget);
  });

  testWidgets('one more line of notes after a pull to refresh: the list stays where it was', (tester) async {
    final position = await open(tester, many, mode: ImportMode.rawPriority);
    await waitFor(tester, loaded);
    expect(find.textContaining('同名'), findsNothing);
    position.jumpTo(300);
    File(p.join(dir.path, '000.arw')).writeAsBytesSync([0, 1, 2, 3]);
    await refresh(tester);
    expect(find.text('未列出 1 张与 RAW 同名的照片'), findsOneWidget);
    expect(tester.state<ScrollableState>(find.byType(Scrollable).last).position.pixels, 300);
  });
}
