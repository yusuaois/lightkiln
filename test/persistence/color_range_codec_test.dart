// Codec of the color range component: round trips, unreadable data kept as a placeholder and
// written back verbatim, and what a version without this type reads.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/color/color_distance.dart';
import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/persistence/codec_v2/codec_v2.dart';

import '../helpers/codec_v2_helpers.dart';
import '../helpers/document_samples.dart';

const _id = NodeId('c_color');

SidecarV2 _file(MaskComponent c) => SidecarV2(
  document: EditDocument(source: const SourceInfo(600, 400), locals: [sampleLocal('l_color', [c])]),
);

Map<String, dynamic> _json(SidecarV2 f) => jsonDecode(utf8.decode(encodeV2Bytes(f))) as Map<String, dynamic>;

Map<String, dynamic> _component(Map<String, dynamic> j) =>
    ((j['document']['locals'] as List)[0]['components'] as List)[0] as Map<String, dynamic>;

SidecarV2 _decode(Map<String, dynamic> j, {List<String>? unknowns}) =>
    decodeV2Bytes(utf8.encode(jsonEncode(j)), unknowns: unknowns);

void main() {
  test('0、1、4 个颜色：decode(encode) 相同，再写一次逐字节相同；键的次序固定', () {
    for (final samples in <List<List<double>>>[
      [],
      [
        [0.2031, 0.4375, 0.7422],
      ],
      [
        [0, 0, 0],
        [1, 1, 1],
        [0.5, 0.25, 0.125],
        [0.9102, 0.8516, 0.5],
      ],
    ]) {
      final c = ColorRangeComponent(id: _id, op: MaskOp.subtract, opacity: 0.7, samples: samples, range: 0.25);
      final f = _file(c);
      final bytes = encodeV2Bytes(f);
      final g = decodeV2Bytes(bytes);
      expect(g.document.locals.single.components.single, c, reason: '${samples.length} 个颜色');
      expect(g.document, f.document);
      expect(g.document.fp, f.document.fp);
      expect(encodeV2Bytes(g), bytes);
      final j = _component(_json(f));
      expect(j.keys.toList(), ['id', 'type', 'v', 'op', 'enabled', 'opacity', 'samples', 'range', 'metric']);
      expect((j['type'], j['v'], j['metric']), ('colorRange', 1, 'ycc'));
      expect(j['samples'], samples);
    }
  });

  test('新建时的默认：相交、范围 0.5、ycc、没有颜色', () {
    const c = ColorRangeComponent(id: _id);
    expect((c.op, c.range, c.metric), (MaskOp.intersect, 0.5, ColorMetric.ycc));
    expect(c.samples, isEmpty);
    expect(const ColorRangeComponentType().space, ComponentSpace.outputImageDependent);
  });

  test('两种距离都读得回来；名字就是写进文件的字', () {
    for (final m in ColorMetric.values) {
      final c = ColorRangeComponent(id: _id, samples: const [[0.1, 0.2, 0.3]], metric: m);
      final j = _json(_file(c));
      expect(_component(j)['metric'], m.name);
      expect(_decode(j).document.locals.single.components.single, c);
    }
    expect([for (final m in ColorMetric.values) m.name], ['srgb', 'ycc']);
  });

  test('数原样读写：小数不取整，0–1 之外的不收、不算错', () {
    final j = _json(_file(const ColorRangeComponent(id: _id, samples: [[0.1, 0.2, 0.3]])));
    _component(j)
      ..['samples'] = [
        [0.123456789012, -0.25, 1.5],
      ]
      ..['range'] = 1.75;
    final unknowns = <String>[];
    final f = _decode(j, unknowns: unknowns);
    expect(unknowns, isEmpty);
    final c = f.document.locals.single.components.single as ColorRangeComponent;
    expect(c.samples, [
      [0.123456789012, -0.25, 1.5],
    ]);
    expect(c.range, 1.75);
    expect(jsonDecode(utf8.decode(encodeV2Bytes(f))), j);
  });

  test('读不懂的键留着，写回还在原处', () {
    final j = _json(_file(const ColorRangeComponent(id: _id, samples: [[0.1, 0.2, 0.3]])));
    _component(j)['futureColor'] = {'k': [1, 2]};
    final unknowns = <String>[];
    final f = _decode(j, unknowns: unknowns);
    expect(unknowns, isEmpty);
    expect(f.document.locals.single.components.single, isA<ColorRangeComponent>());
    expect(jsonDecode(utf8.decode(encodeV2Bytes(f))), j);
    // Unknown keys stay when another field is edited.
    final edited = f.document.updateLocal(
      const NodeId('l_color'),
      (l) => l.updateComponent(_id, (c) => (c as ColorRangeComponent).copyWith(range: 0.8)),
    );
    expect(_component(_json(SidecarV2(document: edited)))['futureColor'], {'k': [1, 2]});
  });

  group('读不了的变成占位，原样写回', () {
    final cases = <String, void Function(Map<String, dynamic> c)>{
      '没有 samples': (c) => c.remove('samples'),
      '没有 range': (c) => c.remove('range'),
      '没有 metric': (c) => c.remove('metric'),
      'samples 不是列表': (c) => c['samples'] = {'r': 0.1},
      'range 不是数': (c) => c['range'] = '0.5',
      'range 是 null': (c) => c['range'] = null,
      'metric 不是字符串': (c) => c['metric'] = 1,
      '不认识的 metric': (c) => c['metric'] = 'oklab',
      '一个颜色只有两个数': (c) => c['samples'] = [
        [0.1, 0.2],
      ],
      '一个颜色有四个数': (c) => c['samples'] = [
        [0.1, 0.2, 0.3, 0.4],
      ],
      '一个颜色不是列表': (c) => c['samples'] = [0.5],
      '颜色里有不是数的': (c) => c['samples'] = [
        [0.1, 'a', 0.3],
      ],
      '颜色里有 null': (c) => c['samples'] = [
        [0.1, null, 0.3],
      ],
      '五个颜色': (c) => c['samples'] = [
        for (var i = 0; i < 5; i++) [0.1 * i, 0.2, 0.3],
      ],
      '更新的版本': (c) => c['v'] = 2,
    };
    for (final e in cases.entries) {
      test(e.key, () {
        final j = _json(_file(const ColorRangeComponent(id: _id, samples: [[0.1, 0.2, 0.3]])));
        e.value(_component(j));
        final unknowns = <String>[];
        final f = _decode(j, unknowns: unknowns);
        final got = f.document.locals.single.components.single;
        expect(got, isA<UnknownComponent>());
        expect((got as UnknownComponent).type, 'colorRange');
        expect(got.enabled, isFalse);
        expect(unknowns, hasLength(1));
        expect(utf8.decode(encodeV2Bytes(f)), utf8.decode(SidecarV2Codec.toBytes(j)));
      });
    }

    test('不是有限的数：读的时候就不收', () {
      const type = ColorRangeComponentType();
      const h = ComponentHeader(_id, MaskOp.add, true, 1);
      Map<String, Object?> body({Object? sample = 0.2, Object? range = 0.5}) => {
        'samples': [
          [0.1, sample, 0.3],
        ],
        'range': range,
        'metric': 'ycc',
      };
      expect(type.decode(h, JsonReader(body()), _NoContext()).samples.single, [0.1, 0.2, 0.3]);
      for (final bad in [double.nan, double.infinity, double.negativeInfinity]) {
        expect(() => type.decode(h, JsonReader(body(sample: bad)), _NoContext()), throwsFormatException);
        expect(() => type.decode(h, JsonReader(body(range: bad)), _NoContext()), throwsFormatException);
      }
    });
  });

  test('不认识这种类型的版本读到的：一个不认识的组件，写回逐字节相同', () {
    // Older versions have no colorRange in their type table and take the path for unknown types.
    // Here only the type name is replaced with one that is not in the table.
    final j = _json(_file(const ColorRangeComponent(id: _id, samples: [[0.2031, 0.4375, 0.7422]], range: 0.3)));
    _component(j)['type'] = 'colorRange2';
    final unknowns = <String>[];
    final f = _decode(j, unknowns: unknowns);
    final got = f.document.locals.single.components.single as UnknownComponent;
    expect(got.type, 'colorRange2');
    expect(got.id, _id);
    expect(unknowns.single, contains('未知的组件类型'));
    expect(utf8.decode(encodeV2Bytes(f)), utf8.decode(SidecarV2Codec.toBytes(j)));
  });

  test('相等和指纹：颜色、范围、距离各改一处都不相等，指纹也变', () {
    const a = ColorRangeComponent(id: _id, samples: [[0.1, 0.2, 0.3], [0.4, 0.5, 0.6]], range: 0.4);
    // Another instance, with a list that is not the same object.
    final same = ColorRangeComponent(id: _id, samples: [for (final s in a.samples) [...s]], range: a.range);
    expect(identical(same.samples, a.samples), isFalse);
    expect(same, a);
    expect(same.hashCode, a.hashCode);
    final others = [
      a.copyWith(range: 0.41),
      a.copyWith(samples: const [[0.1, 0.2, 0.3]]),
      a.copyWith(samples: const [[0.1, 0.2, 0.3], [0.4, 0.5, 0.61]]),
      a.copyWith(samples: const [[0.4, 0.5, 0.6], [0.1, 0.2, 0.3]]),
      const ColorRangeComponent(id: _id, samples: [[0.1, 0.2, 0.3], [0.4, 0.5, 0.6]], range: 0.4, metric: ColorMetric.srgb),
    ];
    final fps = {_file(a).document.fp};
    for (final o in others) {
      expect(o, isNot(a));
      expect(fps.add(_file(o).document.fp), isTrue);
    }
  });

  test('头部的修改、换源图尺寸、默认的名字', () {
    const c = ColorRangeComponent(id: _id, samples: [[0.1, 0.2, 0.3]], range: 0.4);
    final h = c.withHeader(op: MaskOp.add, enabled: false, opacity: 0.3) as ColorRangeComponent;
    expect((h.op, h.enabled, h.opacity, h.samples, h.range), (MaskOp.add, false, 0.3, c.samples, 0.4));
    final doc = _file(c).document;
    expect(doc.retarget(const SourceInfo(1200, 800)).locals.single.components.single, c);
    LocalAdjustment plain(List<MaskComponent> components) => LocalAdjustment(
      id: const NodeId('l_plain'),
      components: components,
      effect: ParamsEffect(LocalParamValues(const {})),
    );
    expect(localDefaultNameKey(plain([c])), 'localColorRangeName');
    // With another known component before it, the first one gives the name as usual. A luminance
    // range does not count.
    expect(localDefaultNameKey(plain([const BrushComponent(id: NodeId('c_b')), c])), 'localBrushName');
    expect(
      localDefaultNameKey(
        plain([const LuminanceRangeComponent(id: NodeId('c_l'), curve: LumPresetCurve(LumPreset.midtones)), c]),
      ),
      'localColorRangeName',
    );
  });
}

final class _NoContext implements ComponentDecodeContext {
  @override
  AssetRef? asset(String id, int width, int height) => null;
  @override
  Stroke stroke(Object? json, String path) => throw UnimplementedError();
}
