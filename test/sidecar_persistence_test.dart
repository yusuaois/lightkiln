// Infrastructure of the sidecar files, with real files and the real call path (SidecarService.read
// / write, SidecarWriter):
//
// - Damaged JSON is not overwritten, and an edit first renames the original to .corrupt-*.
// - An interrupted write (leftover tmp file, failed rename) leaves the original intact.
// - More than 2 MB of rasters go to side files whose content reads back with the same hash.
// - Unknown entries are byte-identical after a round trip.
// - A failed write to a read-only folder returns an error and shows a notice instead of passing
//   silently.

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:lightkiln/core/constants/raw_formats.dart';
import 'package:lightkiln/core/models/adjustment_params.dart';
import 'package:lightkiln/core/models/local_adjustment.dart';
import 'package:lightkiln/core/models/mask_shape.dart';
import 'package:lightkiln/core/models/tethered_shot.dart';
import 'package:lightkiln/persistence/sidecar_envelope.dart';
import 'package:lightkiln/services/export/sidecar_service.dart';
import 'package:lightkiln/state/params/sidecar_writer.dart';

void main() {
  late Directory dir;
  late String rawPath;
  late String sidecar;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('lightkiln_sidecar_v2_');
    rawPath = p.join(dir.path, 'IMG_0001.ARW');
    sidecar = SidecarService.sidecarPath(rawPath);
  });

  tearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  // This tests the write itself, against the file now on disk. For the fingerprint check see
  // sidecar_load_state_test.
  Future<SidecarWriteResult> write(
    AdjustmentParams params, {
    int rating = 0,
  }) async => SidecarService.write(
    rawPath,
    params: params,
    rating: rating,
    flag: ShotFlag.none,
    expected: await SidecarService.fingerprintOnDisk(rawPath),
  );

  List<String> siblings() =>
      dir.listSync().map((e) => p.basename(e.path)).toList()..sort();

  group('damaged sidecar', () {
    const corrupt = '{"version": 1, "params": {"exposure": 1.0,';

    test('state of a failed read; the defaults written when the photo changes leave the original alone; an edit renames it to .corrupt-*', () async {
      File(sidecar).writeAsStringSync(corrupt);

      final d = await SidecarService.read(rawPath);
      expect(d, isNotNull, reason: 'a failed read must not count as "no sidecar"');
      expect(d!.readFailed, isTrue);
      expect(d.failure, SidecarReadFailure.corrupt);

      // Switching to this photo writes the parameters that were read (defaults) once, which must
      // neither delete nor overwrite.
      final r1 = await write(d.params);
      expect(r1, isA<SidecarWriteSkipped>());
      expect(File(sidecar).readAsStringSync(), corrupt);
      expect(siblings(), ['IMG_0001.ARW.e4pix.json']);

      // The user edits anyway.
      final r2 = await write(d.params.copyWith(exposure: 0.7));
      expect(r2, isA<SidecarWritten>());
      final moved = (r2 as SidecarWritten).quarantinedTo;
      expect(moved, isNotNull);
      expect(
        p.basename(moved!),
        startsWith('IMG_0001.ARW.e4pix.json.corrupt-'),
      );
      expect(File(moved).readAsStringSync(), corrupt, reason: 'the content of the original must be kept as it is');

      final after = await SidecarService.read(rawPath);
      expect(after!.readFailed, isFalse);
      expect(after.params.exposure, 0.7);
    });

    test('known fields with a wrong structure (valid JSON) are not overwritten either', () async {
      final content = jsonEncode({
        'version': 1,
        'params': {'exposure': 'abc'},
        'rating': 2,
      });
      File(sidecar).writeAsStringSync(content);

      final d = await SidecarService.read(rawPath);
      expect(d!.failure, SidecarReadFailure.invalidContent);
      expect(await write(d.params), isA<SidecarWriteSkipped>());
      expect(File(sidecar).readAsStringSync(), content);
    });

    test('sidecar written by a newer version: read-only, an edit returns an error, and it is not overwritten', () async {
      final content = jsonEncode({'version': 99, 'document': {}});
      File(sidecar).writeAsStringSync(content);

      final d = await SidecarService.read(rawPath);
      expect(d!.failure, SidecarReadFailure.newerVersion);
      expect(
        await write(d.params.copyWith(exposure: 1)),
        isA<SidecarWriteFailed>(),
      );
      expect(File(sidecar).readAsStringSync(), content);
    });
  });

  group('interrupted write', () {
    test('a leftover half written tmp file does not affect reading, the original is intact, and the next write works', () async {
      await write(const AdjustmentParams(exposure: 1.0));
      final original = File(sidecar).readAsBytesSync();
      // The process was killed halfway through the last write: the tmp file is half written and was
      // not renamed.
      final leftover = File('$sidecar.tmp-0badf00d')
        ..writeAsBytesSync(original.sublist(0, original.length ~/ 2));

      final d = await SidecarService.read(rawPath);
      expect(d!.readFailed, isFalse);
      expect(d.params.exposure, 1.0);
      expect(File(sidecar).readAsBytesSync(), original);

      expect(
        await write(d.params.copyWith(exposure: 2.0)),
        isA<SidecarWritten>(),
      );
      expect((await SidecarService.read(rawPath))!.params.exposure, 2.0);
      expect(leftover.existsSync(), isTrue, reason: 'this write does not delete the tmp file left by another');
      expect(
        siblings().where(
          (n) => n.contains('.tmp-') && n != p.basename(leftover.path),
        ),
        isEmpty,
        reason: 'the tmp file of this write must not remain',
      );
    });

    test(
      'failed rename (Windows: the target is open elsewhere): the original is intact, no tmp file remains, and an error is returned',
      () async {
        await write(const AdjustmentParams(exposure: 1.0));
        final original = File(sidecar).readAsBytesSync();

        final holder = await File(sidecar).open();
        final SidecarWriteResult r;
        try {
          r = await write(const AdjustmentParams(exposure: 2.0));
        } finally {
          await holder.close();
        }

        expect(r, isA<SidecarWriteFailed>());
        expect(File(sidecar).readAsBytesSync(), original);
        expect(siblings(), ['IMG_0001.ARW.e4pix.json']);
      },
      skip: Platform.isWindows ? false : 'an open handle does not block a rename on POSIX',
    );
  });

  group('raster assets', () {
    Uint8List noise(int w, int h, int seed) {
      final rnd = Random(seed);
      return Uint8List.fromList(List.generate(w * h, (_) => rnd.nextInt(256)));
    }

    LocalAdjustment samLocal(String id, Uint8List px, int w, int h) =>
        LocalAdjustment(
          id: id,
          name: id,
          mask: BrushMask(
            baseRaster: px,
            baseW: w,
            baseH: h,
            baseExtent: const [0, 0, 6000, 4000],
            baseGuideSpace: RasterGuideSpace.source,
          ),
        );

    String sha(Uint8List b) => sha256.convert(b).toString();

    test('more than 2 MB in total: side files whose pixels read back with the same hash; removing them deletes files and folder', () async {
      // Random noise is nearly incompressible: two rasters of 1100² make about 2.4 MB of PNG.
      final a = noise(1100, 1100, 1), b = noise(1100, 1100, 2);
      final params = AdjustmentParams(
        locals: [
          samLocal('m_a', a, 1100, 1100),
          samLocal('m_b', b, 1100, 1100),
        ],
      );
      expect(await write(params), isA<SidecarWritten>());

      final json = jsonDecode(File(sidecar).readAsStringSync()) as Map;
      final assets = json['assets'] as Map;
      expect(assets, hasLength(2));
      for (final e in assets.values) {
        expect((e as Map).containsKey('file'), isTrue);
        expect(e.containsKey('png'), isFalse);
      }
      expect(
        File(sidecar).lengthSync(),
        lessThan(64 * 1024),
        reason: 'the JSON must not contain pixels any more',
      );
      final assetDir = Directory(p.join(dir.path, 'IMG_0001.ARW.e4pix.assets'));
      expect(assetDir.listSync(), hasLength(2));
      // Tethering watches the folder recursively, so side files must not be imported as photos.
      expect(
        assetDir.listSync().where((f) => RawFormats.isSupported(f.path)),
        isEmpty,
      );

      final d = await SidecarService.read(rawPath);
      final ma = d!.params.locals[0].mask as BrushMask;
      final mb = d.params.locals[1].mask as BrushMask;
      expect(sha(ma.baseRaster!), sha(a));
      expect(sha(mb.baseRaster!), sha(b));
      expect(ma.baseW, 1100);
      expect(ma.baseExtent, [0, 0, 6000, 4000]);
      expect(ma.baseGuideSpace, RasterGuideSpace.source);

      // Remove one: the remaining 1.2 MB or so are embedded, and all side files are deleted.
      await write(params.copyWith(locals: [params.locals[0]]));
      final json2 = jsonDecode(File(sidecar).readAsStringSync()) as Map;
      expect(
        ((json2['assets'] as Map).values.single as Map).containsKey('png'),
        isTrue,
      );
      expect(assetDir.existsSync(), isFalse);
      final d2 = await SidecarService.read(rawPath);
      expect(
        sha((d2!.params.locals.single.mask as BrushMask).baseRaster!),
        sha(a),
      );
    });

    test('missing side file: the selection has no effect, but its reference is kept and written back', () async {
      final a = noise(1100, 1100, 1), b = noise(1100, 1100, 2);
      await write(
        AdjustmentParams(
          exposure: 0.5,
          locals: [
            samLocal('m_a', a, 1100, 1100),
            samLocal('m_b', b, 1100, 1100),
          ],
        ),
      );
      final before = jsonDecode(File(sidecar).readAsStringSync()) as Map;
      final baseA = jsonEncode(
        ((before['params']['locals'] as List)[0] as Map)['mask']['base'],
      );
      final assetDir = Directory(p.join(dir.path, 'IMG_0001.ARW.e4pix.assets'));
      final idA = jsonDecode(baseA)['asset'] as String;
      File(p.join(assetDir.path, '$idA.mask')).deleteSync();

      final d = await SidecarService.read(rawPath);
      final ma = d!.params.locals[0].mask as BrushMask;
      expect(ma.baseRaster, isNull);
      expect(ma.unresolvedBase, isNotNull);
      expect((d.params.locals[1].mask as BrushMask).baseRaster, isNotNull);

      await write(d.params.copyWith(exposure: 0.6));
      final after = jsonDecode(File(sidecar).readAsStringSync()) as Map;
      expect(
        jsonEncode(
          ((after['params']['locals'] as List)[0] as Map)['mask']['base'],
        ),
        baseA,
      );
      expect(
        (after['assets'] as Map).containsKey(idA),
        isTrue,
        reason: 'the asset entry is kept too',
      );
    });
  });

  group('round trip of unknown entries', () {
    test('after reading, editing and writing, every unreadable part is byte-identical and in the same place', () async {
      final unknownTop = {
        'futureTopLevel': {
          'a': [1, 2.5, 'x'],
        },
      };
      final unknownParam = {'dehaze': 30.0};
      final futureBrush = [
        {'x': 0.5, 'y': 0.5, 'createdAt': '2026-10-01T00:00:00.000Z'},
      ];
      final badEnumMark = {
        'targetX': 0.5,
        'targetY': 0.5,
        'radius': 0.02,
        'hardness': 0.5,
        'mode': 'futureMode',
        'range': 'midtones',
        'exposure': 0.2,
        'createdAt': '2026-10-01T00:00:00.000Z',
      };
      final goodMark = {
        'targetX': 0.25,
        'targetY': 0.25,
        'radius': 0.02,
        'hardness': 0.5,
        'mode': 'burn',
        'range': 'shadows',
        'exposure': 0.3,
        'createdAt': '2026-10-02T00:00:00.000Z',
      };
      final polygonMask = {
        'type': 'polygon',
        'points': [
          [0.1, 0.1],
          [0.9, 0.2],
        ],
      };
      final brokenLocal = {
        'name': 'no id',
        'mask': {'type': 'linear'},
      };
      final missingAssetBase = {
        'asset': 'a_${'0' * 32}',
        'w': 4,
        'h': 4,
        'extent': [0, 0, 100, 100],
        'guideSpace': 'source',
      };
      final futureGuideBase = {
        'asset': 'a_${'1' * 32}',
        'w': 4,
        'h': 4,
        'guideSpace': 'canonical',
      };

      final params = const AdjustmentParams(exposure: 1.0).toJson()
        ..addAll(unknownParam);
      params['locals'] = [
        {
          'id': 'm_poly',
          'name': 'Future',
          'enabled': true,
          'params': {'exposure': -0.5},
          'mask': polygonMask,
        },
        brokenLocal,
        {
          'id': 'm_sam',
          'name': 'Subject',
          'enabled': true,
          'params': {'exposure': 0.3},
          'mask': {'type': 'brush', 'strokes': [], 'base': missingAssetBase},
        },
        {
          'id': 'm_sam2',
          'name': 'Subject 2',
          'enabled': true,
          'params': {'exposure': 0.3},
          'mask': {'type': 'brush', 'strokes': [], 'base': futureGuideBase},
        },
      ];
      params['brushMarks'] = {
        'future_brush': futureBrush,
        'dodge_burn': [goodMark, badEnumMark],
      };
      final file = {
        'version': 1,
        'params': params,
        'rating': 3,
        'flag': 'none',
        ...unknownTop,
      };
      File(sidecar).writeAsStringSync(jsonEncode(file));

      final d = await SidecarService.read(rawPath);
      expect(d!.readFailed, isFalse);
      expect(d.params.exposure, 1.0);
      expect(d.params.locals[0].mask, isA<UnknownMask>());
      expect(
        d.params.locals[0].params.exposure,
        -0.5,
        reason: 'the mask is unreadable, the rest of the local adjustment is read as usual',
      );
      expect(d.params.locals[1].unparsed, isNotNull);
      expect(d.params.brushMarks['dodge_burn'], hasLength(1));

      expect(
        await write(d.params.copyWith(exposure: 1.5), rating: d.rating),
        isA<SidecarWritten>(),
      );
      final text = File(sidecar).readAsStringSync();
      final after = jsonDecode(text) as Map<String, dynamic>;

      void sameBytes(Object? before, Object? afterValue, String what) {
        final enc = jsonEncode(before);
        expect(jsonEncode(afterValue), enc, reason: what);
        expect(text.contains(enc), isTrue, reason: '$what must be in the file byte for byte');
      }

      final ap = after['params'] as Map<String, dynamic>;
      expect(ap['exposure'], 1.5);
      sameBytes(unknownTop['futureTopLevel'], after['futureTopLevel'], 'unknown top-level key');
      sameBytes(unknownParam['dehaze'], ap['dehaze'], 'unknown params key');
      sameBytes(
        futureBrush,
        (ap['brushMarks'] as Map)['future_brush'],
        'marks of an unknown brush',
      );
      final db = (ap['brushMarks'] as Map)['dodge_burn'] as List;
      expect(db, hasLength(2));
      sameBytes(badEnumMark, db[1], 'mark with an unknown enum value');
      final locals = ap['locals'] as List;
      sameBytes(polygonMask, (locals[0] as Map)['mask'], 'mask of an unknown type');
      sameBytes(brokenLocal, locals[1], 'unreadable local adjustment');
      sameBytes(
        missingAssetBase,
        (locals[2] as Map)['mask']['base'],
        'base reference with a missing asset',
      );
      sameBytes(
        futureGuideBase,
        (locals[3] as Map)['mask']['base'],
        'base reference with an unknown guideSpace',
      );

      // Read and write once more: the result is stable.
      final d2 = await SidecarService.read(rawPath);
      await write(d2!.params, rating: d2.rating);
      final again = jsonDecode(File(sidecar).readAsStringSync()) as Map;
      again.remove('savedAt');
      after.remove('savedAt');
      expect(jsonEncode(again), jsonEncode(after));
    });
  });

  group('read-only folder', () {
    test('a failed write returns an error and shows a notice, and the original is unchanged', () async {
      await write(const AdjustmentParams(exposure: 1.0));
      final original = File(sidecar).readAsBytesSync();
      final restore = await _denyWrites(dir);
      if (restore == null) {
        markTestSkipped('cannot create a read-only folder on this platform or as this user');
        return;
      }
      final notices = <SidecarNotice>[];
      final sub = SidecarService.notices.listen(notices.add);
      try {
        final r = await write(const AdjustmentParams(exposure: 2.0));
        expect(r, isA<SidecarWriteFailed>());
        expect((r as SidecarWriteFailed).message, isNotEmpty);
        await Future<void>.delayed(Duration.zero);
        expect(
          notices.whereType<SidecarWriteFailedNotice>().map((n) => n.rawPath),
          [rawPath],
        );

        // The same failure in a row is shown only once.
        await write(const AdjustmentParams(exposure: 2.5));
        await Future<void>.delayed(Duration.zero);
        expect(notices.whereType<SidecarWriteFailedNotice>(), hasLength(1));
      } finally {
        await sub.cancel();
        await restore();
      }
      expect(File(sidecar).readAsBytesSync(), original);
    });
  });

  group('write scheduling and the outer layer', () {
    test('SidecarWriter: of the requests arriving during a write only the latest is kept', () async {
      // The request is only a carrier here. The rating tells the requests apart, and the write
      // still goes through the v1 write.
      final written = <double>[];
      final writer = SidecarWriter((path, r) async {
        written.add(r.rating / 10);
        await write(AdjustmentParams(exposure: r.rating / 10));
      });
      for (var i = 1; i <= 5; i++) {
        writer.writeNow(rawPath, SidecarWriteRequest(null, i, ShotFlag.none));
      }
      await writer.flush(rawPath);
      writer.dispose();
      expect(written, [0.1, 0.5], reason: 'during the first write, the three in between are replaced by the latest');
      expect((await SidecarService.read(rawPath))!.params.exposure, 0.5);
    });

    test('migration chain: a missing version counts as 1; migrates step by step; a higher version gives TooNew; a backup is never overwritten, and equal content is not backed up twice', () async {
      final v1 = utf8.encode(
        '﻿${jsonEncode({
          'params': {'exposure': 1.0},
        })}',
      );
      final r = SidecarEnvelope.decode(
        v1,
        migrations: const [_FakeV1ToV2()],
        currentVersion: 2,
      );
      expect(r, isA<EnvelopeOk>());
      expect((r as EnvelopeOk).fileVersion, 1);
      expect(r.json['migratedFrom'], 1);

      expect(
        SidecarEnvelope.decode(
          utf8.encode('{"version": 3}'),
          currentVersion: 2,
        ),
        isA<EnvelopeTooNew>(),
      );
      expect(
        SidecarEnvelope.decode(
          utf8.encode('{"version": 2}'),
          currentVersion: 3,
        ),
        isA<EnvelopeCorrupt>(),
        reason: 'a broken migration chain must not count as a successful read',
      );

      File(sidecar).writeAsStringSync('v1 original');
      await SidecarEnvelope.backupOnce(sidecar, 1);
      File(sidecar).writeAsStringSync('v2 content');
      await SidecarEnvelope.backupOnce(sidecar, 1);
      expect(
        File(SidecarEnvelope.backupPath(sidecar, 1)).readAsStringSync(),
        'v1 original',
      );
      expect(File(SidecarEnvelope.backupPath(sidecar, 1, 2)).readAsStringSync(), 'v2 content');
      await SidecarEnvelope.backupOnce(sidecar, 1);
      expect(File(SidecarEnvelope.backupPath(sidecar, 1, 3)).existsSync(), isFalse);
    });
  });
}

