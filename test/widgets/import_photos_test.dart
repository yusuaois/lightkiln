// Importing chosen photos. Tests run on a desktop, so they use the path with the file picker. The
// buttons in several places do the same. When some files are not imported, it says how many and
// why.
import 'dart:async';
import 'dart:io';

import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/preview/preview_area.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/develop_harness.dart';
import '../helpers/temp_dir.dart';
import '../helpers/translations.dart';

class _Image extends ImageNotifier {
  _Image(this.error);
  final Object? error;

  @override
  Future<DecodedImageState?> build() async => error == null ? null : throw error!;

  void clear() => state = const AsyncData(null);
}

void main() {
  setUp(() => loadTranslations('zh-CN'));

  /// The file picker returns [paths], where null is cancel. The choice is made only after [until].
  void pick(WidgetTester tester, List<String>? paths, {Future<void>? until}) {
    const picker = MethodChannel('miguelruivo.flutter.plugins.filepicker');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      picker,
      (_) async {
        await until;
        return paths == null
            ? null
            : [
                for (final path in paths) {'path': path, 'name': p.basename(path), 'size': 4},
              ];
      },
    );
    addTearDown(() => messenger.setMockMethodCallHandler(picker, null));
  }

  /// Taps [button] and waits until the import has read everything.
  Future<void> tapImport(WidgetTester tester, Finder button) async {
    await tester.tap(button);
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  List<String> listed(ProviderContainer c) => [for (final s in c.read(shotsNotifierProvider)) s.filename];

  for (final (name, size) in const [('horizontal', Size(1400, 900)), ('vertical', Size(420, 900))]) {
    testWidgets('button in the $name layout: adds the chosen photos to the list, and nothing changes on cancel', (tester) async {
      final h = await DevelopHarness.pump(tester, size: size);
      final button = find.byIcon(Icons.add_photo_alternate_outlined);
      pick(tester, null);
      await tapImport(tester, button);
      expect(listed(h.c), ['a.jpg', 'b.jpg']);
      final more = [for (final name in ['c.arw', 'd.png']) p.join(p.dirname(h.a), name)];
      for (final path in more) {
        File(path).writeAsBytesSync([0, 1, 2, 3]);
      }
      pick(tester, more);
      await tapImport(tester, button);
      expect(listed(h.c), ['a.jpg', 'b.jpg', 'c.arw', 'd.png']);
      await h.finish();
    });
  }

  /// A page with only the preview area: without a photo, or with one that cannot be opened
  /// ([error]). [files] are the files in the folder.
  Future<(ProviderContainer, String Function(String name))> preview(
    WidgetTester tester, {
    Object? error,
    List<String> files = const [],
    ImportMode mode = ImportMode.rawPriority,
  }) async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false, 'import_mode': mode.name});
    final dir = Directory.systemTemp.createTempSync('e4pix_import_button_');
    addTearDown(() => deleteTempDir(dir));
    String at(String name) => p.join(dir.path, name);
    for (final name in files) {
      File(at(name)).writeAsBytesSync([0, 1, 2, 3]);
    }
    final c = ProviderContainer(overrides: [imageNotifierProvider.overrideWith(() => _Image(error))]);
    addTearDown(c.dispose);
    c.read(importModeProvider);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: Scaffold(body: PreviewArea())),
      ),
    );
    await tester.pump();
    await tester.pump();
    return (c, at);
  }

  testWidgets('start page: the picture stands still when the supported formats fit on one line, and scrolls when they do not', (tester) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.view.physicalSize = const Size(1400, 900);
    await preview(tester);
    expect(tester.binding.hasScheduledFrame, isFalse);
    tester.view.physicalSize = const Size(420, 900);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    final line = find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable));
    expect(tester.state<ScrollableState>(line).position.pixels, closeTo(30, 1));
    tester.view.physicalSize = const Size(1400, 900);
    await tester.pump();
    await tester.pump();
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  for (final (name, error) in [('start page', null), ('message for a photo that cannot be opened', StateError('cannot open'))]) {
    testWidgets('button on the $name', (tester) async {
      final (c, at) = await preview(tester, error: error, files: ['a.jpg']);
      pick(tester, [at('a.jpg')]);
      await tapImport(tester, find.byIcon(Icons.folder_open));
      expect(listed(c), ['a.jpg']);
      expect(find.byType(SnackBar), findsNothing);
    });
  }

  for (final (name, mode, picked, added, notice) in const [
    (
      'RAW first, same name as a RAW',
      ImportMode.rawPriority,
      ['a.arw', 'a.JPG', 'b.jpg'],
      ['a.arw', 'b.jpg'],
      '已跳过 1 张与 RAW 同名的照片',
    ),
    ('RAW only, other files', ImportMode.rawOnly, ['a.arw', 'a.jpg', 'b.png'], ['a.arw'], '导入模式为「仅 RAW」，已跳过 2 张照片'),
    ('RAW only, without any RAW', ImportMode.rawOnly, ['b.png'], <String>[], '导入模式为「仅 RAW」，已跳过 1 张照片'),
    ('formats that cannot be opened', ImportMode.all, ['a.heic', 'b.mov', 'c.jpg'], ['c.jpg'], '已跳过 2 个无法打开的文件'),
    (
      'both reasons',
      ImportMode.rawPriority,
      ['a.heic', 'b.arw', 'b.jpg'],
      ['b.arw'],
      '已跳过 1 张与 RAW 同名的照片\n已跳过 1 个无法打开的文件',
    ),
    ('everything imported', ImportMode.all, ['a.arw', 'a.jpg', 'b.tif'], ['a.arw', 'a.jpg', 'b.tif'], null),
    (
      'whole folder selected, edit files do not count',
      ImportMode.all,
      ['a.arw', 'a.arw.e4pix.json', 'a.arw.e4pix.json.v1.bak', 'a.XMP'],
      ['a.arw'],
      null,
    ),
  ]) {
    testWidgets('not imported: $name', (tester) async {
      final (c, at) = await preview(tester, files: picked, mode: mode);
      pick(tester, [for (final name in picked) at(name)]);
      await tapImport(tester, find.byIcon(Icons.folder_open));
      expect(listed(c), added);
      expect(find.byType(SnackBar), notice == null ? findsNothing : findsOneWidget);
      if (notice != null) expect(find.text(notice), findsOneWidget);
    });
  }

  testWidgets('not imported: files already in the list do not count', (tester) async {
    final (c, at) = await preview(tester, files: ['a.arw', 'a.jpg']);
    await tester.runAsync(() => c.read(shotsNotifierProvider.notifier).addFiles([at('a.jpg')]));
    pick(tester, [at('a.arw'), at('a.jpg')]);
    await tapImport(tester, find.byIcon(Icons.folder_open));
    expect(listed(c), ['a.jpg', 'a.arw']);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('the area with the button is replaced while files are being chosen: still imports and still says what was left out', (tester) async {
    final (c, at) = await preview(tester, error: StateError('cannot open'), files: ['a.arw', 'a.jpg']);
    expect(find.byIcon(Icons.warning_amber_rounded), findsOneWidget);
    final chosen = Completer<void>();
    pick(tester, [at('a.arw'), at('a.jpg')], until: chosen.future);
    await tester.tap(find.byIcon(Icons.folder_open));
    await tester.pump();
    (c.read(imageNotifierProvider.notifier) as _Image).clear();
    await tester.pump();
    expect(find.byIcon(Icons.warning_amber_rounded), findsNothing);
    chosen.complete();
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(listed(c), ['a.arw']);
    expect(find.text('已跳过 1 张与 RAW 同名的照片'), findsOneWidget);
  });
}
