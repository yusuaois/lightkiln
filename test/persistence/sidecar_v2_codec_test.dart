// Codec of the v2 sidecar: canonical encoding and round trips, fault tolerance, strokes in
// snapshots written as references, content fingerprints derived from the codec, and retarget.

import 'dart:convert';
import 'dart:ui' show Rect;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/models/lens_correction_params.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/persistence/codec_v2/codec_v2.dart';

import '../helpers/document_samples.dart';
import '../helpers/codec_v2_helpers.dart';

Map<String, dynamic> _json(SidecarV2 f) =>
    jsonDecode(utf8.decode(encodeV2Bytes(f))) as Map<String, dynamic>;

SidecarV2 _decode(Map<String, dynamic> json, {List<String>? unknowns}) =>
    decodeV2Bytes(utf8.encode(jsonEncode(json)), unknowns: unknowns);

void main() {
  group('往返', () {
    test('decode(encode(doc)) == doc；我们自己写出的文件 encode(decode(bytes)) == bytes', () {
      final f = sampleFile();
      final bytes = encodeV2Bytes(f);
      final g = decodeV2Bytes(bytes);
      expect(g.document, f.document);
      expect((g.rating, g.flag), (f.rating, f.flag));
      expect(g.writer, f.writer);
      expect(encodeV2Bytes(g), bytes);
      expect(g.document.fp, f.document.fp);
    });

    test('顶层结构与键顺序固定；笔画点是 deflate + base64 的 f32x2u8u16/1', () {
      final j = _json(sampleFile());
      expect(j.keys.toList(), ['schema', 'version', 'writer', 'source', 'rating', 'flag', 'document', 'assets']);
      expect((j['schema'], j['version']), ('e4pix.sidecar', 2));
      expect(j['source'], {
        'w': 6000,
        'h': 4000,
        'orientation': {'convention': 'libraw-default-flip', 'flip': 6},
        'decoder': {'name': 'libraw', 'version': '0.22.0', 'demosaic': 'ahd'},
      });
      final doc = j['document'] as Map;
      expect(doc.keys.toList(), ['revision', 'develop', 'geometry', 'retouch', 'locals', 'snapshots', 'output']);
      final stroke = (doc['retouch']['layers'][0]['strokes'][0]) as Map;
      expect(stroke.keys.toList(), [
        'id', 'tool', 'toolV', 'mode', 'radius', 'hardness', 'flow', 'opacity', 'pressure', 'pts', 'data',
      ]);
      expect((stroke['pts'] as Map).keys.toList(), ['f', 'n', 'z', 'b64']);
      expect((stroke['pts']['f'], stroke['pts']['n'], stroke['pts']['z']), ('f32x2u8u16/1', 12, 'deflate'));
    });

    test('畸变的缩放：不是 1 才写，没有这个键当 1，0 和负数不收', () {
      SidecarV2 of(double scale) => SidecarV2(
        document: EditDocument(
          source: const SourceInfo(600, 400),
          geometry: DocumentGeometry(
            lens: LensCorrectionParams(distortionEnabled: true, distortionK1: -0.08, distortionScale: scale),
          ),
        ),
      );
      Map<String, dynamic> lensOf(Map<String, dynamic> j) =>
          (j['document'] as Map)['geometry']['lens'] as Map<String, dynamic>;

      final plain = _json(of(1));
      expect(lensOf(plain).keys.toList(), [
        'distortionEnabled', 'k', 'center', 'caEnabled', 'caRed', 'caBlue', 'vignettingEnabled', 'vignettingK',
      ]);
      expect(_decode(plain).document.geometry.lens.distortionScale, 1);

      final scaled = _json(of(1.06));
      expect(lensOf(scaled)['scale'], 1.06);
      expect(_decode(scaled).document, of(1.06).document);
      expect(of(1.06).document.fp, isNot(of(1).document.fp));

      for (final bad in [0, -1.06]) {
        lensOf(scaled)['scale'] = bad;
        expect(() => _decode(scaled), throwsFormatException, reason: '$bad');
      }
    });

    test('标准图的 source：flutter-codec 约定，记下 EXIF 原值；不认识的约定和键原样保留', () {
      final std = SidecarV2(
        document: const EditDocument(
          source: SourceInfo(
            48,
            32,
            orientation: SourceOrientation.flutterCodec(exif: 6),
            decoder: SourceDecoder('flutter'),
          ),
        ),
        rating: 1,
      );
      final j = _json(std);
      expect(j['source'], {
        'w': 48,
        'h': 32,
        'orientation': {'convention': 'flutter-codec', 'exif': 6},
        'decoder': {'name': 'flutter'},
      });
      j['source']['orientation'] = {'convention': 'future-convention', 'extra': [1, 2]};
      j['source']['note'] = 'x';
      final back = _decode(j);
      expect(back.document.source.orientation.convention, 'future-convention');
      expect(_json(back)['source'], {
        'w': 48,
        'h': 32,
        'orientation': {'convention': 'future-convention', 'extra': [1, 2]},
        'decoder': {'name': 'flutter'},
        'note': 'x',
      });
    });

    test('每一层对象里读不懂的键原样写回（含值类型子对象：grain、pressure、pts、data、frame）', () {
      final j = _json(sampleFile());
      final doc = j['document'] as Map;
      doc['futureDoc'] = {'a': 1};
      doc['develop']['futureDev'] = true;
      doc['develop']['grain']['futureGrain'] = 2;
      doc['geometry']['lens']['futureLens'] = [3];
      doc['locals'][0]['futureLocal'] = 'x';
      doc['locals'][0]['effect']['params']['futureParam'] = 0.5;
      doc['locals'][0]['effect']['futureEffect'] = 1;
      final comp = doc['locals'][0]['components'][1] as Map; // brush
      comp['futureComp'] = null;
      final stroke = comp['strokes'][0] as Map;
      stroke['futureStroke'] = {'k': 'v'};
      stroke['pressure']['futurePressure'] = 1;
      stroke['pts']['futurePts'] = 'p';
      doc['locals'][0]['components'][0]['frame']['futureFrame'] = 4;
      final rs = doc['retouch']['layers'][0]['strokes'][0] as Map;
      rs['data']['futureData'] = 5;
      doc['retouch']['layers'][0]['futureLayer'] = 6;
      doc['snapshots']['h_snap2']['futureSnap'] = 7;
      doc['output']['sr']['futureSr'] = 8;
      j['futureTop'] = 9;

      final back = _decode(j);
      expect(jsonDecode(utf8.decode(encodeV2Bytes(back))), j);
    });
  });

  group('容错：sidecar 的 5 个用例在 v2 上的移植版本', () {
    test('① 未知组件类型 / 更新版本的组件：变成占位，其余内容照常读出，写回逐字节不变', () {
      final j = _json(sampleFile());
      final comps = j['document']['locals'][1]['components'] as List;
      comps.insert(1, {'id': 'c_future', 'type': 'depthRange', 'v': 1, 'op': 'add', 'enabled': true, 'opacity': 1.0, 'hue': 0.3});
      (comps[0] as Map)['v'] = 2; // A newer version of linear.
      final unknowns = <String>[];
      final f = _decode(j, unknowns: unknowns);
      final got = f.document.locals[1].components;
      expect(got[0], isA<UnknownComponent>());
      expect(got[1], isA<UnknownComponent>());
      expect((got[1] as UnknownComponent).type, 'depthRange');
      expect(got[2], isA<RadialGradientComponent>());
      expect(f.document.locals[0], sampleDocument().locals[0]);
      expect(unknowns, hasLength(2));
      expect(jsonDecode(utf8.decode(encodeV2Bytes(f))), j);
      // A placeholder has no effect when rendering.
      expect(got[1].enabled, isFalse);
    });

    test('② 未知修饰工具 id / 更新的工具版本：变成占位，同一层的其余笔画照常读出', () {
      final j = _json(sampleFile());
      final strokes = j['document']['retouch']['layers'][0]['strokes'] as List;
      final liquify = Map<String, dynamic>.from(strokes[0] as Map)
        ..['id'] = 's_liquify'
        ..['tool'] = 'liquify'
        ..['data'] = {'strength': 0.4};
      strokes.insert(1, liquify);
      (strokes[2] as Map)['toolV'] = 9; // A newer version of heal.
      final f = _decode(j);
      final items = f.document.retouch.layers.single.strokes;
      expect(items.map((s) => s.runtimeType).toList(), [
        RetouchStroke, UnknownRetouchStroke, UnknownRetouchStroke, RetouchStroke, RetouchStroke, RetouchStroke,
      ]);
      expect((items[1] as UnknownRetouchStroke).toolId, 'liquify');
      expect((items[1] as UnknownRetouchStroke).id.value, 's_liquify');
      expect(jsonDecode(utf8.decode(encodeV2Bytes(f))), j);
    });

    test('③ 缺字段：只有缺字段的那一项变成占位', () {
      final j = _json(sampleFile());
      final doc = j['document'] as Map;
      (doc['locals'][1]['components'][0] as Map).remove('end'); // The linear gradient has no end.
      (doc['locals'][0]['components'][1]['strokes'][0] as Map).remove('radius'); // The stroke has no radius → the whole brush component.
      (doc['retouch']['layers'][0]['strokes'][1] as Map).remove('data'); // The retouch stroke has no tool data.
      (doc['locals'][2] as Map).remove('effect'); // The local adjustment has no effect → the whole item becomes a placeholder.
      final unknowns = <String>[];
      final f = _decode(j, unknowns: unknowns);
      final d = f.document;
      expect(d.locals[1].components[0], isA<UnknownComponent>());
      expect(d.locals[1].components[1], isA<RadialGradientComponent>());
      expect(d.locals[0].components[1], isA<UnknownComponent>());
      expect(d.locals[0].components[0], isA<RasterComponent>());
      expect(d.retouch.layers.single.strokes[1], isA<UnknownRetouchStroke>());
      expect(d.retouch.layers.single.strokes[0], isA<RetouchStroke>());
      expect(d.locals[2].isPlaceholder, isTrue);
      expect(d.locals[2].id.value, 'l_hist');
      expect(d.develop, sampleDocument().develop);
      // Snapshot 1 references that stroke (s_a), which cannot be read, so the whole snapshot
      // becomes a placeholder.
      expect(d.snapshots[const NodeId('h_snap1')], isA<UnknownSnapshot>());
      expect(d.snapshots[const NodeId('h_snap2')], isA<HistorySnapshot>());
      expect(unknowns, hasLength(5));
      expect(jsonDecode(utf8.decode(encodeV2Bytes(f))), j);
    });

    test('④ 未知枚举值：组合方式、笔画模式、明亮度预设、污点修复状态', () {
      final j = _json(sampleFile());
      final doc = j['document'] as Map;
      doc['locals'][1]['components'][1]['op'] = 'xor';
      doc['locals'][1]['components'][2]['curve'] = {'lo': 0.2}; // The custom curve lacks a field.
      doc['locals'][0]['components'][2]['curve'] = 'quartertones';
      doc['locals'][2]['components'][0]['strokes'][0]['mode'] = 'smudge';
      doc['retouch']['layers'][0]['strokes'][3]['data']['autoSource'] = 'magic';
      doc['locals'][0]['effect']['type'] = 'curvesEffect';
      final f = _decode(j);
      final d = f.document;
      expect(d.locals[1].components[1], isA<UnknownComponent>());
      expect(d.locals[1].components[2], isA<UnknownComponent>());
      expect(d.locals[0].components[2], isA<UnknownComponent>());
      expect(d.locals[2].components[0], isA<UnknownComponent>());
      expect(d.retouch.layers.single.strokes[3], isA<UnknownRetouchStroke>());
      expect(d.locals[0].effect, isA<UnknownEffect>());
      expect(d.locals[0].components[1], isA<BrushComponent>());
      expect(jsonDecode(utf8.decode(encodeV2Bytes(f))), j);
    });

    test('⑤ 栅格组件往返：像素、frame、provenance 不变；资产缺失时占位、引用和资产条目都保留', () {
      final f = sampleFile();
      final g = decodeV2Bytes(encodeV2Bytes(f));
      final r = g.document.locals[0].components[0] as RasterComponent;
      final want = f.document.locals[0].components[0] as RasterComponent;
      expect(r.asset.pixels, want.asset.pixels);
      expect(r.frame, want.frame);
      expect(r.provenance, want.provenance);
      expect(r.asset.id, want.asset.id);

      // Not in the asset table: a placeholder (missingAsset) whose reference is written back
      // verbatim.
      final j = _json(f);
      final assets = j.remove('assets') as Map;
      final unknowns = <String>[];
      final miss = _decode(j, unknowns: unknowns);
      final u = miss.document.locals[0].components[0] as UnknownComponent;
      expect(u.missingAsset, isTrue);
      // One in the current document and one in the snapshot, which has the same local adjustment
      // with the component inline.
      expect(unknowns, [for (final _ in [0, 1]) contains('缺失')]);
      // The same local adjustment in the snapshot too.
      final snapLocal = (miss.document.snapshots[const NodeId('h_snap1')] as HistorySnapshot).locals[0];
      expect(snapLocal.components[0], isA<UnknownComponent>());
      expect(jsonDecode(utf8.decode(encodeV2Bytes(miss))), j);

      // The asset entry exists but its hash differs (changed from outside): also a placeholder. The
      // entry is kept, not cleaned up as an orphan.
      final entry = Map<String, dynamic>.from(assets.values.single as Map)..['sha256'] = 'f' * 64;
      final bad = Map<String, dynamic>.from(j)..['assets'] = {assets.keys.single: entry};
      final b = _decode(bad);
      expect(b.document.locals[0].components[0], isA<UnknownComponent>());
      expect(b.carriedAssets.keys, [assets.keys.single]);
      expect(jsonDecode(utf8.decode(encodeV2Bytes(b))), bad);
    });

    test('只有 JSON 外层的已知结构读不懂时整份失败（由 IO 层报 invalidContent，不覆盖原文件）', () {
      final j = _json(sampleFile());
      j['document']['develop']['exposure'] = 'bright';
      expect(() => _decode(j), throwsFormatException);
      final k = _json(sampleFile())..['schema'] = 'other';
      expect(() => _decode(k), throwsFormatException);
    });
  });

  group('快照（§3.5.2）', () {
    test('快照里与本文件更早内联写出的笔画（id 和 fp 都相同）写成引用；往返后内容相同', () {
      final f = sampleFile();
      final j = _json(f);
      final snap = j['document']['snapshots']['h_snap1'] as Map;
      final refs = [
        ...(snap['retouch']['layers'][0]['strokes'] as List),
        ...(snap['locals'][0]['components'][1]['strokes'] as List),
      ];
      expect(refs, hasLength(7));
      for (final r in refs) {
        expect((r as Map).keys.toList(), ['ref', 'fp']);
        expect(r['fp'], matches(RegExp(r'^[0-9a-f]{16}$')));
      }
      // The stroke of snapshot 2 occurs nowhere else, so it is inline.
      final s2 = j['document']['snapshots']['h_snap2']['locals'][0]['components'][0]['strokes'][0] as Map;
      expect(s2.containsKey('pts'), isTrue);
      expect(decodeV2Bytes(encodeV2Bytes(f)).document, f.document);
    });

    test('快照里的恢复历史画面：效果连同它引用的快照 id 往返；与当前文档同一笔的笔画写成引用', () {
      final d = sampleDocument();
      final restore = d.locals.firstWhere((l) => l.effect is HistoryRestoreEffect);
      final snap3 = HistorySnapshot(
        label: '快照 3',
        at: DateTime.utc(2026, 11, 3),
        fromRevision: 20,
        develop: d.develop,
        retouch: d.retouch,
        locals: d.locals,
      );
      final f = SidecarV2(document: d.withSnapshot(const NodeId('h_snap3'), snap3));
      final j = _json(f);
      final locals = j['document']['snapshots']['h_snap3']['locals'] as List;
      final written = locals.firstWhere((l) => l['id'] == restore.id.value) as Map;
      expect(written['effect']['type'], 'historyRestore');
      expect(written['effect']['snapshot'], (restore.effect as HistoryRestoreEffect).snapshotId.value);
      for (final c in written['components'] as List) {
        for (final st in (c['strokes'] as List? ?? const [])) {
          expect((st as Map).keys.toList(), ['ref', 'fp']);
        }
      }
      final back = decodeV2Bytes(encodeV2Bytes(f)).document;
      expect(back, f.document);
      final again = back.snapshots[const NodeId('h_snap3')]! as HistorySnapshot;
      expect(again.locals.firstWhere((l) => l.id == restore.id).effect, restore.effect);
      // In the sub-document of this snapshot, the nested reference to an older snapshot works.
      expect(back.snapshotDocumentWithLocals(const NodeId('h_snap3'))!.snapshotRefStatus(const NodeId('h_snap1')), SnapshotRefStatus.ok);
    });

    test('当前文档删掉一笔以后，快照里的这一笔自动内联；改过的同 id 笔画也内联', () {
      final f = sampleFile();
      final d = f.document;
      final layer = d.retouch.layers.single;
      final edited = (layer.strokes[1] as RetouchStroke);
      final moved = RetouchStroke(
        stroke: edited.stroke.copyWith(radius: 99),
        toolId: edited.toolId,
        toolVersion: edited.toolVersion,
        data: edited.data,
      );
      final doc2 = d.copyWith(
        retouch: RetouchStack(layers: [layer.copyWith(strokes: [moved, ...layer.strokes.skip(2)])]),
      );
      final f2 = f.copyWith(document: doc2);
      final j = _json(f2);
      final snapStrokes = j['document']['snapshots']['h_snap1']['retouch']['layers'][0]['strokes'] as List;
      expect(snapStrokes[0].containsKey('pts'), isTrue); // Deleted: inline.
      expect(snapStrokes[1].containsKey('pts'), isTrue); // Changed: another fp, so inline.
      expect(snapStrokes[2].keys.toList(), ['ref', 'fp']);
      final back = decodeV2Bytes(encodeV2Bytes(f2));
      expect(back.document, doc2);
      expect(back.document.snapshots, d.snapshots);
    });

    test('引用解析不了（悬空、fp 不符）：整个快照变成 UnknownSnapshot 原样保留，其余内容照常', () {
      for (final mutate in <void Function(Map)>[
        (r) => r['ref'] = 's_nonexistent',
        (r) => r['fp'] = '0123456789abcdef',
      ]) {
        final j = _json(sampleFile());
        final snap = j['document']['snapshots']['h_snap1'] as Map;
        mutate(snap['locals'][0]['components'][1]['strokes'][0] as Map);
        final unknowns = <String>[];
        final f = _decode(j, unknowns: unknowns);
        final d = f.document;
        expect(d.snapshots[const NodeId('h_snap1')], isA<UnknownSnapshot>());
        expect(d.snapshots[const NodeId('h_snap2')], isA<HistorySnapshot>());
        expect(d.locals, sampleDocument().locals);
        expect(unknowns.single, contains('h_snap1'));
        // History brush strokes and history restores that use it are disabled when rendering.
        expect(d.snapshotRefStatus(const NodeId('h_snap1')), SnapshotRefStatus.unreadable);
        expect(jsonDecode(utf8.decode(encodeV2Bytes(f))), j);
      }
    });

    test('快照引用的状态：存在 / 不存在 / 读不懂 / 引用了不早于所在快照的快照', () {
      final d = sampleDocument();
      final s1 = d.snapshots[const NodeId('h_snap1')] as HistorySnapshot;
      final s2 = d.snapshots[const NodeId('h_snap2')] as HistorySnapshot;
      expect(d.snapshotRefStatus(const NodeId('h_snap1')), SnapshotRefStatus.ok);
      expect(d.snapshotRefStatus(const NodeId('h_snap1'), within: s2), SnapshotRefStatus.ok);
      expect(d.snapshotRefStatus(const NodeId('h_snap2'), within: s1), SnapshotRefStatus.notEarlier);
      expect(d.snapshotRefStatus(const NodeId('h_snap1'), within: s1), SnapshotRefStatus.notEarlier);
      expect(d.snapshotRefStatus(const NodeId('h_gone')), SnapshotRefStatus.missing);
    });
  });

  group('内容指纹', () {
    test('算法固定（快照引用把它写进了文件）：同一笔的指纹是常量', () {
      expect(fpHex(sampleStroke('s_a').fp), 'de6b90e762b6825e');
    });

    test('renderIrrelevant 里的字段不影响指纹；其他字段影响', () {
      final d = sampleDocument();
      final base = d.fp;
      final l0 = d.locals[0];
      // Names, ids, preset, revision, snapshot label.
      final renamed = LocalAdjustment(
        id: const NodeId('l_other'),
        name: 'x',
        enabled: l0.enabled,
        amount: l0.amount,
        invert: l0.invert,
        components: l0.components,
        effect: l0.effect,
        presetId: 'burn',
      );
      expect(renamed.fp, l0.fp);
      expect(d.copyWith(locals: [renamed, ...d.locals.skip(1)]).fp, base);
      expect(d.copyWith(revision: 99).fp, base);
      final s = sampleStroke('s_a');
      expect(s.copyWith(id: const NodeId('s_zzz')).fp, s.fp);
      // Fields that affect rendering.
      expect(d.copyWith(locals: [l0.copyWith(amount: 0.5), ...d.locals.skip(1)]).fp, isNot(base));
      expect(s.copyWith(hardness: 0.71).fp, isNot(s.fp));
      expect(s.copyWith(points: sampleStroke('s_a', x0: 100.5).points).fp, isNot(s.fp));
    });

    test('改一笔只重算这条路径：其余局部调整的指纹对象不变（结构共享）', () {
      final d = sampleDocument();
      final fps = [for (final l in d.locals) l.fp];
      final l2 = d.locals[2];
      final b = l2.components[0] as BrushComponent;
      final changed = l2.copyWith(components: [
        b.copyWith(strokes: [b.strokes[0].copyWith(radius: 1)]),
      ]);
      final d2 = d.copyWith(locals: [d.locals[0], d.locals[1], changed]);
      expect([for (final l in d2.locals) l.fp], [fps[0], fps[1], isNot(fps[2])]);
      expect(d2.fp, isNot(d.fp));
      expect(identical(d2.locals[0], d.locals[0]), isTrue);
    });

    test('读不懂的占位按原始 JSON 求指纹', () {
      final a = UnknownComponent(RawJson(const {'type': 'x', 'v': 1}));
      final b = UnknownComponent(RawJson(const {'type': 'x', 'v': 2}));
      expect(a.fp, isNot(b.fp));
      expect(UnknownComponent(RawJson(const {'type': 'x', 'v': 1})).fp, a.fp);
    });
  });

  test('retarget：坐标按 (W\'/W, H\'/H)，半径按 √(sx·sy)，仿制偏移、栅格 extent、种子一起换', () {
    final d = sampleDocument();
    final other = d.source.copyWith(width: 3000, height: 2000);
    final r = d.retarget(other);
    expect(r.source, other);
    final s = (r.locals[0].components[1] as BrushComponent).strokes[0];
    final s0 = (d.locals[0].components[1] as BrushComponent).strokes[0];
    expect(s.points[3], Vec2(s0.points[3].x / 2, s0.points[3].y / 2));
    expect(s.radius, s0.radius / 2);
    final raster = r.locals[0].components[0] as RasterComponent;
    expect(raster.frame.extent, const Rect.fromLTRB(0, 0, 3000, 2000));
    expect(raster.provenance!.seeds.first, (600.25, 400.0, 1));
    final clone = r.retouch.layers.single.strokes[0] as RetouchStroke;
    expect((clone.data as OffsetToolData).offset, const Vec2(-156, 20.25));
    final g = r.locals[1].components[1] as RadialGradientComponent;
    expect((g.center, g.rx, g.ry), (const Vec2(1250, 750), 200.0, 125.25));
    final snap = r.snapshots[const NodeId('h_snap1')] as HistorySnapshot;
    expect((snap.locals[0].components[1] as BrushComponent).strokes[0], s);
    // develop and the geometry parameters are normalized and do not change.
    expect((r.develop, r.geometry), (d.develop, d.geometry));
  });
}
