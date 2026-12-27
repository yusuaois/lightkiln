// The slot for full-size decodes.
//
// A full-size decode needs 16 bytes per pixel at its peak (about 1 GB for 61 megapixels). On
// Android only one may run at a time in the whole process: `ImageNotifier` (opening, fetching
// pixels back) and the export share one slot (`RawDecodeSlot`).
//
// - While an export decodes, the idle decode that fetches pixels back does not start.
// - When the user needs the pixels (`requestFullSource`), it waits for the decode of the export
//   instead of running beside it.
// - When an export wants to start, a running idle decode is canceled.
// - When the app goes to the background, idle decodes that are not needed at once are canceled, and
//   their timer starts again in the foreground.
// - Desktops have no limit.
//
// Host tests have no native library, so the decode is faked (`RawFullDecoder.debugDecode`) and
// counts how many run at the same time. `RawDecodeSlot.enabled` turns on the Android branch, since
// `Platform.isAndroid` is false in flutter_test. ImageNotifier and the scheduler are real. "Decode
// of the export" is the entry point used by the export (`preemptsIdle: true`), and the last case
// checks that `Exporter.exportDocument` uses it.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/geometry/source_info.dart';
import 'package:lightkiln/native/raw_bridge.dart';
import 'package:lightkiln/render/cache/decoded_image_cache.dart';
import 'package:lightkiln/render/export/exporter.dart';
import 'package:lightkiln/render/source_pixels.dart';
import 'package:lightkiln/services/image/image_loader.dart';
import 'package:lightkiln/services/image/raw_full_decode.dart';
import 'package:lightkiln/state/providers.dart';

import 'helpers/log_lines.dart';
import 'helpers/render_helpers.dart';

const int _w = 96, _h = 64;

/// Fake full-size decode: returns 96×64 pixels after [ms] milliseconds. After a cancel the "native
/// side" returns 20 ms later.
class _FakeDecoder {
  int inFlight = 0, peak = 0, started = 0, cancelled = 0, finished = 0;
  int ms = 150;
  final log = <String>[];
  final ahd = <bool>[];

  /// This decode ends with an error, not a cancel.
  bool Function(String name, bool ahd)? fails;

