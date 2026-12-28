// The page on Android that picks photos: from the albums of the phone or from a folder. It lists only what the import
// mode would import and says how many are not listed, so the number on the button is the number of photos added.
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lightkiln/core/models/tethered_shot.dart';
import 'package:lightkiln/screens/photo_picker_screen.dart';
import 'package:lightkiln/state/photos/android_photo_library.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/state/stored_setting.dart';
import 'package:lightkiln/widgets/app/file_name_text.dart';
import 'package:lightkiln/widgets/photos/album_card.dart';
import 'package:lightkiln/widgets/photos/photo_picture.dart';
import 'package:lightkiln/widgets/photos/photo_tray.dart';
import 'package:lightkiln/widgets/photos/thumbnail_loader.dart';
import 'package:path/path.dart' as p;
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/fake_permissions.dart';
import '../helpers/fake_photo_index.dart';
import '../helpers/log_lines.dart';
import '../helpers/temp_dir.dart';
import '../helpers/translations.dart';

/// A phone with photos in folders of a temporary directory.
class _Phone {
  _Phone(this.tester) {
    permissions.status[Permission.manageExternalStorage] = PermissionStatus.granted;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_picker, (_) async => picked);
    addTearDown(() => messenger.setMockMethodCallHandler(_picker, null));
    index = FakePhotoIndex(
      () => [
        for (final photo in _photos)
          if (File(photo.path).existsSync()) photo,
      ]..sort((a, b) => b.time.compareTo(a.time)),
    );
  }

  static const _picker = MethodChannel('miguelruivo.flutter.plugins.filepicker');
  static final _jpeg = img.encodeJpg(img.Image(width: 640, height: 480));
  static final _tall = img.encodeJpg(img.Image(width: 480, height: 640));

  final WidgetTester tester;
  final permissions = FakePermissions();
  final dir = Directory.systemTemp.createTempSync('lightkiln_photo_picker_');
  final _photos = <IndexedPhoto>[];

  late final FakePhotoIndex index;

  /// The folder that the user picks.
  String? picked;

  String at(String name) => p.joinAll([dir.path, ...name.split('/')]);

  /// Adds the photo [name], taken [days] ago, later than the last one added for that day. Without [sized] the index
  /// does not know its size.
  void add(String name, {int days = 0, bool sized = true, bool tall = false}) {
    final path = at(name), now = DateTime.now();
    File(path)
      ..createSync(recursive: true)
      ..writeAsBytesSync(tall ? _tall : _jpeg);
    final time = DateTime(now.year, now.month, now.day - days).millisecondsSinceEpoch + _photos.length * 1000;
    _photos.add((path: path, time: time, width: sized ? 640 : 0, height: sized ? 480 : 0));
  }
}

/// Tells the size of a photo that is not in the index only after [gate].
class _LateSizes extends AndroidPhotoLibrary {
  _LateSizes(super.mode, this.gate);
  final Future<void> gate;

  @override
  Future<double?> ratio(LibraryPhoto photo) => gate.then((_) => super.ratio(photo));
}

/// Cannot read the next folder, which it reports only when [lost] completes.
class _LosesFolder extends AndroidPhotoLibrary {
  _LosesFolder(super.mode);
  Completer<void>? lost;

  @override
  Future<PhotoAlbum> folder(String path) async {
    final lost = this.lost;
    if (lost == null) return super.folder(path);
    this.lost = null;
    await lost.future;
    throw FileSystemException('gone', path);
  }
}

/// Takes until [saved] to write a new value, if that is set.
class _SlowSetting extends StoredSetting<String> {
  _SlowSetting() : super('photo_source', '');
  Completer<void>? saved;

  @override
  Future<void> set(String v) async {
    state = v;
    await saved?.future;
  }
}

