// Who disposes a decoded image. An image belongs either to the cache, which disposes it when it is
// evicted, or to `ImageNotifier`, which disposes it when the photo changes. The cache never
// disposes the image on screen: evicting it hands it back to `ImageNotifier`. Every image is
// disposed exactly once, also with a capacity of 0 and when the capacity drops to 0 while an image
// is shown.
//
// Uses the real ImageNotifier and real decoding of standard images, and counts the disposals of
// each image.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/render/cache/decoded_image_cache.dart';
import 'package:e4pix/state/providers.dart';

import 'helpers/viewport_harness.dart' show pumpFrame;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late ProviderContainer c;
  late Map<ui.Image, int> disposals;
  final cache = DecodedImageCache.instance;
  final prevOnDispose = ui.Image.onDispose;

  /// A 32×24 PNG of one color.
  Future<String> photo(String name, int level) async {
    final px = Uint8List(32 * 24 * 4);
    for (var i = 0; i < px.length; i += 4) {
      px[i] = level;
      px[i + 1] = 255 - level;
      px[i + 2] = 40;
      px[i + 3] = 255;
    }
    final done = Completer<ui.Image>();
    ui.decodeImageFromPixels(px, 32, 24, ui.PixelFormat.rgba8888, done.complete);
    final img = await done.future;
    final png = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    final path = p.join(dir.path, name);
    File(path).writeAsBytesSync(png!.buffer.asUint8List());
    return path;
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('e4pix_decoded_cache_');
    disposals = Map<ui.Image, int>.identity();
    ui.Image.onDispose = (img) {
      disposals[img] = (disposals[img] ?? 0) + 1;
      prevOnDispose?.call(img);
    };
    c = ProviderContainer();
    c.listen(imageNotifierProvider, (_, _) {});
    addTearDown(() async {
      c.dispose();
      cache.clear();
      cache.setCapacity(3);
      await settle();
      ui.Image.onDispose = prevOnDispose;
      try {
        await dir.delete(recursive: true);
      } on FileSystemException catch (_) {}
    });
  });

  /// Opens [path] and waits until it is in the state.
  Future<DecodedImageState> open(String path) async {
    await c.read(activeFilePathProvider.notifier).set(path);
    for (var i = 0; i < 500; i++) {
      final st = c.read(imageNotifierProvider).value;
      if (st != null && st.path == path && !c.read(imageNotifierProvider).isLoading) return st;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    fail('$path 没有解码出来');
  }

  int disposed(ui.Image img) => disposals[img] ?? 0;

  /// Checks that [img] is not disposed and can be drawn.
  Future<void> expectUsable(ui.Image img, String what) async {
    expect(img.debugDisposed, isFalse, reason: '$what：图已经被释放');
    final rec = ui.PictureRecorder();
    ui.Canvas(rec).drawImage(img, ui.Offset.zero, ui.Paint());
    final pic = rec.endRecording();
    final out = await pic.toImage(img.width, img.height);
    pic.dispose();
    final bd = await out.toByteData(format: ui.ImageByteFormat.rawRgba);
    out.dispose();
    expect(bd!.getUint8(2), 40, reason: '$what：画出来的不是这张图');
  }

  test('容量为 0：打开的图 200 ms 之后仍然可用；切图时旧图恰好释放一次', () async {
    cache.setCapacity(0);
    final a = await open(await photo('a.png', 200));
    await settle();
    expect(disposed(a.uiImage), 0, reason: '正在显示的图不能释放');
    await expectUsable(a.uiImage, '打开 200 ms 之后');
    expect(identical(c.read(imageNotifierProvider).value!.uiImage, a.uiImage), isTrue);

    final b = await open(await photo('b.png', 90));
    await settle();
    expect(disposed(a.uiImage), 1, reason: '切走的图恰好释放一次');
    expect(a.uiImage.debugDisposed, isTrue);
    await expectUsable(b.uiImage, '切图之后');
    expect(disposed(b.uiImage), 0);

    // Back to the first photo: not cached, so it is decoded again.
    final a2 = await open(a.path);
    await settle();
    expect(identical(a2.uiImage, a.uiImage), isFalse);
    await expectUsable(a2.uiImage, '回到第一张');
    expect(disposed(b.uiImage), 1);
  });

  test('运行中把容量调到 0：正在显示的图留着，缓存里别的图释放；之后切图时它恰好释放一次', () async {
    cache.setCapacity(3);
    final a = await open(await photo('a.png', 200));
    final b = await open(await photo('b.png', 90));
    await settle();
    expect(disposed(a.uiImage), 0, reason: '容量够：切走的图留在缓存里');

    cache.setCapacity(0);
    await settle();
    expect(disposed(a.uiImage), 1, reason: '缓存里的另一张随缓存清空释放');
    expect(disposed(b.uiImage), 0, reason: '正在显示的图不能随缓存清空释放');
    await expectUsable(b.uiImage, '容量调到 0 之后');

    final c2 = await open(await photo('c.png', 30));
    await settle();
    expect(disposed(b.uiImage), 1, reason: '切走之后恰好释放一次');
    await expectUsable(c2.uiImage, '再切图');
  });

  test('容量 1：换图后上一张由缓存淘汰、释放一次；容量够时切回来是同一张图', () async {
    cache.setCapacity(1);
    final a = await open(await photo('a.png', 200));
    final b = await open(await photo('b.png', 90));
    await settle();
    expect(disposed(a.uiImage), 1);
    expect(disposed(b.uiImage), 0);
    await expectUsable(b.uiImage, '容量 1');

    cache.setCapacity(3);
    final cc = await open(await photo('c.png', 30));
    await settle();
    expect(disposed(b.uiImage), 0, reason: '留在缓存里');
    final b2 = await open(b.path);
    expect(identical(b2.uiImage, b.uiImage), isTrue, reason: '缓存命中：同一张图');
    await settle();
    expect(disposed(cc.uiImage), 0);
    await expectUsable(b2.uiImage, '切回来');
    await expectUsable(cc.uiImage, '缓存里的图');
  });

  test('put 的返回值：缓存有没有接管', () async {
    Future<CachedDecode> entry() async {
      final done = Completer<ui.Image>();
      ui.decodeImageFromPixels(Uint8List(4 * 4 * 4), 4, 4, ui.PixelFormat.rgba8888, done.complete);
      final img = await done.future;
      return CachedDecode(image: img, metadata: (await open(await photo('m.png', 10))).metadata!, width: 4, height: 4, bitsPerChannel: 8);
    }

    final e = await entry();
    cache.setCapacity(0);
    expect(cache.put('x', e), isFalse, reason: '容量为 0：不接管');
    await settle();
    expect(disposed(e.image), 0, reason: '没接管的图不归缓存释放');
    cache.setCapacity(2);
    expect(cache.put('x', e), isTrue);
    expect(cache.ownsImage(e.image), isTrue);
    cache.invalidate('x');
    await settle();
    expect(disposed(e.image), 1);
  });
}

/// Waits until disposals deferred to after a frame or by a delay are done.
Future<void> settle() async {
  for (var i = 0; i < 3; i++) {
    await pumpFrame();
    await Future<void>.delayed(const Duration(milliseconds: 90));
  }
}
