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

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/core/models/tethered_shot.dart';
import 'package:e4pix/native/raw_bridge.dart';
import 'package:e4pix/persistence/sidecar_envelope.dart';
import 'package:e4pix/services/export/sidecar_service.dart';
import 'package:e4pix/services/image/image_loader.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';

const _grid = SourceInfo(600, 400);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('列表', () {
    late Directory dir;
    late ProviderContainer c;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      SourceProbe.debugClear();
      SourceProbe.debugOverride = (_) async => _grid;
      dir = await Directory.systemTemp.createTemp('e4pix_import_');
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
        File(SidecarService.sidecarPath(path)).writeAsStringSync(
          jsonEncode({
            'version': kSidecarVersion,
            'params': AdjustmentParams(exposure: exposure).toJson(),
            'rating': rating,
            'flag': 'none',
          }),
        );

    ({double exposure, double contrast, int rating, String flag}) onDisk(String path) {
      final json = jsonDecode(File(SidecarService.sidecarPath(path)).readAsStringSync()) as Map<String, dynamic>;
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

    test('缩略图回来之前打的星、做的调整，回来之后还在，也存得上', () async {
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
      expect(shot.error, isNotNull, reason: '缩略图的错误补上了');
      await settle();
      expect(onDisk(b), (exposure: 0.5, contrast: 0.0, rating: 4, flag: 'none'));

      edit((d) => d.copyWith(contrast: 0.25));
      shots().updateFlag(b, ShotFlag.pick);
      await settle();
      expect(onDisk(b), (exposure: 0.5, contrast: 0.25, rating: 4, flag: 'pick'));
    });

    test('联机来的新照片同样', () async {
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

    test('还在读的时候又导入同一批：每张一条，存过的编辑显示出来，之后的修改存得上', () async {
      final a = photo('a.jpg'), b = photo('b.jpg');
      putSidecar(a);
      putSidecar(b, exposure: 2.0);
      final reading = holdReading();
      final first = shots().addFiles([a, b]);
      final second = shots().addFiles([a, b]);
      await pumpEventQueue();
      expect(active(), isNull, reason: '还没进列表的不选中');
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

    test('全都还在读：什么都不选，也不等前一次', () async {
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

    test('给的几张里一张已经在列表里、其余正在读：选中在列表里的那张', () async {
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
      expect(active(), 'd.jpg', reason: '前一次读完，选中它的第一张');
    });

    test('一次里给了两遍同一个路径：只有一条', () async {
      final a = photo('a.jpg'), b = photo('b.jpg');
      await shots().addFiles([a, b, a]);
      expect(listed(), ['a.jpg', 'b.jpg']);
    });

    test('导入途中联机来了同一个路径：只有一条；反过来也是', () async {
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

    test('联机来的已经在列表里：只选中它，编辑不动', () async {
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

    test('读的时候抛错：错误照样出来，之后还能导入', () async {
      final a = photo('a.jpg'), b = photo('b.jpg');
      putSidecar(a);
      putSidecar(b);
      SourceProbe.debugOverride = (_) async => throw StateError('读不出');
      await expectLater(shots().addFiles([a]), throwsStateError);
      await expectLater(shots().onNewShot(File(b)), throwsStateError);
      expect(listed(), isEmpty);

      SourceProbe.debugClear();
      SourceProbe.debugOverride = (_) async => _grid;
      await shots().addFiles([a]);
      await shots().onNewShot(File(b));
      expect(listed(), ['a.jpg', 'b.jpg']);
    });

    test('缩略图回来之前照片被清出列表：不抛错，缩略图释放了', () async {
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

    test('清出列表又导入：前一次的缩略图回来时，不换掉后一次的', () async {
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

  test('标准图的缩略图：比要的宽才缩，窄的不放大', () async {
    final dir = Directory.systemTemp.createTempSync('e4pix_thumbnail_');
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

  group('RAW 的缩略图', () {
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

    test('内嵌的 JPEG 比 512 宽：按宽 512 解码', () async {
      final jpeg = img_pkg.encodeJpg(img_pkg.Image(width: 1536, height: 1024));
      expect(await sizeOf(embedded(1536, 1024, jpeg, jpeg: true)), (512, 341));

      final turned = img_pkg.Image(width: 1536, height: 1024)..exif.imageIfd['Orientation'] = 6;
      expect(await sizeOf(embedded(1536, 1024, img_pkg.encodeJpg(turned), jpeg: true)), (512, 768), reason: '竖拍的');

      final narrow = img_pkg.encodeJpg(img_pkg.Image(width: 160, height: 120));
      expect(await sizeOf(embedded(160, 120, narrow, jpeg: true)), (160, 120), reason: '本来就窄的不放大');
    });

    test('没有压缩的同样限到 512，颜色不变；本来就窄的不放大', () async {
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
