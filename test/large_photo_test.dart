// Photos larger than a texture open reduced in proportion, without distortion. Probing the size and
// decoding give the same result, and the user is told about the reduction.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:archive/archive.dart' show getCrc32;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/render/gpu_limits.dart';
import 'package:lightkiln/services/image/image_loader.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';

import 'fixtures/orientation/orientation_fixtures.dart';
import 'helpers/develop_harness.dart';
import 'helpers/temp_dir.dart';

/// A white 40×40 square on black.
img.Image _picture(int width, int height, int x, int y) {
  final picture = img.Image(width: width, height: height);
  img.fillRect(picture, x1: x, y1: y, x2: x + 39, y2: y + 39, color: img.ColorRgb8(255, 255, 255));
  return picture;
}

/// Position and size of the white square in the image.
Future<Rect> _square(ui.Image image) async {
  final px = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
  var left = image.width, top = image.height, right = 0, bottom = 0;
  for (var y = 0; y < image.height; y++) {
    for (var x = 0; x < image.width; x++) {
      if (px.getUint8((y * image.width + x) * 4) < 128) continue;
      if (x < left) left = x;
      if (y < top) top = y;
      if (x >= right) right = x + 1;
      if (y >= bottom) bottom = y + 1;
    }
  }
  return Rect.fromLTRB(left.toDouble(), top.toDouble(), right.toDouble(), bottom.toDouble());
}

