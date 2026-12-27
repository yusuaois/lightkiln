// Edit files of version 2.x, `<photo>.e4pix.json` with masks in `<photo>.e4pix.assets/`. They are read
// when there is no file with the new name, and stay byte for byte as they are: everything is written to
// the new file, with all masks.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/tethered_shot.dart';
import 'package:lightkiln/persistence/codec_v2/codec_v2.dart';
import 'package:lightkiln/persistence/sidecar_io_types.dart';

import '../helpers/document_samples.dart';
import '../helpers/sidecar_v2_helpers.dart';

void main() {
  late Directory dir;
  late String raw;
  late File sidecar, old;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('lightkiln_old_sidecar_');
    raw = p.join(dir.path, 'IMG_0001.ARW');
    sidecar = File(p.join(dir.path, 'IMG_0001.ARW.lightkiln.json'));
    old = File(p.join(dir.path, 'IMG_0001.ARW.e4pix.json'));
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<SidecarV2Read> read({SourceInfo source = kSampleSource}) => SidecarV2Io.read(raw, source: source);
  Future<SidecarV2Loaded> load({SourceInfo source = kSampleSource}) async =>
      await read(source: source) as SidecarV2Loaded;

  Future<SidecarWriteResult> write(SidecarV2 file, SidecarFingerprint expected) =>
      SidecarV2Io.write(raw, file, expected: expected, writer: kTestWriter);

  SidecarV2 defaults({SourceInfo source = kSampleSource}) => SidecarV2(document: EditDocument(source: source));

  /// Name and content of every file with the old name.
  Map<String, List<int>> oldFiles() => {
    for (final f in dir.listSync(recursive: true).whereType<File>())
      if (f.path.contains('e4pix')) p.relative(f.path, from: dir.path): f.readAsBytesSync(),
  };

  /// Writes [file] as version 2.x of the app would have, with its masks in the old folder.
  Future<void> putOld(SidecarV2 file) async {
    final elsewhere = Directory(p.join(dir.path, 'elsewhere'))..createSync();
    final other = p.join(elsewhere.path, 'IMG_0001.ARW');
    expect(
      await SidecarV2Io.write(other, file, expected: SidecarFingerprint.absent, writer: kTestWriter),
      isA<SidecarWritten>(),
    );
    old.writeAsStringSync(
      File(SidecarV2Io.sidecarPath(other)).readAsStringSync().replaceAll('.lightkiln.assets', '.e4pix.assets'),
    );
    final masks = Directory('$other.lightkiln.assets');
    if (masks.existsSync()) masks.renameSync('$raw.e4pix.assets');
    elsewhere.deleteSync(recursive: true);
  }

  List<String> maskIds(String ending) => [
    for (final f in Directory('$raw$ending').listSync()) p.basenameWithoutExtension(f.path),
  ]..sort();

  Map<String, dynamic> assetsOnDisk() =>
      (jsonDecode(sidecar.readAsStringSync()) as Map<String, dynamic>)['assets'] as Map<String, dynamic>;

  group('only the old file exists', () {
    for (final name in ['everything', 'tolerant_unknowns', 'local_sam_lenscorrected']) {
      test('$name, from 2.10.1: read, saved to a new file, and unchanged, without a backup', () async {
        old.writeAsBytesSync(v1FixtureBytes(name));
        final before = oldFiles();
        final r = await load(source: kFixtureSource);
        expect((r.fileVersion, r.fingerprint.isAbsent), (1, true));
        expect(r.file.document, migrateFixtureModel(name).document);
        expect(sidecar.existsSync(), isFalse, reason: 'reading writes nothing');

        final w = await write(r.file.copyWith(rating: 4), r.fingerprint) as SidecarWritten;
        final again = await load(source: kFixtureSource);
        expect((again.fileVersion, again.file.rating, again.fingerprint), (kSidecarV2Version, 4, w.fingerprint));
        expect(again.file.document, r.file.document);

        expect(await write(again.file.copyWith(rating: 5), again.fingerprint), isA<SidecarWritten>());
        expect((await load(source: kFixtureSource)).file.rating, 5);
        expect(oldFiles(), before);
        expect(dir.listSync(), hasLength(2));
      });
    }

    test('from a test build before 3.0.0, version 2: the same', () async {
      await putOld(sampleFile());
      final before = oldFiles();
      final r = await load();
      expect((r.fileVersion, r.fingerprint.isAbsent, r.file.rating, r.file.flag), (2, true, 3, ShotFlag.pick));
      expect(r.file.document, sampleDocument());
      expect(await write(r.file, r.fingerprint), isA<SidecarWritten>());
      expect((await load()).file.document, sampleDocument());
      expect(oldFiles(), before);
    });

    test('a recorded size that differs from the photo is flagged as usual', () async {
      await putOld(sampleFile());
      final r = await load(source: kSampleSource.copyWith(width: 6024, height: 4016));
      expect((r.sourceMismatch, r.fingerprint.isAbsent), (true, true));
    });
  });

  group('the next write compares with the new file only', () {
    test('the old file has changed or is gone: written', () async {
      await putOld(sampleFile());
      final r = await load();
      old.writeAsStringSync('changed by another device');
      final w = await write(r.file.copyWith(rating: 1), r.fingerprint) as SidecarWritten;
      expect(old.readAsStringSync(), 'changed by another device');
      old.deleteSync();
      expect(await write(r.file.copyWith(rating: 2), w.fingerprint), isA<SidecarWritten>());
      expect((await load()).file.rating, 2);
    });

    test('a new file has appeared since: conflict, and nothing is written', () async {
      await putOld(sampleFile());
      final r = await load();
      sidecar.writeAsBytesSync(encodeV2Bytes(sampleFile().copyWith(rating: 5)));
      final before = sidecar.readAsBytesSync();
      final result = await write(r.file.copyWith(rating: 1), r.fingerprint);
      expect((result as SidecarWriteConflict).found, SidecarFingerprint.ofBytes(before));
      expect(sidecar.readAsBytesSync(), before);
    });
  });

  group('both files exist', () {
    test('only the new one counts', () async {
      await putOld(sampleFile());
      sidecar.writeAsBytesSync(encodeV2Bytes(defaults().copyWith(rating: 1)));
      final r = await load();
      expect(r.file.rating, 1);
      expect(r.file.document.locals, isEmpty);
      expect(r.fingerprint, SidecarFingerprint.ofBytes(sidecar.readAsBytesSync()));
    });

    for (final (what, content, failure) in [
      ('damaged', '{"schema": ', SidecarReadFailure.corrupt),
      ('from a newer version', '{"schema": "e4pix.sidecar", "version": 3}', SidecarReadFailure.newerVersion),
    ]) {
      test('the new one is $what: an error, and the old one is not used instead', () async {
        await putOld(sampleFile());
        sidecar.writeAsStringSync(content);
        final r = await read() as SidecarV2Failed;
        expect((r.failure, r.fingerprint), (failure, SidecarFingerprint.ofBytes(sidecar.readAsBytesSync())));
      });
    }
  });

  group('back to the defaults', () {
    test('next to an old file the defaults are written, and stay written', () async {
      await putOld(sampleFile());
      final before = oldFiles();
      final r = await load();
      final w = await write(defaults(), r.fingerprint) as SidecarWritten;
      final again = await load();
      expect((again.file.isDefault, again.file.rating, again.file.flag), (true, 0, ShotFlag.none));

      final edited = await write(defaults().copyWith(rating: 2), w.fingerprint) as SidecarWritten;
      expect(await write(defaults(), edited.fingerprint), isA<SidecarWritten>());
      expect((await load()).file.isDefault, isTrue, reason: 'the old edits do not come back');
      expect(oldFiles(), before);
    });

    test('once the old file is gone, the new one is deleted as usual', () async {
      await putOld(sampleFile());
      final w = await write(defaults(), SidecarFingerprint.absent) as SidecarWritten;
      old.deleteSync();
      expect(await write(defaults(), w.fingerprint), isA<SidecarDeleted>());
      expect(await read(), isA<SidecarV2Absent>());
    });
  });

  group('the old file is unreadable', () {
    test('reported like a new one; discarding renames it with its masks', () async {
      await putOld(noiseFile(2));
      old.writeAsStringSync('{ broken');
      final r = await read() as SidecarV2Failed;
      expect((r.failure, r.canDiscard), (SidecarReadFailure.corrupt, true));

      old.writeAsStringSync('{ broken, but edited');
      expect(await SidecarV2Io.discardUnreadable(raw, expected: r.fingerprint!), isA<SidecarWriteConflict>());
      expect(old.existsSync(), isTrue);

      final now = await read() as SidecarV2Failed;
      final moved = (await SidecarV2Io.discardUnreadable(raw, expected: now.fingerprint!) as SidecarDiscarded).movedTo;
      expect(p.basename(moved), startsWith('IMG_0001.ARW.e4pix.json.corrupt-'));
      expect(File(moved).readAsStringSync(), '{ broken, but edited');
      expect(Directory('$raw.e4pix.assets${moved.substring(old.path.length)}').listSync(), hasLength(2));
      expect(await read(), isA<SidecarV2Absent>());
    });
  });

  group('masks in the old folder', () {
    List<List<int>> pixels(SidecarV2 file) => [
      for (final l in file.document.locals) (l.components.single as RasterComponent).asset.pixels,
    ];

    /// Gives the mask of the first local adjustment a type that this version does not know. It then has only
    /// a table entry and no pixels in the document.
    void makeFirstUnknown() {
      final json = jsonDecode(old.readAsStringSync()) as Map<String, dynamic>;
      final component = ((json['document'] as Map)['locals'] as List)[0]['components'][0] as Map;
      expect(component['asset'], startsWith('a_'));
      component['type'] = 'from_the_future';
      old.writeAsStringSync(jsonEncode(json));
    }

    test('all are saved in the new folder, and nothing needs the old one afterwards', () async {
      await putOld(noiseFile(2));
      final before = oldFiles();
      expect(before, hasLength(3));
      final r = await load();
      expect(pixels(r.file), pixels(noiseFile(2)));
      expect(await write(r.file.copyWith(rating: 1), r.fingerprint), isA<SidecarWritten>());
      expect(oldFiles(), before);
      expect(maskIds('.lightkiln.assets'), maskIds('.e4pix.assets'));

      old.deleteSync();
      Directory('$raw.e4pix.assets').deleteSync(recursive: true);
      expect(pixels((await load()).file), pixels(noiseFile(2)));
    });

    test('also one that only an unknown entry uses', () async {
      await putOld(noiseFile(2));
      makeFirstUnknown();
      final before = oldFiles();
      final r = await load();
      expect(r.file.carriedAssets, hasLength(1));
      final w = await write(r.file.copyWith(rating: 1), r.fingerprint) as SidecarWritten;
      expect(assetsOnDisk(), hasLength(2));
      expect(maskIds('.lightkiln.assets'), contains(r.file.carriedAssets.keys.single));
      expect(oldFiles(), before);

      // Once more with the entry as it was read, now without the old folder.
      old.deleteSync();
      Directory('$raw.e4pix.assets').deleteSync(recursive: true);
      expect(await write(r.file.copyWith(rating: 2), w.fingerprint), isA<SidecarWritten>());
      final id = r.file.carriedAssets.keys.single;
      expect((assetsOnDisk()[id] as Map)['file'], 'IMG_0001.ARW.lightkiln.assets/$id.mask');
      expect(maskIds('.lightkiln.assets'), contains(id));
    });

    test('one that is not there yet, because it is still being synced: found by the new file later', () async {
      await putOld(noiseFile(2));
      final masks = Directory('$raw.e4pix.assets'), late = Directory(p.join(dir.path, 'late'));
      masks.renameSync(late.path);
      final r = await load();
      expect(r.unknowns, hasLength(2));
      final w = await write(r.file.copyWith(rating: 1), r.fingerprint) as SidecarWritten;
      expect(Directory('$raw.lightkiln.assets').existsSync(), isFalse);

      late.renameSync(masks.path);
      final again = await load();
      expect(again.unknowns, isEmpty);
      expect(pixels(again.file), pixels(noiseFile(2)));
      expect(await write(again.file, w.fingerprint), isA<SidecarWritten>());
      expect(maskIds('.lightkiln.assets'), maskIds('.e4pix.assets'));
    });

    test('a table entry cannot name any other file', () async {
      await putOld(noiseFile(2));
      final id = maskIds('.e4pix.assets').first;
      for (final name in ['../$id.mask', 'IMG_0002.ARW.e4pix.assets/$id.mask', 'IMG_0001.ARW.e4pix.assets/../x']) {
        final json = jsonDecode(old.readAsStringSync()) as Map<String, dynamic>;
        ((json['assets'] as Map)[id] as Map)['file'] = name;
        sidecar.writeAsStringSync(jsonEncode(json));
        final r = await load();
        expect(r.file.carriedAssets.keys, [id], reason: name);
        expect(await write(r.file, r.fingerprint), isA<SidecarWritten>());
        expect((assetsOnDisk()[id] as Map)['file'], name);
        sidecar.deleteSync();
      }
    });
  });

  test('exists: with either file', () async {
    expect(await SidecarV2Io.exists(raw), isFalse);
    old.writeAsStringSync('{}');
    expect(await SidecarV2Io.exists(raw), isTrue);
    old.renameSync(sidecar.path);
    expect(await SidecarV2Io.exists(raw), isTrue);
  });
}
