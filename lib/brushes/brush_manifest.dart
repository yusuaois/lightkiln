import 'shared/stamp/stamp_mark.dart';
import 'clone_stamp/clone_stamp_model.dart';
import 'healing/healing_model.dart';
import 'spot_heal/spot_heal_model.dart';
import 'dodge_burn/dodge_burn_model.dart';
import 'sponge/sponge_model.dart';
import 'history_brush/history_brush_model.dart';

/// v1 像素画笔 marks 的 JSON 解析表：读 v1 编辑文件（`SidecarService`）时按画笔 id 找解析函数。
///
/// 5c 起仿制 / 修复 / 污点修复 / 历史画笔是 `lib/retouch` 的修饰工具，减淡 / 加深 / 海绵是局部调整的
/// 预设；旧渲染器（图层工厂、shader、合成顺序）在 5c 收尾时删除（§3.5.17），这里只剩 v1 读取要的部分。
/// v1 格式是冻结的：不再增加画笔
class BrushManifest {
  final String id;

  /// 从 JSON 列表反序列化 marks
  final List<StampMark> Function(List<Map<String, dynamic>> json) marksFromJson;

  const BrushManifest({required this.id, required this.marksFromJson});
}

/// 所有 v1 画笔
final brushManifests = <BrushManifest>[
  BrushManifest(
    id: 'spot_removal',
    marksFromJson: (list) => list.map((j) => SpotMark.fromJson(j)).toList(),
  ),
  BrushManifest(
    id: 'healing',
    marksFromJson: (list) => list.map((j) => HealingMark.fromJson(j)).toList(),
  ),
  BrushManifest(
    id: 'spot_heal',
    marksFromJson: (list) => list.map((j) => SpotHealMark.fromJson(j)).toList(),
  ),
  BrushManifest(
    id: 'dodge_burn',
    marksFromJson: (list) => list.map((j) => DodgeBurnMark.fromJson(j)).toList(),
  ),
  BrushManifest(
    id: 'sponge',
    marksFromJson: (list) => list.map((j) => SpongeMark.fromJson(j)).toList(),
  ),
  BrushManifest(
    id: 'history_brush',
    marksFromJson: (list) => list.map((j) => HistoryMark.fromJson(j)).toList(),
  ),
];

/// 按 brush ID 字符串查找 [BrushManifest]
BrushManifest? manifestForId(String id) {
  for (final m in brushManifests) {
    if (m.id == id) return m;
  }
  return null;
}