/// A black 1-bit PNG, compressed as much as possible.
Uint8List _blankPng(int width, int height) {
  final out = BytesBuilder()..add(const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
  void chunk(String type, List<int> data) {
    final body = [...type.codeUnits, ...data];
    out.add((ByteData(4)..setUint32(0, data.length)).buffer.asUint8List());
    out.add(body);
    out.add((ByteData(4)..setUint32(0, getCrc32(body))).buffer.asUint8List());
  }

  final size = ByteData(8)
    ..setUint32(0, width)
    ..setUint32(4, height);
  chunk('IHDR', [...size.buffer.asUint8List(), 1, 0, 0, 0, 0]);
  chunk('IDAT', ZLibCodec(level: 9).encode(Uint8List(height * (1 + (width + 7) ~/ 8))));
  chunk('IEND', const []);
  return out.takeBytes();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    GpuLimits.debugMaxTextureSize = 100;
    SourceProbe.debugClear();
  });
  tearDown(() => GpuLimits.debugMaxTextureSize = null);

  test('the long side is reduced to fit in proportion, photos that fit are unchanged, and the short side never becomes 0', () async {
    expect(GpuLimits.fit(20000, 1500, 16384), (16384, 1229));
    expect(GpuLimits.fit(1500, 20000, 16384), (1229, 16384));
    expect(GpuLimits.fit(16384, 16384, 16384), (16384, 16384));
    expect(GpuLimits.fit(6000, 4000, 16384), (6000, 4000));
    expect(GpuLimits.fit(90000, 2, 16384), (16384, 1));
    expect(await GpuLimits.fitted(200, 50), (100, 25));
    expect(await GpuLimits.fitted(100, 50), (100, 50));
    GpuLimits.debugMaxTextureSize = null;
    expect(await GpuLimits.fitted(4096, 200), (4096, 200));
  });

  final files = <String, Uint8List Function(img.Image)>{
    'jpg': (i) => img.encodeJpg(i, quality: 100),
    'png': img.encodePng,
    'tif': img.encodeTiff,
  };
  for (final MapEntry(key: ext, value: encode) in files.entries) {
    test('a .$ext that is too large opens reduced with the square still square, reports its original size, and probing gives the same size', () async {
      final dir = Directory.systemTemp.createTempSync('lightkiln_large_');
      addTearDown(() => deleteTempDir(dir));
      for (final (w, h, x, y, size) in [(200, 60, 120, 10, (100, 30)), (60, 200, 10, 120, (30, 100))]) {
        final path = p.join(dir.path, '$w.$ext');
        File(path).writeAsBytesSync(encode(_picture(w, h, x, y)));
        final told = <(int, int)>[];
        final (image, meta) = await ImageLoader.decodeFull(path, onShrunk: (w, h) => told.add((w, h)));
        addTearDown(image.dispose);
        expect((image.width, image.height), size);
        expect((meta.s0Width, meta.s0Height), size);
        expect(told, [(w, h)]);
        final square = await _square(image);
        expect(square.width, closeTo(20, 1));
        expect(square.height, closeTo(20, 1));
        expect(square.center.dx, closeTo((x + 20) / 2, 1));
        expect(square.center.dy, closeTo((y + 20) / 2, 1));
        final probed = (await SourceProbe.of(path))!;
        expect((probed.width, probed.height), size);
      }
    });
  }

  test('a JPG with an orientation uses its upright size', () async {
    GpuLimits.debugMaxTextureSize = 24;
    final told = <(int, int)>[];
    final image = await ImageLoader.decodeBytes(
      base64Decode(orientationFixtures['o6.jpg']!),
      onShrunk: (w, h) => told.add((w, h)),
    );
    addTearDown(image.dispose);
    expect((image.width, image.height), (16, 24));
    expect(told, [(32, 48)]);
  });

  test('photos that fit and thumbnails keep their size and report nothing', () async {
    final told = <(int, int)>[];
    void tell(int w, int h) => told.add((w, h));
    for (final encode in files.values) {
      final small = await ImageLoader.decodeBytes(encode(_picture(100, 50, 30, 5)), onShrunk: tell);
      expect((small.width, small.height), (100, 50));
      small.dispose();
      final bytes = encode(_picture(200, 50, 30, 5));
      final thumb = await ImageLoader.decodeBytes(bytes, targetWidth: 40, onShrunk: tell);
      expect((thumb.width, thumb.height), (40, 10));
      thumb.dispose();
      final notUpscaled = await ImageLoader.decodeBytes(bytes, targetWidth: 500, onShrunk: tell);
      expect(notUpscaled.width, 200);
      notUpscaled.dispose();
    }
    expect(told, isEmpty);
  });

  test('a tiny file that claims billions of pixels gives an error without allocating for them', () async {
    final jpeg = base64Decode(orientationFixtures['onone.jpg']!);
    final frame = List.generate(jpeg.length - 1, (i) => i).firstWhere((i) => jpeg[i] == 0xFF && jpeg[i + 1] == 0xC0);
    ByteData.sublistView(jpeg)
      ..setUint16(frame + 5, 65500)
      ..setUint16(frame + 7, 65500);
    await expectLater(ImageLoader.decodeBytes(jpeg), throwsFormatException);
    await expectLater(ImageLoader.decodeBytes(jpeg, targetWidth: 40), throwsFormatException);
  });

  test('an image of one color that compresses to very little opens as usual', () async {
    final blank = _blankPng(4000, 3000);
    expect(4000 * 3000 / blank.length, greaterThan(5000));
    final image = await ImageLoader.decodeBytes(blank);
    addTearDown(image.dispose);
    expect((image.width, image.height), (100, 75));
  });

  test('the state holds the original size after opening, but not after leaving and coming back from the cache', () async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    final dir = Directory.systemTemp.createTempSync('lightkiln_large_');
    addTearDown(() => deleteTempDir(dir));
    final large = p.join(dir.path, 'large.png'), small = p.join(dir.path, 'small.png');
    File(large).writeAsBytesSync(img.encodePng(_picture(200, 50, 30, 5)));
    File(small).writeAsBytesSync(img.encodePng(_picture(80, 50, 30, 5)));
    final c = ProviderContainer();
    addTearDown(c.dispose);
    c.listen(imageNotifierProvider, (_, _) {});
    Future<DecodedImageState> open(String path) async {
      await c.read(activeFilePathProvider.notifier).set(path);
      final state = await c.read(imageNotifierProvider.future);
      return state!;
    }

    var state = await open(large);
    expect((state.width, state.height), (100, 25));
    expect(state.shrunkFrom, (200, 50));
    state = await open(small);
    expect((state.width, state.height), (80, 50));
    expect(state.shrunkFrom, isNull);
    state = await open(large);
    expect((state.width, state.height), (100, 25));
    expect(state.shrunkFrom, isNull);
  });

  testWidgets('the develop page tells once that a photo was reduced, and says nothing for others', (tester) async {
    final h = await DevelopHarness.pump(tester);
    final image = h.c.read(imageNotifierProvider).value!;
    void show(String path, {(int, int)? shrunkFrom}) => (h.c.read(imageNotifierProvider.notifier) as dynamic).show(
      DecodedImageState(
        path: path,
        uiImage: image.uiImage,
        width: 16384,
        height: 1229,
        bitsPerChannel: 8,
        decodeTime: Duration.zero,
        convertTime: Duration.zero,
        shrunkFrom: shrunkFrom,
      ),
    );
    final notice = find.textContaining('photoShrunk');
    expect(notice, findsNothing);
    show(h.b, shrunkFrom: (20000, 1500));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(notice, findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await h.settle();
    expect(notice, findsNothing);
    show(h.a);
    await h.settle();
    expect(notice, findsNothing);
  });
}
