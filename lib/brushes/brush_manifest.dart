import 'package:flutter/material.dart';
import 'dart:ui' as ui;

import '../core/models/adjustment_params.dart';
import '../render/brush/brush_layer_provider.dart';

import 'clone_stamp/clone_stamp_layer.dart';
import 'healing/healing_layer.dart';
import 'spot_heal/spot_heal_layer.dart';
import 'dodge_burn/dodge_burn_layer.dart';
import 'sponge/sponge_layer.dart';
import 'history_brush/history_brush_layer.dart';
import 'shared/stamp/stamp_mark.dart';
import 'clone_stamp/clone_stamp_model.dart';
import 'healing/healing_model.dart';
import 'spot_heal/spot_heal_model.dart';
import 'dodge_burn/dodge_burn_model.dart';
import 'sponge/sponge_model.dart';
import 'history_brush/history_brush_model.dart';

/// v1 像素画笔的描述（**旧管线专用**）。
///
/// 5c 起 app 走新管线：仿制 / 修复 / 污点修复 / 历史画笔是 `lib/retouch` 的修饰工具，减淡 / 加深 /
/// 海绵是局部调整的预设，这里只剩旧渲染器（`render/graph/`）和 v1 sidecar 读写（`SidecarService`，
/// 测试用）要的部分：图层工厂、marks 的哈希和 JSON 解析。旧管线手测通过后整体删除
class BrushManifest {
  final String id;
  final String titleKey;
  final IconData icon;
  final String shaderAsset;
  final bool Function(AdjustmentParams) hasMarks;
  final BrushLayerProvider Function(ui.FragmentProgram program) layerFactory;
  final int Function(AdjustmentParams params) hashMarks;

  /// 从 JSON 列表反序列化 marks（用于 AdjustmentParams.fromJson）
  final List<StampMark> Function(List<Map<String, dynamic>> json)?
  marksFromJson;

  const BrushManifest({
    required this.id,
    required this.titleKey,
    required this.icon,
    required this.shaderAsset,
    required this.hasMarks,
    required this.layerFactory,
    required this.hashMarks,
    this.marksFromJson,
  });
}

/// 所有 v1 画笔（注册顺序决定旧管线的合成层级：首个 = 底层）
final brushManifests = <BrushManifest>[
  BrushManifest(
    id: 'spot_removal',
    titleKey: 'spotRemoveTitle',
    icon: Icons.healing,
    shaderAsset: 'assets/shaders/brushes/spot_remove.frag',
    hasMarks: (p) => _marks(p, 'spot_removal').isNotEmpty,
    layerFactory: (p) => SpotRemovalLayerProvider(program: p),
    hashMarks: (p) => _hash(p, 'spot_removal'),
    marksFromJson: (list) => list.map((j) => SpotMark.fromJson(j)).toList(),
  ),
  BrushManifest(
    id: 'healing',
    titleKey: 'healingTitle',
    icon: Icons.auto_fix_high,
    shaderAsset: 'assets/shaders/brushes/healing.frag',
    hasMarks: (p) => _marks(p, 'healing').isNotEmpty,
    layerFactory: (p) => HealingLayerProvider(program: p),
    hashMarks: (p) => _hash(p, 'healing'),
    marksFromJson: (list) => list.map((j) => HealingMark.fromJson(j)).toList(),
  ),
  BrushManifest(
    id: 'spot_heal',
    titleKey: 'spotHealTitle',
    icon: Icons.auto_fix_normal,
    shaderAsset: 'assets/shaders/brushes/spot_heal.frag',
    hasMarks: (p) => _marks(p, 'spot_heal').isNotEmpty,
    layerFactory: (p) => SpotHealLayerProvider(program: p),
    hashMarks: (p) => _hash(p, 'spot_heal'),
    marksFromJson: (list) => list.map((j) => SpotHealMark.fromJson(j)).toList(),
  ),
  BrushManifest(
    id: 'dodge_burn',
    titleKey: 'dodgeBurnTitle',
    icon: Icons.tonality,
    shaderAsset: 'assets/shaders/brushes/dodge_burn.frag',
    hasMarks: (p) => _marks(p, 'dodge_burn').isNotEmpty,
    layerFactory: (p) => DodgeBurnLayerProvider(program: p),
    hashMarks: (p) => _hash(p, 'dodge_burn'),
    marksFromJson: (list) =>
        list.map((j) => DodgeBurnMark.fromJson(j)).toList(),
  ),
  BrushManifest(
    id: 'sponge',
    titleKey: 'spongeTitle',
    icon: Icons.water_drop,
    shaderAsset: 'assets/shaders/brushes/sponge.frag',
    hasMarks: (p) => _marks(p, 'sponge').isNotEmpty,
    layerFactory: (p) => SpongeLayerProvider(program: p),
    hashMarks: (p) => _hash(p, 'sponge'),
    marksFromJson: (list) => list.map((j) => SpongeMark.fromJson(j)).toList(),
  ),
  BrushManifest(
    id: 'history_brush',
    titleKey: 'historyBrushTitle',
    icon: Icons.history,
    shaderAsset: 'assets/shaders/brushes/history_brush.frag',
    hasMarks: (p) => _marks(p, 'history_brush').isNotEmpty,
    layerFactory: (p) => HistoryBrushLayerProvider(program: p),
    hashMarks: (p) => _hash(p, 'history_brush'),
    marksFromJson: (list) => list.map((j) => HistoryMark.fromJson(j)).toList(),
  ),
];

List<StampMark> _marks(AdjustmentParams p, String id) =>
    p.brushMarks[id] ?? const [];

int _hash(AdjustmentParams p, String id) =>
    Object.hashAll(_marks(p, id).map((m) => m.hashCode));

/// 按 brush ID 字符串查找 [BrushManifest]
BrushManifest? manifestForId(String id) {
  for (final m in brushManifests) {
    if (m.id == id) return m;
  }
  return null;
}
