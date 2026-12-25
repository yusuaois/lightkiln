// 比一张纹理放得下的还大的照片：按比例缩小了打开，不变形；读宽高的那条路和解码得到同一个尺寸；说一声缩小了
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/render/gpu_limits.dart';
import 'package:e4pix/services/image/image_loader.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';

import 'fixtures/orientation/orientation_fixtures.dart';
import 'helpers/develop_harness.dart';
import 'helpers/temp_dir.dart';

/// 黑底上一个 40×40 的白方块
img.Image _picture(int width, int height, int x, int y) {
  final picture = img.Image(width: width, height: height);
  img.fillRect(picture, x1: x, y1: y, x2: x + 39, y2: y + 39, color: img.ColorRgb8(255, 255, 255));
  return picture;
}

/// 白方块在图里的位置和大小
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    GpuLimits.debugMaxTextureSize = 100;
    SourceProbe.debugClear();
  });
  tearDown(() => GpuLimits.debugMaxTextureSize = null);

  test('按比例缩到长边放得下；放得下的不动；短边不会缩没', () async {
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
    test('.$ext 太大：缩小了打开，方块还是方的，报出原来的宽高，读宽高的那条路也一样', () async {
      final dir = Directory.systemTemp.createTempSync('e4pix_large_');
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

  test('带方向的 JPG 按摆正后的宽高算', () async {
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

  test('放得下的、缩略图：尺寸照旧，不报', () async {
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

  test('打开：状态里记着原来的宽高；切走再回来（从缓存取）不再带着', () async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    final dir = Directory.systemTemp.createTempSync('e4pix_large_');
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

  testWidgets('开发页：缩小了打开的说一声，同一次只说一次；没有缩的不说', (tester) async {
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
