// 压力映射的编解码：流量的下限 minFlow、曲线 `gamma:<γ>`。
//   ① minFlow、gamma 往返（文档相等、字节相等）；键的位置在 minSize 之后；
//   ② 没有 minFlow 的文件读出来是 0，写回不多出这个键（逐字节不变）；minFlow 为 0 的笔画不写这个键；
//   ③ minSize、minFlow 钳到 [0, 1]；γ 钳到范围内；不是正的有限数的 γ、不认识的曲线名原样保留；
//   ④ pressure 里不认识的键与 minFlow 一起往返不丢；
//   ⑤ 不认识 minFlow 的版本把它留在 extras 里：那样的一笔与把它读成字段的一笔指纹相同（快照里的引用两边都解得开）。

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/persistence/codec_v2/codec_v2.dart';

import '../helpers/codec_v2_helpers.dart';
import '../helpers/document_samples.dart';

Map<String, dynamic> _json(SidecarV2 f) => jsonDecode(utf8.decode(encodeV2Bytes(f))) as Map<String, dynamic>;

SidecarV2 _decode(Map<String, dynamic> json, {List<String>? unknowns}) =>
    decodeV2Bytes(utf8.encode(jsonEncode(json)), unknowns: unknowns);

/// 一份只有一个画笔组件、一笔的文件（没有快照：手改这一笔不会让引用对不上）
SidecarV2 _fileWith(Stroke s) => SidecarV2(
  document: EditDocument(
    source: kSampleSource,
    locals: [
      sampleLocal('l_p', [BrushComponent(id: const NodeId('c_p'), strokes: [s])]),
    ],
  ),
  writer: kTestWriter,
);

Map<String, dynamic> _strokeJson(Map<String, dynamic> j) =>
    (j['document']['locals'][0]['components'][0]['strokes'][0]) as Map<String, dynamic>;

Stroke _strokeOf(SidecarV2 f) => (f.document.locals[0].components[0] as BrushComponent).strokes[0];

void main() {
  const mapped = PressureMapping(size: true, flow: true, curve: 'gamma:0.5', minSize: 0.3, minFlow: 0.1);

  test('① minFlow、gamma 往返；minFlow 写在 minSize 之后', () {
    final f = _fileWith(sampleStroke('s_p').copyWith(pressure: mapped));
    final bytes = encodeV2Bytes(f);
    final g = decodeV2Bytes(bytes);
    expect(g.document, f.document);
    expect(_strokeOf(g).pressure, mapped);
    expect(encodeV2Bytes(g), bytes);
    expect(g.document.fp, f.document.fp);
    final pr = _strokeJson(_json(f))['pressure'] as Map;
    expect(pr.keys.toList(), ['size', 'flow', 'curve', 'minSize', 'minFlow']);
    expect((pr['curve'], pr['minFlow']), ('gamma:0.5', 0.1));
  });

  test('② 没有 minFlow 的文件：读出来是 0，写回逐字节不变；minFlow 为 0 不写', () {
    final f = _fileWith(sampleStroke('s_p'));
    final bytes = encodeV2Bytes(f);
    final j = _json(f);
    expect((_strokeJson(j)['pressure'] as Map).keys.toList(), ['size', 'flow', 'curve', 'minSize']);
    final g = decodeV2Bytes(bytes);
    expect(_strokeOf(g).pressure.minFlow, 0);
    expect(encodeV2Bytes(g), bytes);
    // 整份样例文件（含快照、修饰笔画）同样
    final all = encodeV2Bytes(sampleFile());
    expect(utf8.decode(all).contains('minFlow'), isFalse);
    expect(encodeV2Bytes(decodeV2Bytes(all)), all);
  });

  test('③ minSize、minFlow 钳到 [0, 1]；γ 钳到范围内；读不出 γ 的、不认识的曲线名原样保留', () {
    PressureMapping read(void Function(Map pr) edit) {
      final j = _json(_fileWith(sampleStroke('s_p').copyWith(pressure: mapped)));
      edit(_strokeJson(j)['pressure'] as Map);
      final unknowns = <String>[];
      final g = _decode(j, unknowns: unknowns);
      expect(unknowns, isEmpty);
      return _strokeOf(g).pressure;
    }

    expect(read((pr) => pr['minSize'] = 1.5).minSize, 1.0);
    expect(read((pr) => pr['minSize'] = -0.25).minSize, 0.0);
    expect(read((pr) => pr['minFlow'] = 3).minFlow, 1.0);
    expect(read((pr) => pr['minFlow'] = -1).minFlow, 0.0);
    expect(read((pr) => pr['curve'] = 'gamma:100').curve, 'gamma:10.0');
    expect(read((pr) => pr['curve'] = 'gamma:0.001').curve, 'gamma:0.1');
    // 范围内的写法不改（不重排小数位）
    expect(read((pr) => pr['curve'] = 'gamma:0.50').curve, 'gamma:0.50');
    expect(read((pr) => pr['curve'] = 'gamma:2').gamma, 2.0);
    for (final name in ['gamma:', 'gamma:abc', 'gamma:-2', 'gamma:0', 'gamma:NaN', 'gamma:Infinity', 'smooth', 'linear2']) {
      final m = read((pr) => pr['curve'] = name);
      expect(m.curve, name);
      expect(m.gamma, 1.0, reason: name);
    }
  });

  test('④ pressure 里不认识的键与 minFlow 一起往返不丢', () {
    final j = _json(_fileWith(sampleStroke('s_p').copyWith(pressure: mapped)));
    (_strokeJson(j)['pressure'] as Map)['futurePressure'] = {'k': 1};
    final back = _decode(j);
    expect(_strokeOf(back).pressure, mapped);
    final again = jsonDecode(utf8.decode(encodeV2Bytes(back))) as Map<String, dynamic>;
    expect(again, j);
    expect((_strokeJson(again)['pressure'] as Map).keys.toList(), [
      'size', 'flow', 'curve', 'minSize', 'minFlow', 'futurePressure',
    ]);
  });

  test('⑤ minFlow 留在 extras 里的一笔（不认识它的版本读到的样子）与读成字段的一笔指纹相同', () {
    const asField = PressureMapping(size: true, flow: true, curve: 'gamma:0.5', minSize: 0.25, minFlow: 0.1);
    final known = sampleStroke('s_a').copyWith(pressure: asField);
    final inExtras = Stroke(
      id: known.id,
      mode: known.mode,
      radius: known.radius,
      hardness: known.hardness,
      flow: known.flow,
      opacity: known.opacity,
      pressure: const PressureMapping(size: true, flow: true, curve: 'gamma:0.5', minSize: 0.25),
      points: known.points,
      extras: JsonExtras(const {}, {
        'pressure': JsonExtras(const {'minFlow': 0.1}),
      }),
    );
    // 加 minFlow 之前的版本给这一笔算出的指纹
    expect(fpHex(inExtras.fp), 'aff0cf87e193bb0b');
    expect(fpHex(known.fp), 'aff0cf87e193bb0b');
    expect(jsonEncode(_strokeJson(_json(_fileWith(inExtras)))), jsonEncode(_strokeJson(_json(_fileWith(known)))));
  });
}
