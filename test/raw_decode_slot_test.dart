// 全尺寸解码的名额（阶段 6 审查的收尾，第 6 项）
//
// 一次全尺寸解码的峰值是每像素 16 字节（6100 万像素约 1 GB）。Android 上全进程同一时刻只许有一次在解：
// `ImageNotifier`（打开、取回像素）和导出共用一个名额（`RawDecodeSlot`）。规则（2026-11-23 的决定）：
//   - 导出在解码时，空闲取回像素的那一次不开始；
//   - 用户确实要用像素（`requestFullSource`）时等导出的这一次解完，不叠加；
//   - 导出要开始时，还在进行的空闲解码取消；
//   - 应用进后台时，不是「现在就要用」的空闲解码取消，回到前台重新计时；
//   - 桌面不变（不限制）。
//
// 原生库在主机测试里没有：解码换成假的（`RawFullDecoder.debugDecode`），它数同时在解的次数。Android 的分支用
// `RawDecodeSlot.enabled` 打开（flutter_test 里 `Platform.isAndroid` 是 false，§3.5.27 第 1 条）。
// 真实的 ImageNotifier、真实的调度器；「导出的解码」就是导出用的那个入口（`preemptsIdle: true`），最后一个用例
// 确认 `Exporter.exportDocument` 走的是它。

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/geometry/source_info.dart';
import 'package:e4pix/native/raw_bridge.dart';
import 'package:e4pix/render/cache/decoded_image_cache.dart';
import 'package:e4pix/render/export/exporter.dart';
import 'package:e4pix/render/source_pixels.dart';
import 'package:e4pix/services/image/image_loader.dart';
import 'package:e4pix/services/image/raw_full_decode.dart';
import 'package:e4pix/state/providers.dart';

import 'helpers/render_helpers.dart';

const int _w = 96, _h = 64;

/// 假的全尺寸解码：[ms] 毫秒后给出一幅 96×64 的像素；被取消时过 20 ms「原生侧」才返回
class _FakeDecoder {
  int inFlight = 0, peak = 0, started = 0, cancelled = 0, finished = 0;
  int ms = 150;
  final log = <String>[];
  final ahd = <bool>[];

  /// 这一次解码以出错结束（不是取消）
  bool Function(String name, bool ahd)? fails;

  ({Future<RawFullDecoded> result, void Function() cancel}) call(String path, {required bool ahd}) {
    final name = p.basename(path);
    inFlight++;
    started++;
    if (inFlight > peak) peak = inFlight;
    log.add('开始 $name');
    this.ahd.add(ahd);
    var cancelRequested = false;
    final done = Completer<RawFullDecoded>();
    final total = ms;
    () async {
      final sw = Stopwatch()..start();
      while (sw.elapsedMilliseconds < total) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
        if (cancelRequested) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          inFlight--;
          cancelled++;
          log.add('取消 $name');
          done.completeError(const RawDecodeCancelled());
          return;
        }
      }
      inFlight--;
      if (fails?.call(name, ahd) ?? false) {
        log.add('出错 $name');
        done.completeError(StateError('假的解码错误'));
        return;
      }
      finished++;
      log.add('解完 $name');
      done.complete((pixels: SourcePixels.copyOf(_bytes(), _w, _h), metadata: ImageLoader.emptyMetadata));
    }();
    return (result: done.future, cancel: () => cancelRequested = true);
  }
}

Uint8List _bytes() {
  final px = Uint8List(_w * _h * 4);
  for (var i = 0; i < px.length; i += 4) {
    px[i] = i % 251;
    px[i + 1] = (i ~/ 7) % 241;
    px[i + 2] = 90;
    px[i + 3] = 255;
  }
  return px;
}

