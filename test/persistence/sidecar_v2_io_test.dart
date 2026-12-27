// Reading and writing v2 sidecars. The fingerprint taken when reading goes along with the write:
// when the file on disk differs from what was read, it is neither written nor deleted. An
// unreadable file is never overwritten or deleted. A file is deleted only when everything is at its
// default. Discarding a damaged file renames only the version that failed to read.
//
// Also atomic writes, side assets, read-only folders, the check of the source size, reading v1
// files and the first write over one, with its backup and unknown entries.

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/models/tethered_shot.dart';
import 'package:lightkiln/persistence/asset_store.dart';
import 'package:lightkiln/persistence/codec_v2/codec_v2.dart';
import 'package:lightkiln/persistence/sidecar_io_types.dart';

import '../helpers/document_samples.dart';
import '../helpers/sidecar_helpers.dart';
import '../helpers/sidecar_v2_helpers.dart';

void main() {
  late Directory dir;
  late String raw;
  late File sidecar;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('lightkiln_v2_io_');
    raw = p.join(dir.path, 'IMG_0001.ARW');
    sidecar = File(SidecarV2Io.sidecarPath(raw));
  });
  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  Future<SidecarV2Read> read() => SidecarV2Io.read(raw, source: kSampleSource);

  Future<SidecarWriteResult> write(SidecarV2 f, SidecarFingerprint expected) =>
      SidecarV2Io.write(raw, f, expected: expected, writer: kTestWriter);

  SidecarV2 empty() => SidecarV2(document: const EditDocument(source: kSampleSource));

  group('no sidecar', () {
    test('reads as missing; writing defaults touches nothing; writing content creates it and returns the new fingerprint', () async {
      expect(await read(), isA<SidecarV2Absent>());
      expect(await write(empty(), SidecarFingerprint.absent), isA<SidecarDeleted>());
      expect(sidecar.existsSync(), isFalse);

      final w = await write(sampleFile(), SidecarFingerprint.absent);
      expect(w, isA<SidecarWritten>());
      final r = await read() as SidecarV2Loaded;
      expect(r.fingerprint, (w as SidecarWritten).fingerprint);
      expect(r.file.document, sampleDocument());
      expect((r.fileVersion, r.migrated, r.sourceMismatch), (2, false, false));
    });
  });

  group('fingerprint: a file on disk that differs from what was read is neither written nor deleted', () {
    test('changed after the read: not overwritten', () async {
      final w = await write(sampleFile(), SidecarFingerprint.absent) as SidecarWritten;
      final edited = sidecar.readAsStringSync().replaceFirst('"rating":3', '"rating":5');
      sidecar.writeAsStringSync(edited);
      final r = await write(sampleFile().copyWith(rating: 1), w.fingerprint);
      expect(r, isA<SidecarWriteConflict>());
      expect((r as SidecarWriteConflict).found.isAbsent, isFalse);
      expect(sidecar.readAsStringSync(), edited);
    });

    test('deleted after the read: not created again, and a request with defaults does not count as deleted', () async {
      final w = await write(sampleFile(), SidecarFingerprint.absent) as SidecarWritten;
      sidecar.deleteSync();
      final r = await write(sampleFile().copyWith(rating: 1), w.fingerprint);
      expect((r as SidecarWriteConflict).found.isAbsent, isTrue);
      expect(sidecar.existsSync(), isFalse);
      expect(await write(empty(), w.fingerprint), isA<SidecarWriteConflict>());
    });

    test('missing at the read and appearing later (storage mounted late, synced drive): neither overwritten nor deleted', () async {
      final other = SidecarV2Codec.toBytes(SidecarV2Codec.encodeEmbedded(sampleFile(), writer: kTestWriter));
      sidecar.writeAsBytesSync(other);
      expect(await write(sampleFile().copyWith(rating: 1), SidecarFingerprint.absent), isA<SidecarWriteConflict>());
      expect(await write(empty(), SidecarFingerprint.absent), isA<SidecarWriteConflict>());
      expect(sidecar.readAsBytesSync(), other);
    });

    test('all defaults: deletes the sidecar and its asset folder only when the fingerprint matches', () async {
      final w = await write(sampleFile(), SidecarFingerprint.absent) as SidecarWritten;
      expect(await write(empty(), w.fingerprint), isA<SidecarDeleted>());
      expect(sidecar.existsSync(), isFalse);
      expect(Directory(AssetStore(sidecar.path).dirPath).existsSync(), isFalse);
    });

    test('a file with unknown top-level keys is still written, not deleted, when the user returns to defaults', () async {
      final j = jsonDecode(utf8.decode(encodeV2Bytes(empty(), writer: kTestWriter))) as Map<String, dynamic>;
      j['futureTopLevel'] = {'keep': true};
      sidecar.writeAsStringSync(jsonEncode(j));
      final r = await read() as SidecarV2Loaded;
      expect(r.file.isDefault, isFalse);
      expect(await write(r.file, r.fingerprint), isA<SidecarWritten>());
      expect(jsonDecode(sidecar.readAsStringSync())['futureTopLevel'], {'keep': true});
    });
  });

  group('an unreadable file is neither overwritten nor deleted', () {
    test('damaged JSON: the failed read has a fingerprint, so the file can be discarded; writing defaults is skipped, and writing content first renames it to .corrupt-*', () async {
      sidecar.writeAsStringSync('{"schema": "e4pix.sidecar", "version": 2, ');
      final bad = sidecar.readAsBytesSync();
      final r = await read() as SidecarV2Failed;
      expect((r.failure, r.canDiscard), (SidecarReadFailure.corrupt, true));
      expect(r.fingerprint, SidecarFingerprint.ofBytes(bad));

      expect(await write(empty(), r.fingerprint!), isA<SidecarWriteSkipped>());
      expect(sidecar.readAsBytesSync(), bad);

      final w = await write(sampleFile(), r.fingerprint!);
      expect(w, isA<SidecarWritten>());
      final moved = (w as SidecarWritten).quarantinedTo!;
      expect(p.basename(moved), startsWith('IMG_0001.ARW.e4pix.json.corrupt-'));
      expect(File(moved).readAsBytesSync(), bad);
      expect((await read() as SidecarV2Loaded).file.document, sampleDocument());
    });

    test('valid JSON with a wrong known structure: invalidContent, not overwritten either', () async {
      final j = jsonDecode(utf8.decode(encodeV2Bytes(sampleFile()))) as Map<String, dynamic>;
      j['document']['develop'] = 'not-an-object';
      sidecar.writeAsStringSync(jsonEncode(j));
      final before = sidecar.readAsBytesSync();
      final r = await read() as SidecarV2Failed;
      expect((r.failure, r.canDiscard), (SidecarReadFailure.invalidContent, true));
      expect(await write(empty(), r.fingerprint!), isA<SidecarWriteSkipped>());
      expect(sidecar.readAsBytesSync(), before);
    });

    test('written by a newer version: read-only, an edit returns an error, and it is neither overwritten nor discarded', () async {
      sidecar.writeAsStringSync('{"schema": "e4pix.sidecar", "version": 3, "document": {}}');
      final before = sidecar.readAsBytesSync();
      final r = await read() as SidecarV2Failed;
      expect((r.failure, r.canDiscard), (SidecarReadFailure.newerVersion, false));
      expect(await write(sampleFile(), SidecarFingerprint.ofBytes(before)), isA<SidecarWriteFailed>());
      expect(sidecar.readAsBytesSync(), before);
    });

    test('temporarily unreadable (locked by another program): unreadable, without a fingerprint, and it cannot be discarded', () async {
      await write(sampleFile(), SidecarFingerprint.absent);
      final unlock = await lockForRead(sidecar.path);
      if (unlock == null) {
        markTestSkipped('cannot create an unreadable file here');
        return;
      }
      try {
        final r = await read() as SidecarV2Failed;
        expect((r.failure, r.fingerprint, r.canDiscard), (SidecarReadFailure.unreadable, null, false));
      } finally {
        await unlock();
      }
    });

    test('discarding a damaged file renames only the version that failed to read, with its asset folder, and leaves it alone if it has changed since', () async {
      final big = _noiseFile(2);
      await write(big, SidecarFingerprint.absent);
      final assetsDir = Directory(AssetStore(sidecar.path).dirPath);
      expect(assetsDir.existsSync(), isTrue);
      sidecar.writeAsStringSync('{ broken');
      final r = await read() as SidecarV2Failed;

      sidecar.writeAsStringSync('{ broken, but edited');
      final c = await SidecarV2Io.discardUnreadable(raw, expected: r.fingerprint!);
      expect(c, isA<SidecarWriteConflict>());
      expect(sidecar.existsSync(), isTrue);

      final r2 = await read() as SidecarV2Failed;
      final d = await SidecarV2Io.discardUnreadable(raw, expected: r2.fingerprint!);
      expect(d, isA<SidecarDiscarded>());
      final moved = (d as SidecarDiscarded).movedTo;
      expect(File(moved).readAsStringSync(), '{ broken, but edited');
      expect(sidecar.existsSync(), isFalse);
      expect(assetsDir.existsSync(), isFalse);
      expect(Directory('${assetsDir.path}${moved.substring(sidecar.path.length)}').existsSync(), isTrue);
      expect(await read(), isA<SidecarV2Absent>());
    });
  });

  group('infrastructure', () {
    test('an interrupted write: the leftover temp file does not affect reading, the original is intact, and the next write works', () async {
      final w = await write(sampleFile(), SidecarFingerprint.absent) as SidecarWritten;
      final good = sidecar.readAsBytesSync();
      File('${sidecar.path}.tmp-deadbeef').writeAsStringSync('{"schema": "e4pix.side');
      final r = await read() as SidecarV2Loaded;
      expect(sidecar.readAsBytesSync(), good);
      expect(await write(r.file.copyWith(rating: 5), w.fingerprint), isA<SidecarWritten>());
      expect((await read() as SidecarV2Loaded).file.rating, 5);
    });

    test('more than 2 MB of rasters go to side files whose pixels read back with the same hash, and removing them deletes files and folder', () async {
      final f = _noiseFile(2);
      final w = await write(f, SidecarFingerprint.absent) as SidecarWritten;
      final json = jsonDecode(sidecar.readAsStringSync()) as Map;
      final assets = json['assets'] as Map;
      expect(assets.values.every((e) => (e as Map).containsKey('file')), isTrue);
      expect(sidecar.lengthSync(), lessThan(64 * 1024));
      final assetsDir = Directory(AssetStore(sidecar.path).dirPath);
      expect(assetsDir.listSync(), hasLength(2));

      final r = await read() as SidecarV2Loaded;
      String sha(Uint8List b) => sha256.convert(b).toString();
      final want = [
        for (final l in f.document.locals) sha((l.components.single as RasterComponent).asset.pixels),
      ];
      final got = [
        for (final l in r.file.document.locals) sha((l.components.single as RasterComponent).asset.pixels),
      ];
      expect(got, want);

      // Without the rasters (the rating remains, so this is a write, not a deletion) the side files
      // and the folder are removed.
      final w2 = await write(
        r.file.copyWith(rating: 1, document: r.file.document.copyWith(locals: const [])),
        w.fingerprint,
      );
      expect(w2, isA<SidecarWritten>());
      expect(assetsDir.existsSync(), isFalse);
    });

    test('all defaults: a deleted edit file counts as deleted even if its side assets cannot be removed', () async {
      final w = await write(_noiseFile(2), SidecarFingerprint.absent) as SidecarWritten;
      final assets = Directory(AssetStore(sidecar.path).dirPath);
      // Make the removal fail: a file open on Windows, a read-only folder elsewhere.
      final Future<void> Function()? restore;
      if (Platform.isWindows) {
        restore = (await (assets.listSync().first as File).open()).close;
      } else {
        restore = await denyWrites(assets);
      }
      if (restore == null) {
        markTestSkipped('cannot create a read-only folder on this platform or as this user');
        return;
      }
      try {
        expect(await write(empty(), w.fingerprint), isA<SidecarDeleted>());
      } finally {
        await restore();
      }
      expect(sidecar.existsSync(), isFalse);
      expect(assets.existsSync(), isTrue, reason: 'it was indeed not removed');
    });

    test('a drive that drops out and is back at once during a read: the read fails or succeeds, but never reports a missing file', () async {
      final card = p.join(dir.path, 'card'), away = p.join(dir.path, 'away');
      Directory(card).createSync();
      final raw = p.join(card, 'a.ARW');
      await SidecarV2Io.write(raw, sampleFile(), expected: SidecarFingerprint.absent, writer: kTestWriter);
      for (var i = 0; i < 200; i++) {
        expect(moveFolder(card, away), isTrue);
        final reading = SidecarV2Io.read(raw, source: kSampleSource);
        // Make it come back at different points of the read.
        for (var k = 0; k < i % 4; k++) {
          await Future<void>.delayed(Duration.zero);
        }
        expect(moveFolder(away, card), isTrue);
        expect(await reading, isNot(isA<SidecarV2Absent>()), reason: 'run ${i + 1}');
      }
    });

    test('read-only folder: a failed write returns an error and the original stays', () async {
      final w = await write(sampleFile(), SidecarFingerprint.absent) as SidecarWritten;
      final before = sidecar.readAsBytesSync();
      final restore = await denyWrites(dir);
      if (restore == null) {
        markTestSkipped('cannot create a read-only folder on this platform or as this user');
        return;
      }
      try {
        final r = await write(sampleFile().copyWith(rating: 1), w.fingerprint);
        expect(r, isA<SidecarWriteFailed>());
        expect((r as SidecarWriteFailed).message, isNotEmpty);
      } finally {
        await restore();
      }
      expect(sidecar.readAsBytesSync(), before);
    });
  });

  test('a recorded S0 size that differs from the decoded source is flagged, without changing data', () async {
    await write(sampleFile(), SidecarFingerprint.absent);
    final r = await SidecarV2Io.read(raw, source: kSampleSource.copyWith(width: 6024, height: 4016))
        as SidecarV2Loaded;
    expect(r.sourceMismatch, isTrue);
    expect(r.file.document.source, kSampleSource);
    // Only the decoder or demosaicing differs: no mismatch, since the grid is the same.
    final ppg = await SidecarV2Io.read(
      raw,
      source: kSampleSource.copyWith(decoder: const SourceDecoder.libraw('0.22.0', Demosaic.ppg)),
    ) as SidecarV2Loaded;
    expect(ppg.sourceMismatch, isFalse);
  });

  test('rating and flag round trip', () async {
    final w = await write(empty().copyWith(rating: 2, flag: ShotFlag.reject), SidecarFingerprint.absent);
    expect(w, isA<SidecarWritten>());
    final r = await read() as SidecarV2Loaded;
    expect((r.file.rating, r.file.flag), (2, ShotFlag.reject));
  });
  // ---- v1 files ----
  group('v1 files', () {
    group('backup', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('lightkiln_v2_m3_'));
    tearDown(() => dir.deleteSync(recursive: true));

    for (final name in ['everything', 'tolerant_unknowns', 'local_sam_lenscorrected']) {
      test('$name: after the first write .v1.bak is byte-identical to the original, and the second write leaves it alone', () async {
        final raw = p.join(dir.path, 'IMG.ARW');
        final sidecar = SidecarV2Io.sidecarPath(raw);
        final original = v1FixtureBytes(name);
        File(sidecar).writeAsBytesSync(original);

        final read = await SidecarV2Io.read(raw, source: kFixtureSource);
        expect(read, isA<SidecarV2Loaded>());
        read as SidecarV2Loaded;
        expect((read.fileVersion, read.migrated), (1, true));
        // Reading migrates only in memory: the original stays and there is no .bak.
        expect(File(sidecar).readAsBytesSync(), original);
        final bak = File('$sidecar.v1.bak');
        expect(bak.existsSync(), isFalse);

        final w1 = await SidecarV2Io.write(
          raw,
          read.file.copyWith(rating: 4),
          expected: read.fingerprint,
          writer: kTestWriter,
        );
        expect(w1, isA<SidecarWritten>());
        expect(bak.readAsBytesSync(), original);
        final bakTime = bak.lastModifiedSync();

        final again = await SidecarV2Io.read(raw, source: kFixtureSource) as SidecarV2Loaded;
        expect((again.fileVersion, again.file.rating), (kSidecarV2Version, 4));
        expect(again.file.document, read.file.document);

        await Future<void>.delayed(const Duration(milliseconds: 20));
        final w2 = await SidecarV2Io.write(
          raw,
          again.file.copyWith(rating: 5),
          expected: (w1 as SidecarWritten).fingerprint,
          writer: kTestWriter,
        );
        expect(w2, isA<SidecarWritten>());
        expect(bak.readAsBytesSync(), original);
        expect(bak.lastModifiedSync(), bakTime);
      });
    }

    test('an existing backup that cannot be read (locked by another program): the next name is used and the write succeeds', () async {
      final raw = p.join(dir.path, 'IMG.ARW');
      final sidecar = SidecarV2Io.sidecarPath(raw);
      final original = v1FixtureBytes('everything');
      File(sidecar).writeAsBytesSync(original);
      final bak = File('$sidecar.v1.bak')..writeAsBytesSync(original);
      final read = await SidecarV2Io.read(raw, source: kFixtureSource) as SidecarV2Loaded;
      final held = bak.openSync(mode: FileMode.append)..lockSync(FileLock.exclusive);
      addTearDown(held.closeSync);
      final written = await SidecarV2Io.write(
        raw,
        read.file.copyWith(rating: 4),
        expected: read.fingerprint,
        writer: kTestWriter,
      );
      expect(written, isA<SidecarWritten>());
      expect(File('$sidecar.v1-2.bak').readAsBytesSync(), original);
    }, skip: Platform.isWindows ? false : 'only Windows keeps others from reading a locked file');

    for (final (what, existing, backups) in [
      ('no backup yet', null, ['.v1.bak']),
      ('existing backup with the same content', v1FixtureBytes('everything'), ['.v1.bak']),
      ('existing backup with other content', [1, 2, 3], ['.v1.bak', '.v1-2.bak']),
    ]) {
      test('a file about to be deleted after a full reset is backed up too; $what', () async {
        final raw = p.join(dir.path, 'IMG.ARW');
        final sidecar = SidecarV2Io.sidecarPath(raw);
        final original = v1FixtureBytes('everything');
        File(sidecar).writeAsBytesSync(original);
        if (existing != null) File('$sidecar.v1.bak').writeAsBytesSync(existing);
        final read = await SidecarV2Io.read(raw, source: kFixtureSource) as SidecarV2Loaded;

        final result = await SidecarV2Io.write(
          raw,
          SidecarV2(document: EditDocument.original(kFixtureSource)),
          expected: read.fingerprint,
          writer: kTestWriter,
        );
        expect(result, isA<SidecarDeleted>());
        expect(File(sidecar).existsSync(), isFalse);
        final found = [
          for (final f in dir.listSync().whereType<File>())
            if (f.path.endsWith('.bak')) f.path.substring(sidecar.length),
        ]..sort();
        expect(found, unorderedEquals(backups));
        expect(File('$sidecar${backups.last}').readAsBytesSync(), original);
        if (existing != null) expect(File('$sidecar.v1.bak').readAsBytesSync(), existing);
      });
    }
  });


    group('unknown entries written back', () {
    test('unknown v1 brush ids and unreadable marks are in extras after the migration and still there after a write, byte for byte', () async {
      final v1 = v1FixtureJson('tolerant_unknowns');
      final marks = (v1['params'] as Map)['brushMarks'] as Map;
      final overlay = (marks['dodge_burn'] as List).where((m) => m['mode'] == 'overlay').toList();
      expect(overlay, hasLength(1));

      final dir = Directory.systemTemp.createTempSync('lightkiln_v2_m4_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final raw = p.join(dir.path, 'IMG.ARW');
      File(SidecarV2Io.sidecarPath(raw)).writeAsBytesSync(v1FixtureBytes('tolerant_unknowns'));
      final read = await SidecarV2Io.read(raw, source: kFixtureSource) as SidecarV2Loaded;
      final w = await SidecarV2Io.write(raw, read.file, expected: read.fingerprint, writer: kTestWriter);
      expect(w, isA<SidecarWritten>());

      final written = jsonDecode(File(SidecarV2Io.sidecarPath(raw)).readAsStringSync()) as Map;
      final doc = written['document'] as Map;
      final unknownMarks = doc['v1UnknownBrushMarks'] as Map;
      expect(jsonEncode(unknownMarks['liquify']), jsonEncode(marks['liquify']));
      expect(jsonEncode(unknownMarks['dodge_burn']), jsonEncode(overlay));
      expect(jsonEncode(doc['v1UnknownParams']), jsonEncode({'futureParam': (v1['params'] as Map)['futureParam']}));
      expect(jsonEncode(written['futureTopLevel']), jsonEncode(v1['futureTopLevel']));
      // An unreadable v1 mask and a completely unreadable v1 local adjustment are wrapped verbatim
      // in placeholders.
      final locals = doc['locals'] as List;
      expect(jsonEncode(locals[2]['components'][0]['mask']), jsonEncode({'type': 'colorRange', 'hue': 0.3, 'width': 0.1}));
      expect(jsonEncode(locals[3]['v1Local']), jsonEncode(((v1['params'] as Map)['locals'] as List)[2]));
      // Marks without createdAt are migrated as usual and come first.
      final retouch = (read.file.document.retouch.layers.single.strokes.single as RetouchStroke);
      expect(retouch.stroke.points.length, (marks['spot_removal'] as List).length);

      // Read and write again: v2 → v2 is byte-identical.
      final again = await SidecarV2Io.read(raw, source: kFixtureSource) as SidecarV2Loaded;
      final before = File(SidecarV2Io.sidecarPath(raw)).readAsBytesSync();
      await SidecarV2Io.write(raw, again.file, expected: again.fingerprint, writer: kTestWriter);
      expect(File(SidecarV2Io.sidecarPath(raw)).readAsBytesSync(), before);
    });

    });

  test('reading v1: failures are classified as before (damaged JSON → corrupt, wrong structure → invalidContent)', () async {
    final dir = Directory.systemTemp.createTempSync('lightkiln_v2_read_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final raw = p.join(dir.path, 'IMG.ARW');
    final sidecar = File(SidecarV2Io.sidecarPath(raw));
    sidecar.writeAsStringSync('{"version": 1, "params": ');
    expect((await SidecarV2Io.read(raw, source: kFixtureSource) as SidecarV2Failed).failure, SidecarReadFailure.corrupt);
    sidecar.writeAsStringSync('{"version": 1, "params": {"exposure": "high"}}');
    final f = await SidecarV2Io.read(raw, source: kFixtureSource) as SidecarV2Failed;
    expect((f.failure, f.canDiscard), (SidecarReadFailure.invalidContent, true));
    sidecar.writeAsStringSync('{"version": 3}');
    expect((await SidecarV2Io.read(raw, source: kFixtureSource) as SidecarV2Failed).failure, SidecarReadFailure.newerVersion);
  });
  });

}

/// [n] noise rasters of 1100², nearly incompressible (about 1.2 MB each as PNG).
SidecarV2 _noiseFile(int n) {
  final rnd = math.Random(7);
  final locals = <LocalAdjustment>[];
  for (var k = 0; k < n; k++) {
    final px = Uint8List.fromList(List.generate(1100 * 1100, (_) => rnd.nextInt(256)));
    final a = MaskAsset(px, 1100, 1100);
    locals.add(
      LocalAdjustment(
        id: NodeId('l_noise$k'),
        components: [
          RasterComponent(
            id: NodeId('c_noise$k'),
            asset: AssetRef(a.id, 1100, 1100, px),
            frame: const RasterFrame(Rect.fromLTRB(0, 0, 6000, 4000), 1100, 1100),
          ),
        ],
        effect: ParamsEffect(LocalParamValues(const {'exposure': 1.0})),
      ),
    );
  }
  return SidecarV2(document: EditDocument(source: kSampleSource, locals: locals));
}
