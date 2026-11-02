import 'dart:math';

/// 文档里对象的稳定 id：`<前缀>_<base36>`。在文档内唯一、永不复用（§3.1.4）
///
/// 新建对象时是 `<前缀>_<base36 毫秒><base36 随机 4 位>`；v1 → v2 迁移时由旧数据确定性地派生
/// （同一份 v1 文件每次迁移得到同样的 id）。
/// 前缀：l = 局部调整，c = 蒙版组件，s = 笔画，r = 修饰层，h = 历史快照，a = 资产
/// （资产 id 是 `a_` + sha256 前 32 位，见 `MaskAsset`）
extension type const NodeId(String value) {
  static const local = 'l';
  static const component = 'c';
  static const stroke = 's';
  static const retouchLayer = 'r';
  static const snapshot = 'h';
  static const asset = 'a';

  static final _pattern = RegExp(r'^[a-z]_[0-9a-z]+$');
  static final _random = Random();

  /// 新建对象用的 id
  static NodeId generate(String prefix, {DateTime? now, Random? random}) {
    final ms = (now ?? DateTime.now()).millisecondsSinceEpoch;
    final r = (random ?? _random).nextInt(36 * 36 * 36 * 36);
    return NodeId('${prefix}_${ms.toRadixString(36)}${r.toRadixString(36).padLeft(4, '0')}');
  }

  /// 格式合法（读文件时校验；不合法的 id 让那一项变成占位）
  bool get isValid => _pattern.hasMatch(value);

  /// 前缀（`l` / `c` / `s` / …）；不合法时为空串
  String get prefix => isValid ? value.substring(0, 1) : '';
}
