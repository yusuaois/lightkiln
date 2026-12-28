// The page that picks photos, with the photo library of iOS: folders work without the permission, the user can let the
// app see only some photos, and the photos have to be copied first.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lightkiln/screens/photo_picker_screen.dart';
import 'package:lightkiln/services/photos/photo_kit.dart';
import 'package:lightkiln/state/photos/ios_photo_library.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/temp_dir.dart';
import '../helpers/translations.dart';

/// A library whose photos have no path.
class _Library extends PhotoLibrary {
  _Library() : super(ImportMode.all);

  bool allowed = true;

  /// Whether the system can list the photos.
  bool readable = true;

  /// The photos that the app sees, and those that it will see after [changeLimited].
  List<String> names = ['a', 'b', 'c'], after = [];

  /// Gives the files.
  late StreamController<String?> copies = StreamController(onCancel: () => cancelled = true);
  bool cancelled = false;
  int asked = 0;

  @override
  bool isLimited = false;

  @override
  bool get foldersNeedAccess => false;

  @override
  Future<bool> access({bool ask = false}) async {
    if (ask) asked++;
    return allowed;
  }

  @override
  Future<void> changeLimited() async => names = after;

  @override
  Future<List<PhotoAlbum>> albums() async {
    if (!readable) throw Exception('unreadable');
    final now = DateTime.now().millisecondsSinceEpoch;
    return [
      PhotoAlbum('', '最近照片', [
        if (allowed)
          for (final name in names) LibraryPhoto(name, time: now, ratio: 1.5),
      ]),
    ];
  }

  @override
  Future<Never> thumbnail(LibraryPhoto photo, int width) => Completer<Never>().future;

  @override
  Stream<String?> files(List<LibraryPhoto> photos, {ValueChanged<double>? onProgress}) => copies.stream;
}

void main() {
  late _Library library;
  late ProviderContainer container;
  late Future<List<String>?> result;

  setUp(() {
    loadTranslations('zh-CN');
    SharedPreferences.setMockInitialValues({});
    library = _Library();
    container = ProviderContainer(overrides: [photoLibraryProvider.overrideWithValue(library)]);
    addTearDown(container.dispose);
  });

  Future<void> open(WidgetTester tester) async {
    final nav = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(navigatorKey: nav, home: const SizedBox()),
      ),
    );
    result = pickPhotos(nav.currentState!);
    await tester.pumpAndSettle();
  }

  Finder photo(String id) => find.byWidgetPredicate((w) => w is Semantics && w.key == ValueKey(id));

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.tap(finder);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  }

  testWidgets('iOS has its own library', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final library = container.read(photoLibraryProvider);
    debugDefaultTargetPlatformOverride = null;
    expect(library, isA<IosPhotoLibrary>());
  });

  testWidgets('without the permission folders still work', (tester) async {
    final dir = Directory.systemTemp.createTempSync('lightkiln_picker_ios_');
    File(p.join(dir.path, 'Trip', 'x.jpg')).createSync(recursive: true);
    const channel = MethodChannel('miguelruivo.flutter.plugins.filepicker');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => p.join(dir.path, 'Trip'));
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    library.allowed = false;
    await open(tester);
    const message = '需要「照片」权限才能显示照片';
    expect(find.text(message), findsOneWidget);
    await tap(tester, find.text('授权'));
    expect(library.asked, 1);

    await tester.tap(find.byIcon(Icons.folder_open));
    for (var i = 0; i < 100 && find.text('Trip').evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text(message), findsNothing);
    expect(find.text('x.jpg'), findsOneWidget);

    await tap(tester, find.text('Trip'));
    await tap(tester, find.text('最近照片'));
    expect(find.text(message), findsOneWidget, reason: 'the albums need the permission');
    await tester.pumpWidget(const SizedBox());
    expect(await deleteTempDirIn(tester, dir), isTrue);
  });

  testWidgets('only some photos: the user can change them, and a chosen one that is gone is not imported', (
    tester,
  ) async {
    library
      ..isLimited = true
      ..names = ['a', 'b']
      ..after = ['b', 'c'];
    await open(tester);
    expect(find.text('仅可访问部分照片'), findsOneWidget);
    await tap(tester, photo('a'));
    await tap(tester, photo('b'));
    expect(find.text('导入 2 张'), findsOneWidget);
    await tap(tester, find.text('更改'));
    expect([photo('b'), photo('c')], everyElement(findsOneWidget));
    expect(photo('a'), findsNothing);
    expect(find.text('导入 1 张'), findsOneWidget);
  });

  testWidgets('the photos cannot be read after coming back: the choice stays', (tester) async {
    await open(tester);
    await tap(tester, photo('a'));
    await tap(tester, photo('b'));
    library.readable = false;
    for (final state in [AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pumpAndSettle();
    expect(find.text('无法读取照片'), findsOneWidget);
    library.readable = true;
    await tap(tester, find.text('重试'));
    expect(photo('a'), findsOneWidget);
    expect(find.text('导入 2 张'), findsOneWidget);
  });

  testWidgets('copying: shows the photo it is at, tells how many failed, and opens the rest', (tester) async {
    await open(tester);
    expect(find.text('仅可访问部分照片'), findsNothing);
    for (final id in ['a', 'b', 'c']) {
      await tap(tester, photo(id));
    }
    await tap(tester, find.text('导入 3 张'));
    expect(find.text('正在复制照片 1/3…'), findsOneWidget);
    library.copies
      ..add('/a.jpg')
      ..add(null)
      ..add('/c.jpg');
    unawaited(library.copies.close());
    await tester.pumpAndSettle();
    expect(await result, ['/a.jpg', '/c.jpg']);
    expect(find.byType(PhotoPickerScreen), findsNothing);
  });

  testWidgets('cancelled, nothing copied or no space: the page stays with the choice', (tester) async {
    await open(tester);
    await tap(tester, photo('a'));
    final import = find.text('导入 1 张');

    await tap(tester, import);
    await tap(tester, find.text('取消'));
    expect(library.cancelled, isTrue);
    expect(import, findsOneWidget);

    library.copies = StreamController();
    await tap(tester, import);
    library.copies.add(null);
    unawaited(library.copies.close());
    await tester.pumpAndSettle();
    expect(find.text('1 张照片获取失败，请检查网络'), findsOneWidget);
    expect(import, findsOneWidget);
    ScaffoldMessenger.of(tester.element(import)).removeCurrentSnackBar();
    await tester.pump();

    library.copies = StreamController();
    await tap(tester, import);
    library.copies.addError(const PhotosDiskFullException(3 << 30, 1 << 30));
    await tester.pumpAndSettle();
    expect(find.textContaining('3.0 GB'), findsOneWidget);
    expect(import, findsOneWidget);
  });
}
