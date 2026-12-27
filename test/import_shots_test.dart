// Importing photos (ShotsNotifier.addFiles, onNewShot): a thumbnail that arrives does not touch
// edits made meanwhile, a path is listed once, a photo that is not in the list yet is never
// selected, and thumbnails are decoded at a width of 512.
//
// Photos have fake content, or real PNG data where the disposal of thumbnails matters. A
// SourceProbe hook gives the grid. TetheredShot.debugThumbnailGate holds back thumbnails, and
// holding back SourceProbe delays reading an edit file, since only photos with one are probed.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img_pkg;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/adjustment_params.dart';
import 'package:lightkiln/core/models/tethered_shot.dart';
import 'package:lightkiln/native/raw_bridge.dart';
import 'package:lightkiln/persistence/codec_v2/sidecar_v2_io.dart';
import 'package:lightkiln/persistence/sidecar_envelope.dart';
import 'package:lightkiln/services/image/image_loader.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';

import 'helpers/log_lines.dart';

const _grid = SourceInfo(600, 400);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('list', () {
    late Directory dir;
    late ProviderContainer c;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      SourceProbe.debugClear();
      SourceProbe.debugOverride = (_) async => _grid;
      dir = await Directory.systemTemp.createTemp('lightkiln_import_');
      c = ProviderContainer(
        overrides: [
          activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
        ],
      );
      c.listen(documentProvider, (_, _) {});
      addTearDown(() async {
        TetheredShot.debugThumbnailGate = null;
        await c.read(sidecarSyncProvider.notifier).settle();
        c.dispose();
        SourceProbe.debugOverride = null;
        SourceProbe.debugClear();
        if (await dir.exists()) await dir.delete(recursive: true);
      });
    });

    String photo(String name, {bool real = false}) {
      final path = p.join(dir.path, name);
      File(path).writeAsBytesSync(real ? img_pkg.encodePng(img_pkg.Image(width: 8, height: 6)) : [0, 1, 2, 3]);
      return path;
    }

    /// An edit file from an earlier session.
    void putSidecar(String path, {double exposure = 1.0, int rating = 3}) =>
        File(SidecarV2Io.sidecarPath(path)).writeAsStringSync(
          jsonEncode({
            'version': kSidecarVersion,
            'params': AdjustmentParams(exposure: exposure).toJson(),
            'rating': rating,
            'flag': 'none',
          }),
        );

    ({double exposure, double contrast, int rating, String flag}) onDisk(String path) {
      final json = jsonDecode(File(SidecarV2Io.sidecarPath(path)).readAsStringSync()) as Map<String, dynamic>;
      final develop = (json['document'] as Map)['develop'] as Map;
      return (
        exposure: (develop['exposure'] as num?)?.toDouble() ?? 0,
        contrast: (develop['contrast'] as num?)?.toDouble() ?? 0,
        rating: json['rating'] as int,
        flag: json['flag'] as String,
      );
    }

    ShotsNotifier shots() => c.read(shotsNotifierProvider.notifier);
    List<String> listed() => [for (final s in c.read(shotsNotifierProvider)) p.basename(s.path)];
    String? active() => switch (c.read(activeShotPathProvider)) {
      null => null,
      final path => p.basename(path),
    };
    void select(String path) => c.read(selectShotProvider)(shots().shotByPath(path)!);
    void edit(DevelopParams Function(DevelopParams) f) =>
        c.read(documentProvider.notifier).apply((d) => d.copyWith(develop: f(d.develop)));
    double? docExposure() => c.read(documentProvider).doc?.develop.exposure;
    Future<void> settle() => c.read(sidecarSyncProvider.notifier).settle();

    /// Holds back the thumbnail of [path]: once decoded it stays in [held] until [release].
    ({Completer<ui.Image?> held, Completer<void> release}) holdThumbnail(String path) {
      final gate = (held: Completer<ui.Image?>(), release: Completer<void>());
      final before = TetheredShot.debugThumbnailGate;
      TetheredShot.debugThumbnailGate = (q, thumbnail) async {
        if (q != path) return before?.call(q, thumbnail);
        gate.held.complete(thumbnail);
        await gate.release.future;
      };
      return gate;
    }

    /// Holds back reading edit files, for photos that have one.
    Completer<void> holdReading() {
      final release = Completer<void>();
      SourceProbe.debugOverride = (_) async {
        await release.future;
        return _grid;
      };
      return release;
    }

    test('a rating and edits made before the thumbnail arrives are kept and can be saved', () async {
      final a = photo('a.jpg'), b = photo('b.jpg');
      final gateA = holdThumbnail(a), gateB = holdThumbnail(b);
      final done = shots().addFiles([a, b]);
      await gateA.held.future;

      shots().updateRating(b, 4);
      select(b);
      edit((d) => d.copyWith(exposure: 0.5));
      gateA.release.complete();
      gateB.release.complete();
      await done;

      final shot = shots().shotByPath(b)!;
      expect(shot.rating, 4);
      expect(shot.document?.develop.exposure, 0.5);
      expect(shot.error, isNotNull, reason: 'the thumbnail error is added');
      await settle();
      expect(onDisk(b), (exposure: 0.5, contrast: 0.0, rating: 4, flag: 'none'));

      edit((d) => d.copyWith(contrast: 0.25));
      shots().updateFlag(b, ShotFlag.pick);
      await settle();
      expect(onDisk(b), (exposure: 0.5, contrast: 0.25, rating: 4, flag: 'pick'));
    });

    test('the same for a new tethered photo', () async {
      final a = photo('a.jpg');
      final gate = holdThumbnail(a);
      final done = shots().onNewShot(File(a));
      await gate.held.future;

      shots().updateRating(a, 4);
      edit((d) => d.copyWith(exposure: 0.5));
      gate.release.complete();
      await done;

      final shot = shots().shotByPath(a)!;
      expect(shot.rating, 4);
      expect(shot.document?.develop.exposure, 0.5);
      expect(shot.error, isNotNull);

      edit((d) => d.copyWith(contrast: 0.25));
      shots().updateFlag(a, ShotFlag.pick);
      await settle();
      expect(onDisk(a), (exposure: 0.5, contrast: 0.25, rating: 4, flag: 'pick'));
    });

    test('importing the same photos again while they are being read: listed once, saved edits appear, later edits can be saved', () async {
      final a = photo('a.jpg'), b = photo('b.jpg');
      putSidecar(a);
      putSidecar(b, exposure: 2.0);
      final reading = holdReading();
      final first = shots().addFiles([a, b]);
      final second = shots().addFiles([a, b]);
      await pumpEventQueue();
      expect(active(), isNull, reason: 'a photo that is not in the list yet is not selected');
      reading.complete();
      await Future.wait([first, second]);

      expect(listed(), ['a.jpg', 'b.jpg']);
      expect(active(), 'a.jpg');
      expect(docExposure(), 1.0);
      expect(shots().shotByPath(b)!.document?.develop.exposure, 2.0);

      edit((d) => d.copyWith(exposure: 0.5));
      await settle();
      expect(onDisk(a), (exposure: 0.5, contrast: 0.0, rating: 3, flag: 'none'));
    });

    test('all still being read: nothing is selected, and the earlier import is not awaited', () async {
      final a = photo('a.jpg');
      putSidecar(a);
      final reading = holdReading();
      final first = shots().addFiles([a]);
      await shots().addFiles([a]).timeout(const Duration(seconds: 5));
      expect(active(), isNull);
      expect(c.read(activeFilePathProvider), isNull);
      reading.complete();
      await first;
      expect(listed(), ['a.jpg']);
      expect(active(), 'a.jpg');
    });

    test('one photo already listed and the rest being read: the listed one is selected', () async {
      final a = photo('a.jpg'), b = photo('b.jpg'), d = photo('d.jpg');
      await shots().addFiles([a, b]);
      expect(active(), 'a.jpg');
      putSidecar(d);
      final reading = holdReading();
      final first = shots().addFiles([d]);
      await shots().addFiles([d, b]).timeout(const Duration(seconds: 5));
      expect(active(), 'b.jpg');
      expect(c.read(activeFilePathProvider), b);
      reading.complete();
      await first;
      expect(listed(), ['a.jpg', 'b.jpg', 'd.jpg']);
      expect(active(), 'd.jpg', reason: 'once the earlier import is done, its first photo is selected');
    });

    test('the log says how many files were taken and which thumbnails failed', () async {
      final a = photo('a.png', real: true), bad = photo('bad 1.png'), twin = photo('a.arw');
      final lines = await logLines(() async {
        await shots().addFiles([a]);
        await shots().addFiles([a, bad, twin]);
      });
      expect(lines.where((line) => line.startsWith('[Import]')), [
        '[Import] 1 files: 1 new, 0 listed already, 0 left out by rawPriority',
        matches(r'^\[Import\] thumbnails read, \d+ ms$'),
        '[Import] 3 files: 2 new, 0 listed already, 1 left out by rawPriority',
        matches(r'^\[Import\] thumbnails read, \d+ ms, 2 failed: "bad 1.png" .+, "a.arw" .+'),
      ]);
    });

    test('the same path given twice in one import is listed once', () async {
      final a = photo('a.jpg'), b = photo('b.jpg');
      await shots().addFiles([a, b, a]);
      expect(listed(), ['a.jpg', 'b.jpg']);
    });

    test('a tethered photo with the same path during an import is listed once, and so is the reverse', () async {
      final a = photo('a.jpg'), b = photo('b.jpg');
      putSidecar(a);
      putSidecar(b);
      var reading = holdReading();
      final importing = shots().addFiles([a]);
      final arriving = shots().onNewShot(File(a));
      await pumpEventQueue();
      reading.complete();
      await Future.wait([importing, arriving]);
      expect(listed(), ['a.jpg']);

      reading = holdReading();
      final arriving2 = shots().onNewShot(File(b));
      final importing2 = shots().addFiles([b]);
      await pumpEventQueue();
      expect(active(), 'a.jpg');
      reading.complete();
      await Future.wait([arriving2, importing2]);
      expect(listed(), ['a.jpg', 'b.jpg']);
      expect(active(), 'b.jpg');
      expect(docExposure(), 1.0);
    });

    test('a tethered photo that is already listed is only selected, with its edits unchanged', () async {
      final a = photo('a.jpg'), b = photo('b.jpg');
      await shots().addFiles([a, b]);
      edit((d) => d.copyWith(exposure: 0.5));
      select(b);
      await shots().onNewShot(File(a));
      expect(listed(), ['a.jpg', 'b.jpg']);
      expect(active(), 'a.jpg');
      expect(c.read(activeFilePathProvider), a);
      expect(docExposure(), 0.5);
    });

    test('an error while reading is reported, and later imports work', () async {
      final a = photo('a.jpg'), b = photo('b.jpg');
      putSidecar(a);
      putSidecar(b);
      SourceProbe.debugOverride = (_) async => throw StateError('unreadable');
      await expectLater(shots().addFiles([a]), throwsStateError);
      await expectLater(shots().onNewShot(File(b)), throwsStateError);
      expect(listed(), isEmpty);

      SourceProbe.debugClear();
      SourceProbe.debugOverride = (_) async => _grid;
      await shots().addFiles([a]);
      await shots().onNewShot(File(b));
      expect(listed(), ['a.jpg', 'b.jpg']);
    });

    test('a photo removed from the list before its thumbnail arrives: no error, and the thumbnail is disposed', () async {
      final a = photo('a.png', real: true), b = photo('b.png', real: true);
      var gate = holdThumbnail(a);
      var done = shots().addFiles([a]);
      final imported = (await gate.held.future)!;
      shots().clear();
      gate.release.complete();
      await done;
      expect(listed(), isEmpty);
      expect(imported.debugDisposed, isTrue);

      gate = holdThumbnail(b);
      done = shots().onNewShot(File(b));
      final arrived = (await gate.held.future)!;
      shots().clear();
      gate.release.complete();
      await done;
      expect(listed(), isEmpty);
      expect(arrived.debugDisposed, isTrue);
    });

    test('removed and imported again: the first thumbnail does not replace the second', () async {
      final a = photo('a.png', real: true);
      final gate = holdThumbnail(a);
      final first = shots().addFiles([a]);
      final late = (await gate.held.future)!;
      shots().clear();
      TetheredShot.debugThumbnailGate = null;
      await shots().addFiles([a]);
      final shown = shots().shotByPath(a)!.thumbnail!;
      gate.release.complete();
      await first;
      expect(shots().shotByPath(a)!.thumbnail, same(shown));
      expect(shown.debugDisposed, isFalse);
      expect(late.debugDisposed, isTrue);
    });
  });

  test('standard photo thumbnail: reduced only when wider than requested, never enlarged', () async {
    final dir = Directory.systemTemp.createTempSync('lightkiln_thumbnail_');
    addTearDown(() => dir.deleteSync(recursive: true));
    Future<(int, int)> sizeOf(int width, int height, {int? limit}) async {
      final path = p.join(dir.path, '$width.png');
      File(path).writeAsBytesSync(img_pkg.encodePng(img_pkg.Image(width: width, height: height)));
      final (:thumbnail, :error) = limit == null
          ? await TetheredShot.loadThumbnail(path)
          : await TetheredShot.loadThumbnail(path, width: limit);
      expect(error, isNull);
      try {
        return (thumbnail!.width, thumbnail.height);
      } finally {
        thumbnail?.dispose();
      }
    }

    expect(await sizeOf(1600, 1200), (512, 384));
    expect(await sizeOf(1600, 1200, limit: 320), (320, 240));
    expect(await sizeOf(200, 150), (200, 150));
    expect(await sizeOf(200, 150, limit: 320), (200, 150));
  });

  group('RAW thumbnails', () {
    RawDecodedImage embedded(int width, int height, TypedData pixels, {bool jpeg = false}) => RawDecodedImage(
      width: width,
      height: height,
      channels: 3,
      bitsPerChannel: 8,
      pixels: pixels,
      metadata: ImageLoader.emptyMetadata,
      isJpegEncoded: jpeg,
    );

    Future<(int, int)> sizeOf(RawDecodedImage raw) async {
      final image = (await TetheredShot.decodeEmbedded(raw))!;
      try {
        return (image.width, image.height);
      } finally {
        image.dispose();
      }
    }

    test('an embedded JPEG wider than 512 is decoded at a width of 512', () async {
      final jpeg = img_pkg.encodeJpg(img_pkg.Image(width: 1536, height: 1024));
      expect(await sizeOf(embedded(1536, 1024, jpeg, jpeg: true)), (512, 341));

      final turned = img_pkg.Image(width: 1536, height: 1024)..exif.imageIfd['Orientation'] = 6;
      expect(await sizeOf(embedded(1536, 1024, img_pkg.encodeJpg(turned), jpeg: true)), (512, 768), reason: 'portrait');

      final narrow = img_pkg.encodeJpg(img_pkg.Image(width: 160, height: 120));
      expect(await sizeOf(embedded(160, 120, narrow, jpeg: true)), (160, 120), reason: 'a narrow one is not enlarged');
    });

    test('uncompressed ones are limited to 512 too, with the same colors, and narrow ones are not enlarged', () async {
      final wide = Uint8List(1024 * 512 * 3);
      for (var i = 0; i < wide.length; i += 3) {
        wide[i] = 200;
        wide[i + 1] = 100;
        wide[i + 2] = 50;
      }
      final image = (await TetheredShot.decodeEmbedded(embedded(1024, 512, wide)))!;
      addTearDown(image.dispose);
      expect((image.width, image.height), (512, 256));
      final rgba = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
      expect([for (var i = 0; i < 4; i++) rgba.getUint8(i)], [200, 100, 50, 255]);

      expect(await sizeOf(embedded(160, 120, Uint8List(160 * 120 * 3))), (160, 120));
    });
  });
}
