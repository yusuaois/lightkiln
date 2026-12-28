// The photo library of iOS: grouping what the system lists, thumbnails, and copying the chosen photos into the folder
// of the app.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:lightkiln/services/photos/photo_kit.dart';
import 'package:lightkiln/state/photos/ios_photo_library.dart';
import 'package:lightkiln/state/photos/photo_library.dart';
import 'package:lightkiln/state/tether/tether_state.dart';

import 'helpers/fake_permissions.dart';
import 'helpers/log_lines.dart';
import 'helpers/translations.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('lightkiln/photo_library');
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  const screenLock = MethodChannel('lightkiln/screen_lock');
  late Map<String, FutureOr<Object?> Function(Map<Object?, Object?> arguments)> answers;
  late List<String> calls;
  late Directory documents;

  setUp(() {
    loadTranslations('zh-CN');
    documents = Directory.systemTemp.createTempSync('lightkiln_library_');
    calls = [];
    answers = {'copied': (_) => <String>[], 'space': (_) => 1 << 40, 'cancel': (_) => null};
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    messenger.setMockMethodCallHandler(paths, (_) async => documents.path);
    messenger.setMockMethodCallHandler(screenLock, (_) async => null);
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return answers[call.method]!(call.arguments as Map? ?? const {});
    });
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      messenger.setMockMethodCallHandler(paths, null);
      messenger.setMockMethodCallHandler(screenLock, null);
      messenger.setMockMethodCallHandler(channel, null);
      documents.deleteSync(recursive: true);
    });
  });

  /// A library with [photos], each with its name, the time and whether it has a RAW file.
  void library(List<(String, int, bool)> photos, [Map<String, List<int>> albums = const {}]) =>
      answers['list'] = (_) => {
        'ids': [for (final (i, _) in photos.indexed) 'id$i'].join('\u0000'),
        'names': [for (final (name, _, _) in photos) name].join('\u0000'),
        'times': Int64List.fromList([for (final (_, time, _) in photos) time]),
        'widths': Int32List.fromList(List.filled(photos.length, 6000)),
        'heights': Int32List.fromList(List.filled(photos.length, 4000)),
        'raw': Uint8List.fromList([for (final (_, _, raw) in photos) raw ? 1 : 0]),
        'albums': [
          for (final MapEntry(key: name, value: photos) in albums.entries)
            {'id': 'album $name', 'name': name, 'photos': Int32List.fromList(photos)},
        ],
      };

  Map<String, List<String>> ids(List<PhotoAlbum> albums) => {
    for (final album in albums) album.name: [for (final photo in album.photos) photo.id],
  };

  test('all photos, then the albums with the newest photos first; empty albums and animations are left out', () async {
    library(
      [('IMG_4.HEIC', 40, false), ('IMG_3.DNG', 30, true), ('a.gif', 20, false), ('', 10, false)],
      {
        'old': [3],
        'new': [0, 1, 2],
        'animated': [2],
      },
    );
    final albums = await IosPhotoLibrary(ImportMode.all).albums();
    expect(ids(albums), {
      '最近照片': ['id0', 'id1', 'id3'],
      'new': ['id0', 'id1'],
      'old': ['id3'],
    });
    expect([for (final photo in albums.first.photos) photo.format], ['HEIC', null, null]);
    final first = albums.first.photos.first;
    expect((albums.first.id, first.path, first.time, first.ratio), ('', null, 40, 1.5));
    expect(albums.first.skipped, isEmpty);
  });

  test('only RAW: a pair with a JPG has a RAW file too, the rest is counted', () async {
    library(
      [('IMG_2.JPG', 2, true), ('IMG_1.JPG', 1, false)],
      {
        'mixed': [0, 1],
        'none': [1],
      },
    );
    final albums = await IosPhotoLibrary(ImportMode.rawOnly).albums();
    expect(ids(albums), {
      '最近照片': ['id0'],
      'mixed': ['id0'],
    });
    expect(
      [for (final album in albums) album.skipped],
      [
        {ImportSkip.notRaw: 1},
        {ImportSkip.notRaw: 1},
      ],
    );
  });

  test('an empty library has one empty album', () async {
    library([]);
    expect(ids(await IosPhotoLibrary(ImportMode.all).albums()), {'最近照片': <String>[]});
  });

  test('access: some photos are enough; after a refusal only the settings help', () async {
    final permissions = FakePermissions();
    final library = IosPhotoLibrary(ImportMode.all);
    Future<bool> access(String answer, {bool ask = false}) {
      answers['access'] = (_) => answer;
      return library.access(ask: ask);
    }

    expect(await access('some'), isTrue);
    expect(library.isLimited, isTrue);
    expect(await access('all'), isTrue);
    expect(library.isLimited, isFalse);
    expect(await access('none'), isFalse);
    expect(library.isLimited, isFalse);
    expect(permissions.settings, 0);
    expect(await access('none', ask: true), isFalse);
    expect(permissions.settings, 1);
  });

  testWidgets('no answer from the system: gives up after a while, and the next photo works', (tester) async {
    debugDefaultTargetPlatformOverride = null;
    answers['thumbnail'] = (_) => Completer<Object?>().future;
    final thumbnail = PhotoKit.thumbnail('id0', 300, quick: false);
    await tester.pump(const Duration(seconds: 20));
    expect(await thumbnail, isNull);

    final stuck = Completer<Object?>();
    answers['copy'] = (_) => stuck.future;
    answers['cancel'] = (_) => stuck.completeError(PlatformException(code: 'photos', message: 'cancelled'));
    String? path = 'not yet';
    final lines = await logLines(() async {
      final copy = PhotoKit.copy('id0', '/Photos').then((copy) => path = copy?.path);
      await tester.pump(const Duration(seconds: 59));
      // Data arrives, so it may take longer.
      await messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(const MethodCall('progress')),
        (_) {},
      );
      await tester.pump(const Duration(seconds: 59));
      expect(calls, isNot(contains('cancel')));
      await tester.pump(const Duration(seconds: 1));
      await copy;
    });
    expect(path, isNull);
    expect(lines, ['[Import] cannot copy a photo from the library: nothing arrived for 60 s']);

    answers['copy'] = (_) => ['/Photos/IMG_1.DNG', true];
    expect((await PhotoKit.copy('id1', '/Photos'))?.path, '/Photos/IMG_1.DNG');
  });

  group('files', () {
    late List<PhotoAlbum> albums;
    late Set<String> old;

    /// The photos of the library with the numbers [which].
    List<LibraryPhoto> photos(List<int> which) => [for (final i in which) albums.first.photos[i]];

    setUp(() async {
      library([for (var i = 0; i < 4; i++) ('IMG_$i.DNG', -i, true)]);
      albums = await IosPhotoLibrary(ImportMode.all).albums();
      calls.clear();
      old = {};
      answers['copy'] = (arguments) {
        final file = File(p.join(arguments['folder']! as String, '${arguments['id']}.dng'));
        file.createSync(recursive: true);
        return [file.path, !old.contains(arguments['id'])];
      };
    });

    String copyOf(int i) => p.join(documents.path, 'Photos', 'id$i.dng');

    test('one after the other, with the progress; a file of a folder stays where it is', () async {
      final progress = <double>[];
      final copy = answers['copy']!;
      answers['copy'] = (arguments) async {
        if (arguments['id'] == 'id1') {
          await messenger.handlePlatformMessage(
            channel.name,
            channel.codec.encodeMethodCall(const MethodCall('progress', 0.5)),
            (_) {},
          );
        }
        return copy(arguments);
      };
      final files = IosPhotoLibrary(ImportMode.all).files([
        ...photos([0, 1]),
        const LibraryPhoto('/trip/a.jpg', path: '/trip/a.jpg'),
        ...photos([2]),
      ], onProgress: progress.add);
      expect(await files.toList(), [copyOf(0), copyOf(1), '/trip/a.jpg', copyOf(2)]);
      expect(progress, [0, 0.25, 0.375, 0.5, 0.75]);
    });

    test('one that cannot be fetched is null, and is in the log', () async {
      final copy = answers['copy']!;
      answers['copy'] = (arguments) =>
          arguments['id'] == 'id1' ? throw PlatformException(code: 'photos', message: 'offline') : copy(arguments);
      late final List<String?> files;
      final lines = await logLines(
        () async => files = await IosPhotoLibrary(ImportMode.all).files(photos([0, 1, 2])).toList(),
      );
      expect(files, [copyOf(0), null, copyOf(2)]);
      expect(lines.single, startsWith('[Import] cannot copy a photo from the library: '));
    });

    test('cancelled: stops the download, and deletes the new copies but not the older ones', () async {
      old = {'id0'};
      final copy = answers['copy']!, stopped = Completer<void>();
      answers['copy'] = (arguments) async {
        if (arguments['id'] == 'id2') await stopped.future;
        return copy(arguments);
      };
      answers['cancel'] = (_) => stopped.complete();
      final two = Completer<void>(), files = <String?>[];
      final subscription = IosPhotoLibrary(ImportMode.all).files(photos([0, 1, 2, 3])).listen((file) {
        files.add(file);
        if (files.length == 2) two.complete();
      });
      await two.future;
      await subscription.cancel();
      while (File(copyOf(1)).existsSync() || File(copyOf(2)).existsSync()) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(files, [copyOf(0), copyOf(1)]);
      expect(File(copyOf(0)).existsSync(), isTrue);
      expect(calls.where((call) => call == 'copy'), hasLength(3));
    });

    test('cancelled before the first photo: copies nothing, and the next import works', () async {
      final space = Completer<int>(), asked = Completer<void>();
      answers['space'] = (_) {
        asked.complete();
        return space.future;
      };
      final subscription = IosPhotoLibrary(ImportMode.all).files(photos([0])).listen((_) {});
      await asked.future;
      await subscription.cancel();
      space.complete(1 << 40);
      answers['space'] = (_) => 1 << 40;
      expect(await IosPhotoLibrary(ImportMode.all).files(photos([1])).toList(), [copyOf(1)]);
      expect(calls.where((call) => call == 'copy'), hasLength(1));
    });

    test('imported again right after cancelling: waits until the new copies are deleted', () async {
      final copy = answers['copy']!, stopped = Completer<void>(), started = Completer<void>();
      answers['copy'] = (arguments) async {
        started.complete();
        await stopped.future;
        return copy(arguments);
      };
      final subscription = IosPhotoLibrary(ImportMode.all).files(photos([0])).listen((_) {});
      await started.future;
      await subscription.cancel();
      answers['copy'] = copy;
      final again = IosPhotoLibrary(ImportMode.all).files(photos([0])).toList();
      stopped.complete();
      expect(await again, [copyOf(0)]);
      expect(File(copyOf(0)).existsSync(), isTrue);
    });

    test('the screen stays on until all are copied', () async {
      messenger.setMockMethodCallHandler(screenLock, (call) async => calls.add('screen on: ${call.arguments}'));
      await IosPhotoLibrary(ImportMode.all).files(photos([0, 1])).toList();
      await pumpEventQueue();
      expect([calls.first, ...calls.skip(3)], ['screen on: true', 'copy', 'copy', 'screen on: false']);
    });

    test('not enough space: says so before copying anything; older copies need none', () async {
      final free = (200 << 20) + 3 * 48000000;
      answers['space'] = (_) => free;
      final library = IosPhotoLibrary(ImportMode.all);
      await expectLater(library.files(photos([0, 1, 2, 3])).toList(), throwsA(isA<PhotosDiskFullException>()));
      expect(calls, isNot(contains('copy')));
      answers['copied'] = (_) => ['id3'];
      expect(await library.files(photos([0, 1, 2, 3])).toList(), hasLength(4));
      answers['copied'] = (_) => ['id0', 'id1', 'id2', 'id3'];
      answers['space'] = (_) => 0;
      expect(await library.files(photos([0, 1, 2, 3])).toList(), hasLength(4));
    });
  });
}
