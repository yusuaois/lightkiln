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

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/models/tethered_shot.dart';
import 'package:e4pix/persistence/asset_store.dart';
import 'package:e4pix/persistence/codec_v2/codec_v2.dart';
import 'package:e4pix/persistence/sidecar_io_types.dart';

import '../helpers/document_samples.dart';
import '../helpers/sidecar_helpers.dart';
import '../helpers/sidecar_v2_helpers.dart';

void main() {
  late Directory dir;
  late String raw;
  late File sidecar;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('e4pix_v2_io_');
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

  group('没有 sidecar', () {
    test('读到「不存在」；全默认写入什么都不动；有内容时写出，返回新指纹', () async {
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

  group('指纹（§3.5.9）：磁盘上的文件与读到时不一致就不写也不删', () {
    test('读之后被修改：不覆盖', () async {
      final w = await write(sampleFile(), SidecarFingerprint.absent) as SidecarWritten;
      final edited = sidecar.readAsStringSync().replaceFirst('"rating":3', '"rating":5');
      sidecar.writeAsStringSync(edited);
      final r = await write(sampleFile().copyWith(rating: 1), w.fingerprint);
      expect(r, isA<SidecarWriteConflict>());
      expect((r as SidecarWriteConflict).found.isAbsent, isFalse);
      expect(sidecar.readAsStringSync(), edited);
    });

    test('读之后被删除：不重新创建；全默认请求也不算「已删除」', () async {
      final w = await write(sampleFile(), SidecarFingerprint.absent) as SidecarWritten;
      sidecar.deleteSync();
      final r = await write(sampleFile().copyWith(rating: 1), w.fingerprint);
      expect((r as SidecarWriteConflict).found.isAbsent, isTrue);
      expect(sidecar.existsSync(), isFalse);
      expect(await write(empty(), w.fingerprint), isA<SidecarWriteConflict>());
    });

    test('读的时候不存在、之后才出现（晚挂载的存储、同步盘）：既不覆盖也不删除', () async {
      final other = SidecarV2Codec.toBytes(SidecarV2Codec.encodeEmbedded(sampleFile(), writer: kTestWriter));
      sidecar.writeAsBytesSync(other);
      expect(await write(sampleFile().copyWith(rating: 1), SidecarFingerprint.absent), isA<SidecarWriteConflict>());
      expect(await write(empty(), SidecarFingerprint.absent), isA<SidecarWriteConflict>());
      expect(sidecar.readAsBytesSync(), other);
    });

    test('全默认：只在指纹一致时删除 sidecar 和它的资产目录', () async {
      final w = await write(sampleFile(), SidecarFingerprint.absent) as SidecarWritten;
      expect(await write(empty(), w.fingerprint), isA<SidecarDeleted>());
      expect(sidecar.existsSync(), isFalse);
      expect(Directory(AssetStore(sidecar.path).dirPath).existsSync(), isFalse);
    });

    test('读到的文件里有读不懂的顶层键：用户改回默认后仍然写入（不删除）', () async {
      final j = jsonDecode(utf8.decode(encodeV2Bytes(empty(), writer: kTestWriter))) as Map<String, dynamic>;
      j['futureTopLevel'] = {'keep': true};
      sidecar.writeAsStringSync(jsonEncode(j));
      final r = await read() as SidecarV2Loaded;
      expect(r.file.isDefault, isFalse);
      expect(await write(r.file, r.fingerprint), isA<SidecarWritten>());
      expect(jsonDecode(sidecar.readAsStringSync())['futureTopLevel'], {'keep': true});
    });
  });

  group('读不出来的原文件：不覆盖、不删除', () {
    test('JSON 损坏：读失败带指纹（可以放弃）；全默认写入跳过；有内容时先改名为 .corrupt-*', () async {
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

    test('已知结构不对（JSON 合法）：invalidContent，同样不覆盖', () async {
      final j = jsonDecode(utf8.decode(encodeV2Bytes(sampleFile()))) as Map<String, dynamic>;
      j['document']['develop'] = 'not-an-object';
      sidecar.writeAsStringSync(jsonEncode(j));
      final before = sidecar.readAsBytesSync();
      final r = await read() as SidecarV2Failed;
      expect((r.failure, r.canDiscard), (SidecarReadFailure.invalidContent, true));
      expect(await write(empty(), r.fingerprint!), isA<SidecarWriteSkipped>());
      expect(sidecar.readAsBytesSync(), before);
    });

    test('更新的版本写出：只读，编辑时返回错误，不覆盖、不能放弃', () async {
      sidecar.writeAsStringSync('{"schema": "e4pix.sidecar", "version": 3, "document": {}}');
      final before = sidecar.readAsBytesSync();
      final r = await read() as SidecarV2Failed;
      expect((r.failure, r.canDiscard), (SidecarReadFailure.newerVersion, false));
      expect(await write(sampleFile(), SidecarFingerprint.ofBytes(before)), isA<SidecarWriteFailed>());
      expect(sidecar.readAsBytesSync(), before);
    });

    test('暂时读不出（被其他程序独占）：unreadable，不给指纹，不能放弃', () async {
      await write(sampleFile(), SidecarFingerprint.absent);
      final unlock = await lockForRead(sidecar.path);
      if (unlock == null) {
        markTestSkipped('无法构造读不出的文件');
        return;
      }
      try {
        final r = await read() as SidecarV2Failed;
        expect((r.failure, r.fingerprint, r.canDiscard), (SidecarReadFailure.unreadable, null, false));
      } finally {
        await unlock();
      }
    });

    test('放弃损坏的文件：只改名读失败时的那一份（资产目录一起改名）；之后变了就不动', () async {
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

  group('基础设施（阶段 2 的用例在 v2 上的版本）', () {
    test('写到一半中断：残留的 tmp 文件不影响读取，原文件完好，下一次写入正常', () async {
      final w = await write(sampleFile(), SidecarFingerprint.absent) as SidecarWritten;
      final good = sidecar.readAsBytesSync();
      File('${sidecar.path}.tmp-deadbeef').writeAsStringSync('{"schema": "e4pix.side');
      final r = await read() as SidecarV2Loaded;
      expect(sidecar.readAsBytesSync(), good);
      expect(await write(r.file.copyWith(rating: 5), w.fingerprint), isA<SidecarWritten>());
      expect((await read() as SidecarV2Loaded).file.rating, 5);
    });

    test('栅格总量超过 2MB：写旁路文件，读回像素哈希一致；去掉后清理文件和目录', () async {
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

    test('全默认：编辑文件删掉了、旁路的资产清理不掉：算删掉了', () async {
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
        markTestSkipped('无法在本平台 / 当前用户下构造只读目录');
        return;
      }
      try {
        expect(await write(empty(), w.fingerprint), isA<SidecarDeleted>());
      } finally {
        await restore();
      }
      expect(sidecar.existsSync(), isFalse);
      expect(assets.existsSync(), isTrue, reason: '确实没有清理掉');
    });

    test('读的时候盘断开、马上又接上：读失败或者读到，不算没有', () async {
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
        expect(await reading, isNot(isA<SidecarV2Absent>()), reason: '第 ${i + 1} 次');
      }
    });

    test('只读目录：写入失败时返回错误，原文件不变', () async {
      final w = await write(sampleFile(), SidecarFingerprint.absent) as SidecarWritten;
      final before = sidecar.readAsBytesSync();
      final restore = await denyWrites(dir);
      if (restore == null) {
        markTestSkipped('无法在本平台 / 当前用户下构造只读目录');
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

  test('Q8：sidecar 记录的 S0 尺寸与这次解码的源图不符时标记出来（不改数据）', () async {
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

  test('星级、旗标往返', () async {
    final w = await write(empty().copyWith(rating: 2, flag: ShotFlag.reject), SidecarFingerprint.absent);
    expect(w, isA<SidecarWritten>());
    final r = await read() as SidecarV2Loaded;
    expect((r.file.rating, r.file.flag), (2, ShotFlag.reject));
  });
  // ---- v1 files ----
  group('v1 文件', () {
    group('M3 备份', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('e4pix_v2_m3_'));
    tearDown(() => dir.deleteSync(recursive: true));

    for (final name in ['everything', 'tolerant_unknowns', 'local_sam_lenscorrected']) {
      test('$name：第一次写入后 .v1.bak 与原文件逐字节相同；第二次写入不再动 .bak', () async {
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

    test('已有的备份读不出（被别的程序占着）：用下一个名字，照样写成', () async {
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
    }, skip: Platform.isWindows ? false : '只有 Windows 上锁住的文件别人读不出');

    for (final (what, existing, backups) in [
      ('还没有备份', null, ['.v1.bak']),
      ('已有的备份内容相同', v1FixtureBytes('everything'), ['.v1.bak']),
      ('已有的备份内容不同', [1, 2, 3], ['.v1.bak', '.v1-2.bak']),
    ]) {
      test('全部重置、文件要删掉之前也备份；$what', () async {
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


    group('M4 未知项写回', () {
    test('v1 的未知画笔 id、读不懂的 marks 迁移后在 extras 里，写回后还在（逐字节）', () async {
      final v1 = v1FixtureJson('tolerant_unknowns');
      final marks = (v1['params'] as Map)['brushMarks'] as Map;
      final overlay = (marks['dodge_burn'] as List).where((m) => m['mode'] == 'overlay').toList();
      expect(overlay, hasLength(1));

      final dir = Directory.systemTemp.createTempSync('e4pix_v2_m4_');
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

  test('读取 v1：读失败的分类与 v1 相同（JSON 损坏 → corrupt，结构不对 → invalidContent）', () async {
    final dir = Directory.systemTemp.createTempSync('e4pix_v2_read_');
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