class _FakeV1ToV2 extends SidecarMigration {
  const _FakeV1ToV2();
  @override
  int get fromVersion => 1;
  @override
  Map<String, dynamic> migrate(
    Map<String, dynamic> json,
    MigrationContext ctx,
  ) => {...json, 'version': 2, 'migratedFrom': 1};
}

/// Makes [d] not writable for this process (Windows: an ACL that denies create, write and delete;
/// POSIX: chmod 555). Returns a function that restores it, or null when this is impossible, for
/// example as root.
Future<Future<void> Function()?> _denyWrites(Directory d) async {
  Future<void> Function() restore;
  if (Platform.isWindows) {
    final user = Platform.environment['USERNAME'];
    if (user == null) return null;
    final r = await Process.run('icacls', [
      d.path,
      '/deny',
      '$user:(OI)(CI)(WD,AD,DC)',
    ]);
    if (r.exitCode != 0) return null;
    restore = () async {
      await Process.run('icacls', [d.path, '/remove:d', user]);
    };
  } else {
    final r = await Process.run('chmod', ['555', d.path]);
    if (r.exitCode != 0) return null;
    restore = () async {
      await Process.run('chmod', ['755', d.path]);
    };
  }
  try {
    File(p.join(d.path, 'probe')).writeAsStringSync('');
    await restore();
    return null;
  } on FileSystemException {
    return restore;
  }
}