void main() {
  late _Phone phone;
  late ProviderContainer container;

  /// What the page returns.
  late Future<List<String>?> result;

  setUp(() {
    loadTranslations('zh-CN');
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    container = ProviderContainer();
  });
  tearDown(() => container.dispose());

  void testPage(String description, Future<void> Function(WidgetTester tester) body) =>
      testWidgets(description, (tester) async {
        phone = _Phone(tester);
        await body(tester);
        expect(await deleteTempDirIn(tester, phone.dir), isTrue);
      });

  /// Reading and decoding run on the real clock and the frames on the fake clock, so they take turns until [done].
  Future<void> waitFor(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(done(), isTrue);
  }

  bool shows(String text) => find.text(text).evaluate().isNotEmpty;

  Future<void> open(WidgetTester tester, {bool Function()? until, Size size = const Size(400, 800)}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    final nav = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(navigatorKey: nav, home: const SizedBox()),
      ),
    );
    result = pickPhotos(nav.currentState!);
    await tester.pump();
    await waitFor(tester, until ?? () => find.byType(RefreshIndicator).evaluate().isNotEmpty);
    await tester.pump(const Duration(seconds: 1));
  }

  /// The cell of a photo. The bar with the choice shows it too.
  Finder photo(String name) => find.byWidgetPredicate((w) => w is Semantics && w.key == ValueKey(phone.at(name)));

  /// The circle that chooses all photos of [day].
  Finder circle(String day) => find.byWidgetPredicate((w) => w is Semantics && w.properties.label == day);

  /// The names of [paths] with their folder.
  List<String> names(Iterable<String> paths) => [
    for (final path in paths) p.relative(path, from: phone.dir.path).replaceAll(r'\', '/'),
  ];

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.tap(finder);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  }

  Future<List<String>> import(WidgetTester tester, int count) async {
    await tap(tester, find.text('导入 $count 张'));
    await tester.pumpAndSettle();
    return names((await result)!);
  }

  testPage('photos by day; a day chooses all its photos, and they are imported oldest first', (tester) async {
    for (final name in ['Lumix/1.RW2', 'Trip/2.jpg', 'Lumix/3.RW2']) {
      phone.add(name);
    }
    phone
      ..add('Trip/4.jpg', days: 1)
      ..add('Trip/5.jpg', days: 1);
    await open(tester);
    expect([
      for (final text in ['最近照片', '今天  3 张', '昨天  2 张']) shows(text),
    ], everyElement(isTrue));
    expect(find.textContaining('导入'), findsNothing);

    await tap(tester, photo('Trip/5.jpg'));
    await tap(tester, circle('今天'));
    expect(shows('导入 4 张'), isTrue);
    await tap(tester, circle('今天'));
    expect(shows('导入 1 张'), isTrue);
    await tap(tester, photo('Trip/2.jpg'));
    await tap(tester, circle('今天'));
    await tap(tester, photo('Trip/4.jpg'));
    final shown = find.descendant(of: find.byType(PhotoTray), matching: find.byType(PhotoPicture));
    expect(
      names([for (final picture in tester.widgetList<PhotoPicture>(shown)) picture.photo.path!]),
      ['Trip/2.jpg', 'Lumix/1.RW2', 'Lumix/3.RW2', 'Trip/4.jpg'],
      reason: 'the last ones, as there is no space for all',
    );
    expect(await import(tester, 5), ['Trip/5.jpg', 'Trip/2.jpg', 'Lumix/1.RW2', 'Lumix/3.RW2', 'Trip/4.jpg']);
  });

  testPage('albums: the choice stays when another one is opened; the last one opens again', (tester) async {
    phone
      ..add('Trip/1.jpg')
      ..add('Lumix/2.RW2')
      ..add('Trip/3.jpg');
    await open(tester);
    expect(find.text('全选'), findsNothing, reason: 'nobody imports all photos of the phone');
    await tap(tester, photo('Lumix/2.RW2'));

    await tap(tester, find.text('最近照片'));
    expect(shows('Lumix'), isTrue);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect((shows('Lumix'), shows('最近照片')), (false, true), reason: 'back only closes the list');

    await tap(tester, find.text('最近照片'));
    await tap(tester, find.text('Trip'));
    expect((shows('最近照片'), shows('Trip')), (false, true));
    expect([photo('Trip/1.jpg'), photo('Trip/3.jpg')], everyElement(findsOneWidget));
    expect(photo('Lumix/2.RW2'), findsNothing);
    await tap(tester, find.text('全选'));
    expect(shows('取消全选'), isTrue);
    expect(await import(tester, 3), ['Lumix/2.RW2', 'Trip/1.jpg', 'Trip/3.jpg']);

    await open(tester);
    expect(shows('Trip'), isTrue);
    expect(photo('Lumix/2.RW2'), findsNothing);
    expect(find.textContaining('导入'), findsNothing);
  });

  /// The names below the photos of a folder, in their order.
  List<String> captions(WidgetTester tester) => [
    for (final text in tester.widgetList<FileNameText>(find.byType(FileNameText))) text.name,
  ];

  const folder = ['b.arw', 'a.jpg', 'B.JPG', 'a.arw', 'b.png', 'c.jpg', 'd.tif'];
  for (final (mode, listed, note) in const [
    (ImportMode.rawPriority, ['a.arw', 'b.arw', 'c.jpg', 'd.tif'], '未列出 3 张与 RAW 同名的照片'),
    (ImportMode.rawOnly, ['a.arw', 'b.arw'], '导入模式为「仅 RAW」，未列出 5 张照片'),
    (ImportMode.all, ['a.arw', 'a.jpg', 'b.arw', 'B.JPG', 'b.png', 'c.jpg', 'd.tif'], null),
  ]) {
    testPage('folder, ${mode.name}: lists only what would be imported, by name, and says what is missing', (
      tester,
    ) async {
      phone
        ..add('Trip/1.jpg')
        ..picked = phone.at('Card');
      for (final name in folder) {
        File(phone.at('Card/$name'))
          ..createSync(recursive: true)
          ..writeAsBytesSync([0, 1, 2, 3]);
      }
      File(phone.at('Card/notes.txt')).createSync();
      await tester.runAsync(() => container.read(importModeProvider.notifier).set(mode));
      await open(tester);
      await tap(tester, find.text('最近照片'));
      expect(find.byType(AlbumCard), findsOneWidget);
      final lines = await logLines(() async {
        await tester.tap(find.byIcon(Icons.folder_open));
        await waitFor(tester, () => shows('Card'));
      });
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(AlbumCard), findsNothing, reason: 'it would cover the folder');
      // Case does not matter for the order, nor does it for photos of the same name.
      expect(captions(tester).map((name) => name.toLowerCase()), [for (final name in listed) name.toLowerCase()]);
      final left = folder.length - listed.length;
      final why = {ImportMode.rawPriority: ', left out: $left rawTwin', ImportMode.rawOnly: ', left out: $left notRaw'};
      expect(lines, contains('[Import] folder: ${listed.length} photos${why[mode] ?? ''}'));
      expect(find.textContaining('未列出'), note == null ? findsNothing : findsOneWidget);
      if (note != null) expect(shows(note), isTrue);
      expect(find.textContaining('今天'), findsNothing, reason: 'days have no place between names');

      await tap(tester, find.text('全选'));
      await tap(tester, find.text('导入 ${listed.length} 张'));
      final paths = (await result)!;
      await tester.runAsync(() => container.read(shotsNotifierProvider.notifier).addFiles(paths));
      expect(container.read(shotsNotifierProvider), hasLength(listed.length));
      expect(importSkips(paths, mode), isEmpty, reason: 'already said on the page, so not repeated after the import');
    });
  }

  testPage('a folder opens again; when it is gone, all photos are shown and a message says so', (tester) async {
    phone
      ..add('Trip/1.jpg')
      ..picked = phone.at('Card');
    File(phone.at('Card/a.jpg')).createSync(recursive: true);
    await open(tester);
    await tester.tap(find.byIcon(Icons.folder_open));
    await waitFor(tester, () => shows('Card'));
    await open(tester);
    expect(shows('Card'), isTrue);

    expect(await deleteTempDirIn(tester, Directory(phone.picked!)), isTrue);
    final lines = await logLines(() => open(tester));
    expect((shows('最近照片'), shows('文件夹不存在或无法访问')), (true, true));
    expect(lines, contains(startsWith('[Import] cannot list the folder: PathNotFoundException')));
    expect(container.read(photoSourceProvider), '');
  });

  testPage('a folder that is picked while the last one turns out to be gone opens', (tester) async {
    final library = _LosesFolder(ImportMode.rawPriority);
    final source = _SlowSetting();
    container.dispose();
    container = ProviderContainer(
      overrides: [photoLibraryProvider.overrideWithValue(library), photoSourceProvider.overrideWith(() => source)],
    );
    phone
      ..add('Trip/1.jpg')
      ..picked = phone.at('Card');
    File(phone.at('Card/a.jpg')).createSync(recursive: true);
    File(phone.at('Other/b.jpg')).createSync(recursive: true);
    await open(tester);
    await tester.tap(find.byIcon(Icons.folder_open));
    await waitFor(tester, () => shows('Card'));

    // Back from the dialog of the system, the photos are read again. The dialog answers a moment later.
    final lost = library.lost = Completer();
    for (final state in [AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await waitFor(tester, () => library.lost == null);
    final saved = source.saved = Completer();
    phone.picked = phone.at('Other');
    await tester.tap(find.byIcon(Icons.folder_open));
    await tester.pump();
    lost.complete();
    await tester.pump();
    saved.complete();
    await waitFor(tester, () => shows('Other'));
    expect(shows('文件夹不存在或无法访问'), isFalse);
    expect(container.read(photoSourceProvider), 'folder:${phone.at('Other')}');
  });

  testPage('an album that is opened while the photos are read again stays open', (tester) async {
    phone
      ..add('Trip/1.jpg')
      ..picked = phone.at('Card');
    File(phone.at('Card/a.jpg')).createSync(recursive: true);
    await open(tester);
    await tester.tap(find.byIcon(Icons.folder_open));
    await waitFor(tester, () => shows('Card'));
    phone.add('Trip/2.jpg');
    // Nothing is read until the real clock runs.
    final read = tester.state<RefreshIndicatorState>(find.byType(RefreshIndicator)).widget.onRefresh();
    await tap(tester, find.text('Card'));
    await tap(tester, find.text('Trip'));
    expect(photo('Trip/2.jpg'), findsNothing);
    var done = false;
    unawaited(read.then((_) => done = true));
    await waitFor(tester, () => done);
    await tester.pump();
    expect((shows('Trip'), shows('Card')), (true, false));
    expect(photo('Trip/2.jpg'), findsOneWidget);
  });

  testPage('nothing to import: says so, and how many are not listed', (tester) async {
    phone.add('Trip/1.jpg');
    await tester.runAsync(() => container.read(importModeProvider.notifier).set(ImportMode.rawOnly));
    await open(tester);
    expect((shows('没有可导入的照片'), shows('导入模式为「仅 RAW」，未列出 1 张照片')), (true, true));
    phone.picked = phone.at('Trip');
    await tester.tap(find.byIcon(Icons.folder_open));
    await waitFor(tester, () => shows('Trip'));
    expect((shows('此文件夹中没有可导入的照片'), shows('导入模式为「仅 RAW」，未列出 1 张照片')), (true, true));
    expect(find.text('全选'), findsNothing);
  });

  testPage('without access to the files: says what is missing and asks when the button is tapped', (tester) async {
    phone.add('Trip/1.jpg');
    phone.permissions
      ..status.clear()
      ..answer = PermissionStatus.denied;
    await open(tester, until: () => shows('授权'));
    expect(shows('需要「所有文件访问」权限才能显示照片'), isTrue);
    expect(phone.permissions.asked, isEmpty);
    await tap(tester, find.text('授权'));
    expect((phone.permissions.asked.length, shows('授权')), (1, true));

    phone.permissions.answer = PermissionStatus.granted;
    await tester.tap(find.text('授权'));
    await waitFor(tester, () => shows('最近照片'));
    expect(photo('Trip/1.jpg'), findsOneWidget);
    expect(shows('授权'), isFalse);
  });

  testPage('the photos cannot be listed: can be tried again', (tester) async {
    phone
      ..add('Trip/1.jpg')
      ..index.error = 'no answer';
    final lines = await logLines(() => open(tester, until: () => shows('重试')));
    expect(shows('无法读取照片'), isTrue);
    expect(lines, contains(startsWith('[Import] cannot list the photos: PlatformException(photos, no answer')));
    phone.index.error = null;
    await tester.tap(find.text('重试'));
    await waitFor(tester, () => shows('最近照片'));
    expect(photo('Trip/1.jpg'), findsOneWidget);
  });

  testPage('the photos cannot be listed: a folder can still be picked', (tester) async {
    phone
      ..add('Trip/1.jpg')
      ..add('Trip/2.jpg')
      ..picked = phone.at('Trip')
      ..index.error = 'no answer';
    await open(tester, until: () => shows('重试'));
    await tester.tap(find.byIcon(Icons.folder_open));
    await waitFor(tester, () => shows('Trip'));
    expect(shows('无法读取照片'), isFalse);
    await tap(tester, find.text('Trip'));
    expect(find.byType(AlbumCard), findsNothing, reason: 'there are no albums to choose from');
    await tap(tester, find.text('全选'));
    expect(await import(tester, 2), ['Trip/1.jpg', 'Trip/2.jpg']);
    await open(tester);
    expect(shows('Trip'), isTrue, reason: 'the folder opens again');
  });

  testPage('back in the app: new photos are there, and deleted ones no longer count on the button', (tester) async {
    phone
      ..add('Old/1.jpg')
      ..add('Trip/2.jpg');
    await open(tester);
    await tap(tester, circle('今天'));
    expect(shows('导入 2 张'), isTrue);
    for (final state in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    expect(await deleteTempDirIn(tester, Directory(phone.at('Old'))), isTrue);
    phone.add('Trip/3.jpg');
    for (final state in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await waitFor(tester, () => shows('导入 1 张'));
    expect(photo('Trip/3.jpg'), findsOneWidget);
    expect(photo('Old/1.jpg'), findsNothing);
  });

  ScrollPosition position(WidgetTester tester) => tester.state<ScrollableState>(find.byType(Scrollable).first).position;

  /// The first photo below the buttons, and where its upper edge is.
  (String, double) first(WidgetTester tester) {
    final below = [
      for (final element in find.byWidgetPredicate((w) => w is Semantics && w.key is ValueKey<String>).evaluate())
        if (tester.getRect(find.byWidget(element.widget)) case final cell when cell.bottom > 64)
          (cell, (element.widget.key! as ValueKey<String>).value),
    ]..sort((a, b) => (a.$1.top * 1000 + a.$1.left).compareTo(b.$1.top * 1000 + b.$1.left));
    return (names([below.first.$2]).single, below.first.$1.top);
  }

  testPage('the photos stay in place when the phone is turned and when their size becomes known', (tester) async {
    for (var i = 100; i < 250; i++) {
      phone.add('Trip/$i.jpg', days: i ~/ 40, sized: i.isEven, tall: i % 3 == 0 && i.isOdd);
    }
    final gate = Completer<void>();
    container.dispose();
    container = ProviderContainer(
      overrides: [photoLibraryProvider.overrideWith((ref) => _LateSizes(ref.watch(importModeProvider), gate.future))],
    );
    await open(tester);
    position(tester).jumpTo(1500);
    await tester.pump();
    final (name, top) = first(tester);
    void same(String reason) =>
        expect(tester.getTopLeft(photo(name)).dy, moreOrLessEquals(top, epsilon: 0.5), reason: reason);

    final before = position(tester).maxScrollExtent;
    gate.complete();
    for (var i = 0; i < 60; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
    }
    expect(position(tester).maxScrollExtent, before, reason: 'no new rows while the photos move');
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(position(tester).maxScrollExtent, isNot(before));
    same('the sizes are known');
    for (final (size, reason) in const [(Size(800, 400), 'turned'), (Size(400, 800), 'turned back')]) {
      tester.view.physicalSize = size;
      await tester.pump();
      same(reason);
    }
    // At the very end of the wide page, too little is left to fill the tall one.
    tester.view.physicalSize = const Size(800, 400);
    await tester.pump();
    position(tester).jumpTo(position(tester).maxScrollExtent);
    await tester.pump(const Duration(seconds: 1));
    tester.view.physicalSize = const Size(400, 800);
    await tester.pumpAndSettle();
    expect(position(tester).pixels, position(tester).maxScrollExtent);

    await tap(tester, find.text('最近照片'));
    await tap(tester, find.text('Trip'));
    expect(position(tester).pixels, 0, reason: 'another album begins at the top');
  });

  testPage('says where the page is while the photos move', (tester) async {
    for (var i = 0; i < 200; i++) {
      phone.add('Trip/$i.jpg', days: i < 20 ? 0 : 400);
    }
    await open(tester);
    final old = DateUtils.addDaysToDate(DateTime.now(), -400);
    const text = DefaultMaterialLocalizations();
    final day = text.formatShortDate(old), month = text.formatMonthYear(old);
    position(tester).jumpTo(2000);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(shows(day), isTrue);

    await tester.drag(find.byIcon(Icons.unfold_more), const Offset(0, 300));
    await tester.pump();
    expect(position(tester).pixels, greaterThan(2500));
    final gesture = await tester.startGesture(tester.getCenter(find.byIcon(Icons.unfold_more)));
    await gesture.moveBy(const Offset(0, -30));
    await tester.pump();
    expect(shows(month), isTrue);
    await gesture.up();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect((shows(day), shows(month)), (false, false));
  });

  testPage('lets go of the pictures of photos that were scrolled away, and of all at the end', (tester) async {
    ThumbnailLoader.maxSpareBytes = 0;
    addTearDown(() => ThumbnailLoader.maxSpareBytes = 64 << 20);
    final decoded = <String, ui.Image>{};
    TetheredShot.debugThumbnailGate = (path, image) async => decoded[path] = image!;
    addTearDown(() => TetheredShot.debugThumbnailGate = null);
    for (var i = 0; i < 120; i++) {
      phone.add('Trip/$i.jpg');
    }
    await open(tester);
    await waitFor(tester, () => decoded.length > 15);
    final seen = {...decoded};
    expect(seen.length, lessThan(60));
    position(tester).jumpTo(position(tester).maxScrollExtent);
    await waitFor(tester, () => decoded.length > seen.length + 15);
    expect([for (final image in seen.values) image.debugDisposed], everyElement(isTrue));
    ThumbnailLoader.maxSpareBytes = 64 << 20;
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(await result, isNull);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    await tester.pump();
    expect([for (final image in decoded.values) image.debugDisposed], everyElement(isTrue));
  });
}
