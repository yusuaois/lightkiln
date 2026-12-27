// Default display names of local adjustments and retouch layers. An empty name gives a translation
// key and a number, by presetId or component type. Every key exists in en-US and zh-CN and has
// exactly one placeholder.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/registry.dart';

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
  test('用户起的名字原样显示', () {
    final ls = [local('a', name: '天空', preset: BrushToolPreset.dodgeId)];
    expect(localDisplayName(ls, 0), const DisplayName.literal('天空'));
    final layers = [const RetouchLayer(id: NodeId('r'), name: '去痘')];
    expect(retouchLayerDisplayName(layers, 0), const DisplayName.literal('去痘'));
  });

  test('迁移来的减淡 / 加深 / 海绵按 presetId 显示，序号按同一种默认名计数', () {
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

  test('恢复历史画面：按效果类型用快照的名字、不带序号；给不出名字（缺失、读不懂）时用工具的名字；不占画笔的序号', () {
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

  test('历史时刻的名字：标签逐个翻译；没有标签的是打开时的版本', () {
    String tr(String k) => '[$k]';
    expect(historyStateName(const [], tr), '[historyInitial]');
    expect(historyStateName(const ['exposure', 'contrast'], tr), '[exposure], [contrast]');
    HistorySnapshot snap(String label) =>
        HistorySnapshot(label: label, at: DateTime.utc(2026), fromRevision: 0);
    expect(snapshotName(snap(''), tr), '[historyInitial]');
    expect(snapshotName(snap('exposure,contrast'), tr), '[exposure], [contrast]');
  });

  test('有名字的项照样计数：改别的项的名字不改变序号', () {
    final ls = [
      local('a', name: '天空', comps: [brush]),
      local('b', comps: [brush]),
    ];
    expect(localDisplayName(ls, 1), const DisplayName.key('localBrushName', ['2']));
  });

  test('没有预设时按第一个认识的组件类型；读不懂的预设同样处理；都不认识时用通用名', () {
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

  test('修饰层：名字为空时按层序号', () {
    final layers = [
      const RetouchLayer(id: NodeId('r0')),
      const RetouchLayer(id: NodeId('r1'), name: '皮肤'),
      const RetouchLayer(id: NodeId('r2')),
    ];
    expect(
      [for (var i = 0; i < layers.length; i++) retouchLayerDisplayName(layers, i)],
      const [
        DisplayName.key(kRetouchLayerNameKey, ['1']),
        DisplayName.literal('皮肤'),
        DisplayName.key(kRetouchLayerNameKey, ['3']),
      ],
    );
  });

  test('resolve 交给调用方的翻译函数', () {
    String tr(String key, List<String> args) => '$key(${args.join(',')})';
    expect(const DisplayName.key('localPresetDodgeName', ['2']).resolve(tr), 'localPresetDodgeName(2)');
    expect(const DisplayName.literal('天空').resolve(tr), '天空');
  });

  test('所有默认名翻译键在 en-US / zh-CN 里都有，且只有一个参数位', () {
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
        expect(v, isA<String>(), reason: '$lang 缺 $k');
        expect('{}'.allMatches(v as String).length, 1, reason: '$lang 的 $k = "$v"');
      }
    }
  });
}
