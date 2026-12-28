// The photos of the phone, as the page that picks photos lists them: the index of Android in albums, and folders.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lightkiln/core/geometry/source_info.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/photos/android_photo_library.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:path/path.dart' as p;

import 'helpers/fake_photo_index.dart';
import 'helpers/temp_dir.dart';
import 'helpers/translations.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => loadTranslations('zh-CN'));

  List<String> names(PhotoAlbum album) => [for (final photo in album.photos) photo.name!];

  const root = '/storage/emulated/0';
  const phone = <IndexedPhoto>[
    (path: '$root/DCIM/100_PANA/P3.RW2', time: 9000, width: 6000, height: 4000),
    (path: '$root/DCIM/100_PANA/P3.JPG', time: 9000, width: 6000, height: 4000),
    (path: '$root/DCIM/Camera/IMG_2.jpg', time: 8000, width: 3000, height: 4000),
    (path: '$root/Pictures/Screenshots/S.png', time: 7000, width: 1080, height: 2340),
    (path: '$root/DCIM/Camera/IMG_1.heic', time: 6000, width: 4000, height: 3000),
    (path: '$root/Pictures/微信/fun.gif', time: 5500, width: 100, height: 100),
    (path: '$root/Pictures/微信/P3.jpg', time: 5000, width: 0, height: 0),
    (path: '$root/Download/IMG_1.CR3', time: 4000, width: 0, height: 0),
    (path: '/storage/1234-5678/DCIM/Camera/A.tif', time: 3000, width: 10, height: 10),
  ];

  test('all photos, then a folder each as an album, in the order of the newest photos', () async {
    final index = FakePhotoIndex(() => phone);
    final albums = await AndroidPhotoLibrary(ImportMode.rawPriority).albums();
    expect(
      {for (final album in albums) album.id: (album.name, names(album).join(' '), album.skipped)}.toString(),
      {
        '': (
          '最近照片',
          'P3.RW2 IMG_2.jpg S.png P3.jpg IMG_1.CR3 A.tif',
          {ImportSkip.rawTwin: 1, ImportSkip.unsupported: 1},
        ),
        '$root/DCIM/100_PANA': ('100_PANA', 'P3.RW2', {ImportSkip.rawTwin: 1}),
        '$root/DCIM/Camera': ('相机', 'IMG_2.jpg', {ImportSkip.unsupported: 1}),
        '$root/Pictures/Screenshots': ('截屏', 'S.png', <ImportSkip, int>{}),
        '$root/Pictures/微信': ('微信', 'P3.jpg', <ImportSkip, int>{}),
        '$root/Download': ('下载', 'IMG_1.CR3', <ImportSkip, int>{}),
        '/storage/1234-5678/DCIM/Camera': ('相机', 'A.tif', <ImportSkip, int>{}),
      }.toString(),
    );
    expect(index.calls.single.arguments, {
      'raw': allOf(containsAll(['.rw2', '.cr3', '.rwl']), everyElement(hasLength(4))),
    });
    final [first, second, _, fourth, ...] = albums.first.photos;
    expect((first.path, first.time, first.ratio, first.mediaId, first.format), (phone[0].path, 9000, 1.5, 100, null));
    expect((second.ratio, second.format), (0.75, 'JPG'));
    expect(fourth.ratio, isNull);
    expect(albums[1].photos.single, same(first));
  });

  test('leaves out what the import mode does not import, and albums with nothing else', () async {
    FakePhotoIndex(() => phone);
    final raw = await AndroidPhotoLibrary(ImportMode.rawOnly).albums();
    expect(
      [for (final album in raw) (album.name, names(album).join(' '))].toString(),
      [('最近照片', 'P3.RW2 IMG_1.CR3'), ('100_PANA', 'P3.RW2'), ('下载', 'IMG_1.CR3')].toString(),
    );
    expect(raw.first.skipped, {ImportSkip.notRaw: 5, ImportSkip.unsupported: 1});
    final all = await AndroidPhotoLibrary(ImportMode.all).albums();
    expect(all.first.photos, hasLength(7));
    expect(all.first.skipped, {ImportSkip.unsupported: 1});
  });

  test('a phone without photos', () async {
    FakePhotoIndex(() => const []);
    final [all] = await AndroidPhotoLibrary(ImportMode.all).albums();
    expect((all.photos.length, all.skipped.length), (0, 0));
  });

  Directory temp() {
    final dir = Directory.systemTemp.createTempSync('lightkiln_photos_');
    addTearDown(() => deleteTempDir(dir));
    return dir;
  }

  test('a folder by name; a photo that is also in an album is the same one', () async {
    final dir = temp();
    String at(String name) => p.join(dir.path, name);
    for (final name in ['b.jpg', 'A.RW2', 'a.jpg', 'C.png', 'notes.txt', 'c.heic', 'a.rw2.lightkiln.json']) {
      File(at(name)).writeAsBytesSync([0]);
    }
    Directory(at('d.jpg')).createSync();
    FakePhotoIndex(() => [(path: at('b.jpg'), time: 5000, width: 4000, height: 3000)]);
    final library = AndroidPhotoLibrary(ImportMode.rawPriority);
    final [all, ...] = await library.albums();
    final folder = await library.folder(dir.path);
    expect((folder.id, folder.name), (dir.path, p.basename(dir.path)));
    expect(names(folder), ['A.RW2', 'b.jpg', 'C.png']);
    expect(folder.skipped, {ImportSkip.rawTwin: 1});
    expect(folder.photos[1], same(all.photos.single));
    expect((folder.photos[2].id, folder.photos[2].mediaId), (at('C.png'), null));
    await expectLater(library.folder(at('gone')), throwsA(isA<FileSystemException>()));
  });

  test('uses the thumbnail that Android has, if it has one', () async {
    final index = FakePhotoIndex(() => const [])..thumbnail = img.encodeJpg(img.Image(width: 320, height: 240));
    const photo = LibraryPhoto('a', path: 'a', mediaId: 7);
    final library = AndroidPhotoLibrary(ImportMode.all);
    final image = await library.quickThumbnail(photo, 200);
    expect((image!.width, image.height), (200, 150));
    expect(index.calls.single.arguments, {'id': 7, 'size': 200});
    index.thumbnail = null;
    expect(await library.quickThumbnail(photo, 200), isNull);
    expect(await library.quickThumbnail(const LibraryPhoto('b', path: 'b'), 200), isNull);
    expect(index.calls, hasLength(2), reason: 'the last one is not in the index');
  });

  test('reads the ratio of upright photos from the start of the file', () async {
    final dir = temp();
    final turned = img.Image(width: 300, height: 200)..exif.imageIfd.orientation = 6;
    final jpeg = img.encodeJpg(turned);
    // A color profile and notes of the camera can take a lot of space before the size.
    final long = BytesBuilder()..add(jpeg.sublist(0, 2));
    for (var i = 0; i < 4; i++) {
      long
        ..add([0xFF, 0xE9, 0xFF, 0xFF])
        ..add(Uint8List(0xFFFF - 2));
    }
    long.add(jpeg.sublist(2));
    Future<double?> ratio(String name, List<int> bytes) {
      final path = p.join(dir.path, name);
      File(path).writeAsBytesSync(bytes);
      return AndroidPhotoLibrary(ImportMode.all).ratio(LibraryPhoto(path, path: path));
    }

    expect(await ratio('a.jpg', jpeg), closeTo(2 / 3, 1e-9));
    expect(await ratio('b.jpg', long.takeBytes()), closeTo(2 / 3, 1e-9));
    expect(await ratio('c.png', img.encodePng(img.Image(width: 300, height: 200))), 1.5);
    expect(await ratio('d.jpg', [1, 2, 3]), isNull);
    SourceProbe.debugOverride = (path) async => p.basename(path) == 'e.cr3' ? const SourceInfo(3000, 4000) : null;
    addTearDown(() {
      SourceProbe.debugOverride = null;
      SourceProbe.debugClear();
    });
    expect(await ratio('e.cr3', [0]), 0.75);
    expect(await ratio('f.cr3', [0]), isNull);
  });
}