Future<void> _wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ProviderContainer c;
  late _FakeDecoder fake;
  final wasEnabled = RawDecodeSlot.enabled, wasIdle = pixelReloadIdle, wasAhd = upgradeRawToAhd;

  String raw(String name) => 'C:/fake/$name.ARW';
  DecodedImageState? st() => c.read(imageNotifierProvider).value;
  Future<void> select(String? path) => c.read(activeFilePathProvider.notifier).set(path);
  ImageNotifier notifier() => c.read(imageNotifierProvider.notifier);

  Future<void> until(bool Function() cond, String what, {int ms = 5000}) async {
    final sw = Stopwatch()..start();
    while (!cond()) {
      if (sw.elapsedMilliseconds > ms) fail('$what：$ms ms 内没有等到（解码记录：${fake.log}）');
      await _wait(10);
    }
  }

  /// 「导出」的解码：导出用的入口，结果用完就放
  Future<void> exportDecode(String name) async {
    final r = await RawFullDecoder.decode(raw(name), ahd: true, preemptsIdle: true).result;
    r.pixels.release();
  }

  /// 解码缓存里放一张 RAW 的缩小图（没有像素）：打开它时走「后台取回像素」
  Future<void> cached(String name) async {
    final done = Completer<ui.Image>();
    ui.decodeImageFromPixels(_bytes(), _w, _h, ui.PixelFormat.rgba8888, done.complete);
    DecodedImageCache.instance.put(
      raw(name),
      CachedDecode(
        image: await done.future,
        metadata: ImageLoader.emptyMetadata,
        width: _w,
        height: _h,
        bitsPerChannel: 16,
        demosaic: Demosaic.ppg,
      ),
    );
  }

  setUpAll(() async {
    // ImageNotifier 算缩小图要 shader
    await loadShaderRegistry();
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    fake = _FakeDecoder();
    RawFullDecoder.debugDecode = fake.call;
    RawDecodeSlot.enabled = true; // Android 的分支
    upgradeRawToAhd = false;
    pixelReloadIdle = const Duration(milliseconds: 150);
    DecodedImageCache.instance.setCapacity(8);
    c = ProviderContainer();
    c.listen(imageNotifierProvider, (_, _) {});
    await c.read(shaderRegistryProvider.future);
    addTearDown(() async {
      // 换到「没有图」：后台的等待循环随之结束
      await select(null);
      await until(() => fake.inFlight == 0 && notifier().debugDecodesInFlight == 0, '收尾');
      await _wait(150);
      c.dispose();
      DecodedImageCache.instance.clear();
      RawFullDecoder.debugDecode = null;
      RawDecodeSlot.enabled = wasEnabled;
      pixelReloadIdle = wasIdle;
      upgradeRawToAhd = wasAhd;
    });
  });

  test('连着换图：上一张的解码在原生侧返回之后下一张才开始，任何时刻只有一次在解', () async {
    fake.ms = 250;
    unawaited(select(raw('a')));
    await until(() => fake.started == 1, 'a 开始解');
    unawaited(select(raw('b')));
    await _wait(15);
    unawaited(select(raw('c')));
    await until(() => st()?.path == raw('c') && st()?.pixels != null, 'c 出图');
    expect(fake.peak, 1, reason: '${fake.log}');
    expect(fake.log.first, '开始 a.ARW');
    expect(fake.log, contains('取消 a.ARW'));
    expect(fake.log.indexOf('开始 c.ARW'), greaterThan(fake.log.indexOf('取消 a.ARW')), reason: '${fake.log}');
    expect(fake.log.last, '解完 c.ARW');
  });

  test('导出在解码时打开一张 RAW：等导出的解完，不叠加', () async {
    fake.ms = 300;
    final export = exportDecode('exp');
    await until(() => fake.started == 1, '导出开始解');
    unawaited(select(raw('a')));
    await _wait(120);
    expect(fake.started, 1, reason: '导出还在解：a 的解码不开始（${fake.log}）');
    await export;
    await until(() => st()?.path == raw('a') && st()?.pixels != null, 'a 出图');
    expect(fake.peak, 1);
    expect(fake.log, ['开始 exp.ARW', '解完 exp.ARW', '开始 a.ARW', '解完 a.ARW']);
  });

  test('导出在解码时，空闲取回像素的那一次不开始；导出解完、空闲了才开始', () async {
    await cached('r');
    fake.ms = 900;
    final export = exportDecode('exp');
    await until(() => fake.started == 1, '导出开始解');
    await select(raw('r'));
    await until(() => st()?.path == raw('r'), 'r 从解码缓存出图');
    expect(st()!.pixels, isNull);
    // 取回像素本来在 300 ms + 空闲 150 ms 之后开始
    await _wait(650);
    expect(fake.started, 1, reason: '导出还在解：空闲的解码不开始（${fake.log}）');
    await export;
    fake.ms = 100;
    await until(() => st()?.pixels != null, 'r 的像素取回来');
    expect(fake.peak, 1);
    expect(fake.log, ['开始 exp.ARW', '解完 exp.ARW', '开始 r.ARW', '解完 r.ARW']);
  });

  test('空闲的解码进行中导出来了：它被取消，导出先解；之后它重新等空闲、把像素取回来', () async {
    await cached('r');
    fake.ms = 600;
    await select(raw('r'));
    await until(() => fake.started == 1, '空闲的解码开始');
    final export = exportDecode('exp');
    await until(() => fake.cancelled == 1, '空闲的解码被取消');
    await export;
    fake.ms = 100;
    await until(() => st()?.pixels != null, 'r 的像素取回来');
    expect(fake.peak, 1);
    expect(fake.log, ['开始 r.ARW', '取消 r.ARW', '开始 exp.ARW', '解完 exp.ARW', '开始 r.ARW', '解完 r.ARW']);
  });

  test('放大要用像素（requestFullSource）时导出在解码：等它解完就开始，不叠加，也不被导出取消', () async {
    await cached('r');
    await cached('q');
    // 空闲永远等不到：只有「现在就要用」能让它开始
    pixelReloadIdle = const Duration(seconds: 30);
    fake.ms = 500;
    final export = exportDecode('exp');
    await until(() => fake.started == 1, '导出开始解');
    await select(raw('r'));
    await until(() => st()?.path == raw('r'), 'r 出图');
    notifier().requestFullSource();
    await _wait(150);
    expect(fake.started, 1, reason: '导出还在解（${fake.log}）');
    await export;
    await until(() => st()?.pixels != null, 'r 的像素取回来', ms: 2000);
    expect(fake.peak, 1);
    expect(fake.log, ['开始 exp.ARW', '解完 exp.ARW', '开始 r.ARW', '解完 r.ARW']);

    // 反过来：现在就要用的那一次在解，导出来了——不取消它，等它解完
    fake.log.clear();
    await select(raw('q'));
    await until(() => st()?.path == raw('q'), 'q 出图');
    notifier().requestFullSource();
    await until(() => fake.log.contains('开始 q.ARW'), 'q 的解码开始');
    await exportDecode('exp2');
    expect(fake.log, ['开始 q.ARW', '解完 q.ARW', '开始 exp2.ARW', '解完 exp2.ARW']);
    expect(fake.peak, 1);
    expect(fake.cancelled, 0);
  });

  test('应用在后台：空闲的解码不开始；回到前台重新计时', () async {
    await cached('r');
    c.read(appForegroundProvider.notifier).set(false);
    await select(raw('r'));
    await until(() => st()?.path == raw('r'), 'r 出图');
    await _wait(900);
    expect(fake.started, 0, reason: '后台不开始空闲的解码');
    c.read(appForegroundProvider.notifier).set(true);
    final sw = Stopwatch()..start();
    await until(() => fake.started == 1, '回到前台之后开始');
    expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(130), reason: '回到前台重新计时（空闲 150 ms）');
    await until(() => st()?.pixels != null, '像素取回来');
  });

  test('空闲的解码进行中应用进了后台：取消，回到前台再取；现在就要用的不取消', () async {
    await cached('r');
    await cached('q');
    fake.ms = 600;
    await select(raw('r'));
    await until(() => fake.started == 1, '空闲的解码开始');
    c.read(appForegroundProvider.notifier).set(false);
    await until(() => fake.cancelled == 1, '进后台：取消');
    await _wait(500);
    expect(fake.started, 1, reason: '后台不重新开始');
    expect(st()!.pixels, isNull);
    fake.ms = 100;
    c.read(appForegroundProvider.notifier).set(true);
    await until(() => st()?.pixels != null, '回到前台之后取回来');
    expect(fake.started, 2);

    // 现在就要用的（用户放大了）：进后台不取消
    fake.ms = 400;
    await select(raw('q'));
    await until(() => st()?.path == raw('q'), 'q 出图');
    notifier().requestFullSource();
    await until(() => fake.started == 3, 'q 的解码开始');
    c.read(appForegroundProvider.notifier).set(false);
    await until(() => st()?.pixels != null, 'q 的像素取回来');
    expect(fake.cancelled, 1, reason: '没有再取消');
    c.read(appForegroundProvider.notifier).set(true);
  });

  test('桌面（不限制）：解码不排队，空闲的那一次不让导出', () async {
    RawDecodeSlot.enabled = false;
    fake.ms = 200;
    final a = exportDecode('x'), b = exportDecode('y');
    await until(() => fake.started == 2, '两次都开始');
    expect(fake.peak, 2);
    await Future.wait([a, b]);
    expect(RawDecodeSlot.instance.busy, isFalse);
  });

  test('名额：先来先得；轮到空闲的那一次时后面有人在等，它让出去', () async {
    final slot = RawDecodeSlot.instance;
    final order = <String>[];
    final gate = Completer<void>();
    final first = slot.run(() async {
      order.add('甲 开始');
      await gate.future;
      order.add('甲 结束');
    });
    // 空闲的排在导出前面：轮到它时导出在等，它让
    final idle = slot.run(() async => order.add('空闲 开始'), idle: () => true);
    final export = slot.run(() async => order.add('导出 开始'), preemptsIdle: true);
    expect(slot.busy, isTrue);
    gate.complete();
    await first;
    await expectLater(idle, throwsA(isA<RawDecodeCancelled>()));
    await export;
    expect(order, ['甲 开始', '甲 结束', '导出 开始']);
    expect(slot.busy, isFalse);
  });

  // ── ImageNotifier 后台解码的几个小问题（阶段 6 审查的收尾，第 14 项 d / e / f；桌面的分支：不限名额）──

  test('PPG → AHD 换图：旧的缩小图上不再挂着已经放手的像素（第 14 项 d）', () async {
    RawDecodeSlot.enabled = false;
    upgradeRawToAhd = true;
    pixelReloadIdle = null;
    fake.ms = 40;
    await select(raw('a'));
    await until(() => st()?.path == raw('a') && st()?.pixels != null, 'a 的 PPG 出图');
    final ppgImage = st()!.uiImage, ppgPixels = st()!.pixels!;
    expect(st()!.demosaic, Demosaic.ppg);
    expect(identical(SourcePixels.of(ppgImage), ppgPixels), isTrue);
    // 有一次渲染正拿着 PPG 的像素（换图的那一刻它们还没有真的释放）
    ppgPixels.retain();
    addTearDown(ppgPixels.release);
    await until(() => st()?.demosaic == Demosaic.ahd, '换成 AHD', ms: 8000);
    expect(identical(st()!.uiImage, ppgImage), isFalse);
    expect(SourcePixels.of(st()!.uiImage), isNotNull);
    expect(SourcePixels.of(ppgImage), isNull, reason: 'ImageNotifier 已经放手的像素要从旧图上摘下来');
  });

  test('后台取回像素的 PPG 解码出错（不是取消）：不接着安排 AHD（第 14 项 e）', () async {
    RawDecodeSlot.enabled = false;
    upgradeRawToAhd = true;
    pixelReloadIdle = null;
    fake.ms = 40;
    fake.fails = (name, ahd) => !ahd;
    await cached('r');
    await select(raw('r'));
    await until(() => fake.log.contains('出错 r.ARW'), 'PPG 解码出错');
    // AHD 本来在 1.5 s 之后开始
    await _wait(kAhdUpgradeDelay.inMilliseconds + 500);
    expect(fake.ahd.where((a) => a), isEmpty, reason: 'PPG 没解出来：不该再解一次 AHD（${fake.log}）');
    expect(st()!.pixels, isNull);
    expect(st()!.path, raw('r'), reason: '缩小图照常显示着');
  });

  test('取回像素的解码还在等那 300 ms 时「现在就要用」：不再等（第 14 项 f）', () async {
    RawDecodeSlot.enabled = false;
    pixelReloadIdle = null;
    await cached('r');
    await select(raw('r'));
    await until(() => st()?.path == raw('r'), 'r 从解码缓存出图');
    expect(fake.started, 0);
    final sw = Stopwatch()..start();
    notifier().requestFullSource();
    await until(() => fake.started == 1, '解码开始');
    expect(sw.elapsedMilliseconds, lessThan(150), reason: '用到不等：不把 kPixelReloadDelay（300 ms）等完');
    await until(() => st()?.pixels != null, '像素取回来');
    expect(fake.started, 1, reason: '同一张图只解一次');
  });

  test('Exporter.exportDocument 的解码走同一个名额', () async {
    final shaders = await loadShaderRegistry();
    final dir = await Directory.systemTemp.createTemp('e4pix_slot_export_');
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } on FileSystemException catch (_) {}
    });
    fake.ms = 300;
    // 界面那边正在解一张（用户在等的）：导出等它
    unawaited(select(raw('a')));
    await until(() => fake.started == 1, 'a 开始解');
    final file = await Exporter.exportDocument(
      inputPath: raw('exp'),
      outputDir: dir.path,
      filenameTemplate: 'out',
      seq: 0,
      usedNames: {},
      format: ExportFormat.png,
      shaders: shaders,
      document: null,
      writeExif: false,
    );
    expect(file.existsSync(), isTrue);
    expect(fake.peak, 1, reason: '${fake.log}');
    expect(fake.log, ['开始 a.ARW', '解完 a.ARW', '开始 exp.ARW', '解完 exp.ARW']);
    expect(fake.ahd, [false, true], reason: '导出用 AHD');
  });
}
