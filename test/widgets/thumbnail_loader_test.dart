// Pictures on the page that picks photos. Those that the system has ready come first, sharper ones follow where they
// are too small, and pictures that are no longer needed are let go.
import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/photos/thumbnail_loader.dart';

import '../helpers/log_lines.dart';

/// Answers when the test tells it to.
class _Library extends PhotoLibrary {
  _Library() : super(ImportMode.all);

  /// What was asked for, as `quick a` or `slow a 400`.
  final asked = <String>[];
  final _answers = <String, Completer<ui.Image?>>{};

  Future<ui.Image?> _ask(String what) {
    asked.add(what);
    return (_answers[what] = Completer()).future;
  }

  /// Answers [what] with a picture of [width] pixels.
  Future<ui.Image?> answer(String what, [int? width]) async {
    final image = width == null ? null : await createTestImage(width: width, height: 10, cache: false);
    _answers.remove(what)!.complete(image);
    await pumpEventQueue();
    return image;
  }

  Future<void> fail(String what) async {
    _answers.remove(what)!.completeError(StateError('unreadable'));
    await pumpEventQueue();
  }

  /// What was asked for since the last call.
  List<String> get news {
    final all = [...asked];
    asked.clear();
    return all;
  }

  @override
  Future<ui.Image?> quickThumbnail(LibraryPhoto photo, int width) => _ask('quick ${photo.id}');
  @override
  Future<ui.Image?> thumbnail(LibraryPhoto photo, int width) => _ask('slow ${photo.id} $width');
  @override
  Future<bool> access({bool ask = false}) async => true;
  @override
  Future<List<PhotoAlbum>> albums() async => const [];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Library library;
  late ThumbnailLoader loader;
  var hurried = false;
  setUp(() {
    hurried = false;
    library = _Library();
    loader = ThumbnailLoader(library, hurried: () => hurried);
  });

  Thumbnail hold(String id, [int width = 400]) => loader.hold(LibraryPhoto(id), width);

  test('the picture of the system comes first, and one made from the photo only if that is too small', () async {
    final small = hold('small'), large = hold('large'), none = hold('none');
    expect(library.news, ['quick small', 'quick large', 'quick none']);
    var changes = 0;
    small.addListener(() => changes++);

    final first = await library.answer('quick small', 160);
    expect((small.image, changes), (first, 1));
    final enough = await library.answer('quick large', 300);
    await library.answer('quick none');
    expect(library.news, ['slow small 400', 'slow none 400']);

    final sharp = await library.answer('slow small 400', 400);
    expect((small.image, changes), (sharp, 2));
    expect((first!.debugDisposed, enough!.debugDisposed), (true, false));
    expect(large.image, enough);
    await library.answer('slow none 400', 400);
    expect(none.failed, isFalse);
    expect(library.news, isEmpty);
    expect(await logLines(loader.dispose), ['[Import] pictures: 2 from the system, 2 made from the photos']);
  });

  test('a photo that cannot be read is not tried again', () async {
    final photo = hold('a');
    await library.fail('quick a');
    expect(photo.failed, isFalse);
    await library.fail('slow a 400');
    expect((photo.image, photo.failed), (null, true));
    expect(hold('a'), photo);
    expect(library.news, ['quick a', 'slow a 400']);
  });

  test('a few at a time in the order of the page, without those that were scrolled away', () async {
    final photos = [for (var i = 0; i < 12; i++) hold('$i')];
    expect(library.news, [for (var i = 0; i < 6; i++) 'quick $i']);
    photos.sublist(6, 10).forEach(loader.release);
    await library.answer('quick 0');
    expect(library.news, ['quick 10'], reason: 'sharper pictures wait until every photo has its turn');
    for (final i in [1, 2, 3, 4]) {
      await library.answer('quick $i');
    }
    expect(library.news, ['quick 11', 'slow 0 400', 'slow 1 400', 'slow 2 400']);
    loader.release(photos[3]);
    await library.answer('slow 1 400', 400);
    expect(library.news, ['slow 4 400']);
  });

  test('a photo that became larger while its picture was made gets another one', () async {
    final small = [hold('a', 200), hold('b', 200)];
    await library.answer('quick a');
    await library.answer('quick b');
    final large = [hold('a', 400), hold('b', 400)];
    expect(library.news, ['quick a', 'quick b', 'slow a 200', 'slow b 200']);
    [small.last, large.last].forEach(loader.release);
    await library.answer('slow a 200', 200);
    await library.answer('slow b 200', 200);
    expect(library.news, ['slow a 400'], reason: 'the other one was scrolled away');
    final sharp = await library.answer('slow a 400', 400);
    expect(large.first.image, sharp);
    expect(library.news, isEmpty);
  });

  test('makes no pictures from photos that pass quickly', () async {
    hurried = true;
    hold('a');
    await library.answer('quick a', 160);
    expect(library.news, ['quick a']);
    hurried = false;
    loader.resume();
    expect(library.news, ['slow a 400']);
  });

  test('keeps pictures that were shown before, up to a limit', () async {
    const limit = 64 << 20;
    ThumbnailLoader.maxSpareBytes = 2 * 400 * 10 * 4;
    addTearDown(() => ThumbnailLoader.maxSpareBytes = limit);
    Future<ui.Image> shown(String id) async {
      final photo = hold(id);
      final image = await library.answer('quick $id', 400);
      loader.release(photo);
      return image!;
    }

    final a = await shown('a'), b = await shown('b');
    library.news;
    loader.release(hold('a'));
    expect(hold('b').image, b);
    expect(library.news, isEmpty);
    final c = await shown('c'), d = await shown('d');
    expect(
      [
        for (final image in [a, b, c, d]) image.debugDisposed,
      ],
      [true, false, false, false],
    );
    expect(hold('a').image, isNull);
  });

  test('a picture in two places stays until both are gone, and has the size of the larger one', () async {
    ThumbnailLoader.maxSpareBytes = 0;
    addTearDown(() => ThumbnailLoader.maxSpareBytes = 64 << 20);
    final cell = hold('a', 200), tray = hold('a', 100);
    expect(tray, cell);
    await library.answer('quick a', 160);
    final larger = hold('a', 1600);
    expect(library.news, ['quick a', 'slow a 1024'], reason: 'larger pictures take too much memory');
    final image = await library.answer('slow a 1024', 1024);
    loader
      ..release(cell)
      ..release(tray);
    expect(image!.debugDisposed, isFalse);
    loader.release(larger);
    expect(image.debugDisposed, isTrue);
  });

  test('lets go of all pictures at the end, also of those that arrive later', () async {
    final photo = hold('a');
    final early = await library.answer('quick a', 160);
    hold('b');
    loader
      ..dispose()
      ..release(photo);
    final late = [await library.answer('slow a 400', 400), await library.answer('quick b', 160)];
    expect([
      for (final image in [early, ...late]) image!.debugDisposed,
    ], everyElement(isTrue));
    expect(library.news, ['quick a', 'slow a 400', 'quick b']);
  });
}
