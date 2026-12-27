// Default display names of local adjustments and retouch layers. An empty name gives a translation
// key and a number, by presetId or component type. Every key exists in en-US and zh-CN and has
// exactly one placeholder.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/registry.dart';

LocalAdjustment local(
  String id, {
  String name = '',
  String? preset,
  List<MaskComponent> comps = const [],
  LocalEffect? effect,
}) =>
    LocalAdjustment(
      id: NodeId(id),
      name: name,
      presetId: preset,
      components: comps,
      effect: effect ?? ParamsEffect(LocalParamValues(const {'exposure': 1.0})),
    );

const brush = BrushComponent(id: NodeId('c_b'));
const linear = LinearGradientComponent(id: NodeId('c_l'), start: Vec2(0, 0), end: Vec2(1, 1));
const lum = LuminanceRangeComponent(id: NodeId('c_r'), curve: LumPresetCurve(LumPreset.midtones));

void main() {
  test('a name given by the user is shown as it is', () {
    final ls = [local('a', name: '天空', preset: BrushToolPreset.dodgeId)];
    expect(localDisplayName(ls, 0), const DisplayName.literal('天空'));
    final layers = [const RetouchLayer(id: NodeId('r'), name: 'blemishes')];
    expect(retouchLayerDisplayName(layers, 0), const DisplayName.literal('blemishes'));
  });

  test('migrated dodge, burn and sponge items are named by presetId and numbered per default name', () {
    final ls = [
      local('d1', preset: BrushToolPreset.dodgeId, comps: [brush, lum]),
      local('b1', preset: BrushToolPreset.burnId, comps: [brush, lum]),
      local('x', comps: [brush]),
      local('d2', preset: BrushToolPreset.dodgeId, comps: [brush, lum]),
      local('s1', preset: BrushToolPreset.spongeId, comps: [brush]),
      local('h1', preset: BrushToolPreset.historyRestoreId, comps: [brush], effect: const HistoryRestoreEffect(NodeId('h_a'))),
    ];
    expect(
      [for (var i = 0; i < ls.length; i++) localDisplayName(ls, i, historyName: (id) => '<${id.value}>')],
      const [
        DisplayName.key('localPresetDodgeName', ['1']),
        DisplayName.key('localPresetBurnName', ['1']),
        DisplayName.key('localBrushName', ['1']),
        DisplayName.key('localPresetDodgeName', ['2']),
        DisplayName.key('localPresetSpongeName', ['1']),
        DisplayName.key('localHistoryRestoreName', ['<h_a>']),
      ],
    );
  });

  test('history restore: named by the effect type with the name of the snapshot and no number; the name of the tool when there is none (missing or unreadable); it does not use up a brush number', () {
    const a = HistoryRestoreEffect(NodeId('h_a')), gone = HistoryRestoreEffect(NodeId('h_gone'));
    final ls = [
      local('1', comps: [brush], effect: a),
      local('2', comps: [brush], effect: a),
      local('3', comps: [brush], effect: gone),
      local('4', name: '天空', effect: gone),
      local('5', comps: [brush]),
    ];
    String? name(NodeId id) => id.value == 'h_a' ? 'A' : null;
    expect(
      [for (var i = 0; i < ls.length; i++) localDisplayName(ls, i, historyName: name)],
      const [
        DisplayName.key('localHistoryRestoreName', ['A']),
        DisplayName.key('localHistoryRestoreName', ['A']),
        DisplayName.key('historyRestoreTitle'),
        DisplayName.literal('天空'),
        DisplayName.key('localBrushName', ['1']),
      ],
    );
  });

  test('name of a point in history: every label is translated; without labels it is the version at opening', () {
    String tr(String k) => '[$k]';
    expect(historyStateName(const [], tr), '[historyInitial]');
    expect(historyStateName(const ['exposure', 'contrast'], tr), '[exposure], [contrast]');
    HistorySnapshot snap(String label) =>
        HistorySnapshot(label: label, at: DateTime.utc(2026), fromRevision: 0);
    expect(snapshotName(snap(''), tr), '[historyInitial]');
    expect(snapshotName(snap('exposure,contrast'), tr), '[exposure], [contrast]');
  });

  test('items with a name count too, so naming one item does not renumber others', () {
    final ls = [
      local('a', name: '天空', comps: [brush]),
      local('b', comps: [brush]),
    ];
    expect(localDisplayName(ls, 1), const DisplayName.key('localBrushName', ['2']));
  });

  test('without a preset the first known component type is used, also when the preset is unreadable; the general name when none is known', () {
    expect(localDefaultNameKey(local('a', comps: [lum, linear])), 'localLinearName');
    expect(
      localDefaultNameKey(
        local(
          'b',
          comps: [const RadialGradientComponent(id: NodeId('c'), center: Vec2(1, 1), rx: 2, ry: 1)],
        ),
      ),
      'localRadialName',
    );
    expect(localDefaultNameKey(local('c', preset: 'futureTool', comps: [brush])), 'localBrushName');
    expect(localDefaultNameKey(local('d', comps: [lum])), kLocalMaskNameKey);
    expect(localDefaultNameKey(local('e')), kLocalMaskNameKey);
  });

  test('a retouch layer with an empty name is numbered by its layer', () {
    final layers = [
      const RetouchLayer(id: NodeId('r0')),
      const RetouchLayer(id: NodeId('r1'), name: 'skin'),
      const RetouchLayer(id: NodeId('r2')),
    ];
    expect(
      [for (var i = 0; i < layers.length; i++) retouchLayerDisplayName(layers, i)],
      const [
        DisplayName.key(kRetouchLayerNameKey, ['1']),
        DisplayName.literal('skin'),
        DisplayName.key(kRetouchLayerNameKey, ['3']),
      ],
    );
  });

  test('resolve calls the translation function of the caller', () {
    String tr(String key, List<String> args) => '$key(${args.join(',')})';
    expect(const DisplayName.key('localPresetDodgeName', ['2']).resolve(tr), 'localPresetDodgeName(2)');
    expect(const DisplayName.literal('天空').resolve(tr), '天空');
  });

  test('all translation keys of default names are in en-US and zh-CN, with exactly one placeholder', () {
    final keys = {
      for (final p in brushToolPresets) p.defaultNameKey,
      'localLinearName',
      'localRadialName',
      'localBrushName',
      kLocalMaskNameKey,
      kRetouchLayerNameKey,
    };
    for (final lang in ['en-US', 'zh-CN']) {
      final m = jsonDecode(File('assets/translations/$lang.json').readAsStringSync()) as Map<String, dynamic>;
      for (final k in keys) {
        final v = m[k];
        expect(v, isA<String>(), reason: '$lang lacks $k');
        expect('{}'.allMatches(v as String).length, 1, reason: '$lang, $k: "$v"');
      }
    }
  });
}
