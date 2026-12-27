// Codec of the pressure mapping: the minimum flow minFlow and the curve `gamma:<γ>`.
//
// - Both round trip with an equal document and identical bytes. The key minFlow comes after
//   minSize.
// - A file without minFlow reads as 0 and is written back byte-identical. A minFlow of 0 is not
//   written.
// - minSize and minFlow are clamped to [0, 1], and γ to its range. A γ that is not a positive
//   finite number and an unknown curve name are kept as they are.
// - Unknown keys in pressure survive together with minFlow.
// - A version that does not know minFlow keeps it in extras. Such a stroke has the same fingerprint
//   as one that reads it as a field, so references from snapshots work in both.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/persistence/codec_v2/codec_v2.dart';

import '../helpers/codec_v2_helpers.dart';
import '../helpers/document_samples.dart';

Map<String, dynamic> _json(SidecarV2 f) => jsonDecode(utf8.decode(encodeV2Bytes(f))) as Map<String, dynamic>;

SidecarV2 _decode(Map<String, dynamic> json, {List<String>? unknowns}) =>
    decodeV2Bytes(utf8.encode(jsonEncode(json)), unknowns: unknowns);

/// A file with one brush component and one stroke. It has no snapshots, so editing the stroke by
/// hand breaks no reference.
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

  test('minFlow and gamma round trip, and minFlow is written after minSize', () {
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

  test('a file without minFlow reads as 0 and is written back byte-identical, and a minFlow of 0 is not written', () {
    final f = _fileWith(sampleStroke('s_p'));
    final bytes = encodeV2Bytes(f);
    final j = _json(f);
    expect((_strokeJson(j)['pressure'] as Map).keys.toList(), ['size', 'flow', 'curve', 'minSize']);
    final g = decodeV2Bytes(bytes);
    expect(_strokeOf(g).pressure.minFlow, 0);
    expect(encodeV2Bytes(g), bytes);
    // The same for the whole sample file, with snapshots and retouch strokes.
    final all = encodeV2Bytes(sampleFile());
    expect(utf8.decode(all).contains('minFlow'), isFalse);
    expect(encodeV2Bytes(decodeV2Bytes(all)), all);
  });

  test('minSize and minFlow are clamped to [0, 1] and γ to its range; an unreadable γ and unknown curve names are kept', () {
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
    // Spellings within the range are not changed: decimals are not rewritten.
    expect(read((pr) => pr['curve'] = 'gamma:0.50').curve, 'gamma:0.50');
    expect(read((pr) => pr['curve'] = 'gamma:2').gamma, 2.0);
    for (final name in ['gamma:', 'gamma:abc', 'gamma:-2', 'gamma:0', 'gamma:NaN', 'gamma:Infinity', 'smooth', 'linear2']) {
      final m = read((pr) => pr['curve'] = name);
      expect(m.curve, name);
      expect(m.gamma, 1.0, reason: name);
    }
  });

  test('unknown keys in pressure survive together with minFlow', () {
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

  test('a stroke with minFlow in extras, as read by a version that does not know it, has the same fingerprint as one that reads it as a field', () {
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
    // The fingerprint this stroke had before minFlow was added.
    expect(fpHex(inExtras.fp), 'aff0cf87e193bb0b');
    expect(fpHex(known.fp), 'aff0cf87e193bb0b');
    expect(jsonEncode(_strokeJson(_json(_fileWith(inExtras)))), jsonEncode(_strokeJson(_json(_fileWith(known)))));
  });
}