  ({Future<RawFullDecoded> result, void Function() cancel}) call(String path, {required bool ahd}) {
    final name = p.basename(path);
    inFlight++;
    started++;
    if (inFlight > peak) peak = inFlight;
    log.add('start $name');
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
          log.add('cancel $name');
          done.completeError(const RawDecodeCancelled());
          return;
        }
      }
      inFlight--;
      if (fails?.call(name, ahd) ?? false) {
        log.add('error $name');
        done.completeError(StateError('fake decode error'));
        return;
      }
      finished++;
      log.add('done $name');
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
      if (sw.elapsedMilliseconds > ms) fail('$what: not reached within $ms ms (decode log: ${fake.log})');
      await _wait(10);
    }
  }

  /// Decode of an "export": the entry point of the export, with the result released after use.
  Future<void> exportDecode(String name) async {
    final r = await RawFullDecoder.decode(raw(name), ahd: true, preemptsIdle: true).result;
    r.pixels.release();
  }

  /// Puts the reduced image of a RAW, without pixels, into the decode cache, so that opening it
  /// fetches the pixels in the background.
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
    // ImageNotifier needs shaders for the reduced image.
    await loadShaderRegistry();
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    fake = _FakeDecoder();
    RawFullDecoder.debugDecode = fake.call;
    RawDecodeSlot.enabled = true; // The Android branch.
    upgradeRawToAhd = false;
    pixelReloadIdle = const Duration(milliseconds: 150);
    DecodedImageCache.instance.setCapacity(8);
    c = ProviderContainer();
    c.listen(imageNotifierProvider, (_, _) {});
    await c.read(shaderRegistryProvider.future);
    addTearDown(() async {
      // Switch to "no photo", which ends the wait loops in the background.
      await select(null);
      await until(() => fake.inFlight == 0 && notifier().debugDecodesInFlight == 0, 'cleanup');
      await _wait(150);
      c.dispose();
      DecodedImageCache.instance.clear();
      RawFullDecoder.debugDecode = null;
      RawDecodeSlot.enabled = wasEnabled;
      pixelReloadIdle = wasIdle;
      upgradeRawToAhd = wasAhd;
    });
  });

  test('the log says which photo is opened and when it is shown, or why it is not', () async {
    fake.fails = (name, ahd) => name.startsWith('bad');
    final lines = await logLines(() async {
      for (final name in ['a', 'bad', 'a']) {
        await select(raw(name));
        await until(() => st()?.path == raw(name) || name == 'bad' && c.read(imageNotifierProvider).hasError, name);
      }
    });
    expect(lines.where((line) => line.startsWith('[Photo]')), [
      '[Photo] open "a.ARW"',
      matches(r'^\[Photo\] "a.ARW" is shown after \d+ ms, \d+ MB used'),
      '[Photo] open "bad.ARW"',
      // A mistake in the program comes with its stack trace.
      allOf(startsWith('[Photo] cannot open "bad.ARW": Bad state: fake decode error\n'), contains('_FakeDecoder.call')),
      '[Photo] open "a.ARW", decoded before',
    ]);
  });

  test('changing photos in a row: the next decode starts only after the previous one returned from the native side, and only one runs at any time', () async {
    fake.ms = 250;
    unawaited(select(raw('a')));
    await until(() => fake.started == 1, 'a starts decoding');
    unawaited(select(raw('b')));
    await _wait(15);
    unawaited(select(raw('c')));
    await until(() => st()?.path == raw('c') && st()?.pixels != null, 'c is shown');
    expect(fake.peak, 1, reason: '${fake.log}');
    expect(fake.log.first, 'start a.ARW');
    expect(fake.log, contains('cancel a.ARW'));
    expect(fake.log.indexOf('start c.ARW'), greaterThan(fake.log.indexOf('cancel a.ARW')), reason: '${fake.log}');
    expect(fake.log.last, 'done c.ARW');
  });

  test('opening a RAW while an export decodes: waits for the export instead of running beside it', () async {
    fake.ms = 300;
    final export = exportDecode('exp');
    await until(() => fake.started == 1, 'the export starts decoding');
    unawaited(select(raw('a')));
    await _wait(120);
    expect(fake.started, 1, reason: 'the export is still decoding, so a does not start (${fake.log})');
    await export;
    await until(() => st()?.path == raw('a') && st()?.pixels != null, 'a is shown');
    expect(fake.peak, 1);
    expect(fake.log, ['start exp.ARW', 'done exp.ARW', 'start a.ARW', 'done a.ARW']);
  });

  test('while an export decodes, the idle decode that fetches pixels back does not start; it starts once the export is done and the app is idle', () async {
    await cached('r');
    fake.ms = 900;
    final export = exportDecode('exp');
    await until(() => fake.started == 1, 'the export starts decoding');
    await select(raw('r'));
    await until(() => st()?.path == raw('r'), 'r is shown from the decode cache');
    expect(st()!.pixels, isNull);
    // Fetching the pixels would normally start after 300 ms plus 150 ms of idle time.
    await _wait(650);
    expect(fake.started, 1, reason: 'the export is still decoding, so the idle decode does not start (${fake.log})');
    await export;
    fake.ms = 100;
    await until(() => st()?.pixels != null, 'the pixels of r are back');
    expect(fake.peak, 1);
    expect(fake.log, ['start exp.ARW', 'done exp.ARW', 'start r.ARW', 'done r.ARW']);
  });

  test('an export arrives during an idle decode: that one is canceled and the export goes first; later it waits for idle time again and fetches the pixels', () async {
    await cached('r');
    fake.ms = 600;
    await select(raw('r'));
    await until(() => fake.started == 1, 'the idle decode starts');
    final export = exportDecode('exp');
    await until(() => fake.cancelled == 1, 'the idle decode is canceled');
    await export;
    fake.ms = 100;
    await until(() => st()?.pixels != null, 'the pixels of r are back');
    expect(fake.peak, 1);
    expect(fake.log, ['start r.ARW', 'cancel r.ARW', 'start exp.ARW', 'done exp.ARW', 'start r.ARW', 'done r.ARW']);
  });

  test('zooming in needs the pixels (requestFullSource) while an export decodes: starts once the export is done, not beside it, and the export does not cancel it', () async {
    await cached('r');
    await cached('q');
    // Idle time never comes, so only an immediate need can start it.
    pixelReloadIdle = const Duration(seconds: 30);
    fake.ms = 500;
    final export = exportDecode('exp');
    await until(() => fake.started == 1, 'the export starts decoding');
    await select(raw('r'));
    await until(() => st()?.path == raw('r'), 'r is shown');
    notifier().requestFullSource();
    await _wait(150);
    expect(fake.started, 1, reason: 'the export is still decoding (${fake.log})');
    await export;
    await until(() => st()?.pixels != null, 'the pixels of r are back', ms: 2000);
    expect(fake.peak, 1);
    expect(fake.log, ['start exp.ARW', 'done exp.ARW', 'start r.ARW', 'done r.ARW']);

    // The other way round: an export arrives while a decode that is needed at once is running. It
    // waits instead of canceling it.
    fake.log.clear();
    await select(raw('q'));
    await until(() => st()?.path == raw('q'), 'q is shown');
    notifier().requestFullSource();
    await until(() => fake.log.contains('start q.ARW'), 'q starts decoding');
    await exportDecode('exp2');
    expect(fake.log, ['start q.ARW', 'done q.ARW', 'start exp2.ARW', 'done exp2.ARW']);
    expect(fake.peak, 1);
    expect(fake.cancelled, 0);
  });

  test('app in the background: idle decodes do not start, and their timer starts again in the foreground', () async {
    await cached('r');
    c.read(appForegroundProvider.notifier).set(false);
    await select(raw('r'));
    await until(() => st()?.path == raw('r'), 'r is shown');
    await _wait(900);
    expect(fake.started, 0, reason: 'no idle decode starts in the background');
    c.read(appForegroundProvider.notifier).set(true);
    final sw = Stopwatch()..start();
    await until(() => fake.started == 1, 'starts after the return to the foreground');
    expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(130), reason: 'the timer starts again in the foreground (150 ms idle)');
    await until(() => st()?.pixels != null, 'the pixels are back');
  });

  test('the app goes to the background during an idle decode: canceled, and fetched again in the foreground; one that is needed at once is not canceled', () async {
    await cached('r');
    await cached('q');
    fake.ms = 600;
    await select(raw('r'));
    await until(() => fake.started == 1, 'the idle decode starts');
    c.read(appForegroundProvider.notifier).set(false);
    await until(() => fake.cancelled == 1, 'canceled in the background');
    await _wait(500);
    expect(fake.started, 1, reason: 'does not restart in the background');
    expect(st()!.pixels, isNull);
    fake.ms = 100;
    c.read(appForegroundProvider.notifier).set(true);
    await until(() => st()?.pixels != null, 'fetched after the return to the foreground');
    expect(fake.started, 2);

    // Needed at once (the user zoomed in): not canceled in the background.
    fake.ms = 400;
    await select(raw('q'));
    await until(() => st()?.path == raw('q'), 'q is shown');
    notifier().requestFullSource();
    await until(() => fake.started == 3, 'q starts decoding');
    c.read(appForegroundProvider.notifier).set(false);
    await until(() => st()?.pixels != null, 'the pixels of q are back');
    expect(fake.cancelled, 1, reason: 'nothing else was canceled');
    c.read(appForegroundProvider.notifier).set(true);
  });

  test('desktop (no limit): decodes do not queue, and the idle one does not give way to an export', () async {
    RawDecodeSlot.enabled = false;
    fake.ms = 200;
    final a = exportDecode('x'), b = exportDecode('y');
    await until(() => fake.started == 2, 'both start');
    expect(fake.peak, 2);
    await Future.wait([a, b]);
    expect(RawDecodeSlot.instance.busy, isFalse);
  });

  test('slot: first come, first served; an idle decode whose turn comes while others wait gives way', () async {
    final slot = RawDecodeSlot.instance;
    final order = <String>[];
    final gate = Completer<void>();
    final first = slot.run(() async {
      order.add('A start');
      await gate.future;
      order.add('A end');
    });
    // The idle one is queued before the export. When its turn comes the export is waiting, so it
    // gives way.
    final idle = slot.run(() async => order.add('idle start'), idle: () => true);
    final export = slot.run(() async => order.add('export start'), preemptsIdle: true);
    expect(slot.busy, isTrue);
    gate.complete();
    await first;
    await expectLater(idle, throwsA(isA<RawDecodeCancelled>()));
    await export;
    expect(order, ['A start', 'A end', 'export start']);
    expect(slot.busy, isFalse);
  });

  // ---- Background decodes of ImageNotifier, in the desktop branch without a slot limit ----

  test('from the PPG image to the AHD image: the old reduced image no longer holds pixels that were released', () async {
    RawDecodeSlot.enabled = false;
    upgradeRawToAhd = true;
    pixelReloadIdle = null;
    fake.ms = 40;
    await select(raw('a'));
    await until(() => st()?.path == raw('a') && st()?.pixels != null, 'the PPG image of a is shown');
    final ppgImage = st()!.uiImage, ppgPixels = st()!.pixels!;
    expect(st()!.demosaic, Demosaic.ppg);
    expect(identical(SourcePixels.of(ppgImage), ppgPixels), isTrue);
    // A render still holds the PPG pixels, so they are not really freed when the image changes.
    ppgPixels.retain();
    addTearDown(ppgPixels.release);
    await until(() => st()?.demosaic == Demosaic.ahd, 'changes to AHD', ms: 8000);
    expect(identical(st()!.uiImage, ppgImage), isFalse);
    expect(SourcePixels.of(st()!.uiImage), isNotNull);
    expect(SourcePixels.of(ppgImage), isNull, reason: 'pixels that ImageNotifier released must be detached from the old image');
  });

  test('the PPG decode that fetches pixels back fails (not canceled): no AHD decode is scheduled', () async {
    RawDecodeSlot.enabled = false;
    upgradeRawToAhd = true;
    pixelReloadIdle = null;
    fake.ms = 40;
    fake.fails = (name, ahd) => !ahd;
    await cached('r');
    await select(raw('r'));
    await until(() => fake.log.contains('error r.ARW'), 'the PPG decode fails');
    // AHD would normally start after 1.5 s.
    await _wait(kAhdUpgradeDelay.inMilliseconds + 500);
    expect(fake.ahd.where((a) => a), isEmpty, reason: 'PPG failed, so AHD must not be decoded (${fake.log})');
    expect(st()!.pixels, isNull);
    expect(st()!.path, raw('r'), reason: 'the reduced image is still shown');
  });

  test('the pixels are needed at once while their decode is still in its 300 ms delay: it starts without waiting', () async {
    RawDecodeSlot.enabled = false;
    pixelReloadIdle = null;
    await cached('r');
    await select(raw('r'));
    await until(() => st()?.path == raw('r'), 'r is shown from the decode cache');
    expect(fake.started, 0);
    final sw = Stopwatch()..start();
    notifier().requestFullSource();
    await until(() => fake.started == 1, 'the decode starts');
    expect(sw.elapsedMilliseconds, lessThan(150), reason: 'does not wait out kPixelReloadDelay (300 ms)');
    await until(() => st()?.pixels != null, 'the pixels are back');
    expect(fake.started, 1, reason: 'one photo is decoded only once');
  });

  test('Exporter.exportDocument decodes through the same slot', () async {
    final shaders = await loadShaderRegistry();
    final dir = await Directory.systemTemp.createTemp('lightkiln_slot_export_');
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } on FileSystemException catch (_) {}
    });
    fake.ms = 300;
    // The UI is decoding a photo the user waits for, so the export waits.
    unawaited(select(raw('a')));
    await until(() => fake.started == 1, 'a starts decoding');
    final file = await Exporter.exportDocument(
      inputPath: raw('exp'),
      outputDir: dir.path,
      filenameTemplate: 'out',
      seq: 0,
      format: ExportFormat.png,
      shaders: shaders,
      document: null,
      writeExif: false,
    );
    expect(file.existsSync(), isTrue);
    expect(fake.peak, 1, reason: '${fake.log}');
    expect(fake.log, ['start a.ARW', 'done a.ARW', 'start exp.ARW', 'done exp.ARW']);
    expect(fake.ahd, [false, true], reason: 'the export uses AHD');
  });
}
