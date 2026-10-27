import 'dart:ui';

/// 源-目标转移型画笔 mark 的公共接口
///
/// 所有需要 source→target 像素转移的画笔（图章、修复画笔等）
/// 的 mark 都实现此接口，使 [BaseStampOverlayState] 和共享 Painter
/// 工具函数可以泛型操作
abstract class StampMark {
  /// 采样源位置（归一化 [0..1]，源图坐标系）
  Offset get source;

  /// 修复目标位置（归一化 [0..1]，源图坐标系）
  Offset get target;

  /// 笔刷半径（归一化，相对源图宽度）
  double get radius;

  /// 边缘硬度 0..1，1=硬边，0=柔边
  double get hardness;

  /// 创建时间戳，用于跨画笔时间排序渲染
  DateTime get createdAt;

  /// 序列化为 JSON 兼容的 Map
  Map<String, dynamic> toJson();

  /// 缺 createdAt 的 mark 用的时间：排在所有 mark 之前合成
  static final missingCreatedAt = DateTime.fromMillisecondsSinceEpoch(
    0,
    isUtc: true,
  ).toLocal();

  /// 从 JSON 解析 createdAt。缺失时用 [missingCreatedAt]，mark 照常生效；
  /// 有值但读不懂时抛 [FormatException]，由 sidecar 读取把这个 mark 变成占位项、原样保留
  static DateTime parseCreatedAt(Map<String, dynamic> json) {
    final raw = json['createdAt'];
    if (raw == null) return missingCreatedAt;
    if (raw is! String) throw FormatException('createdAt 不是字符串：$raw');
    return DateTime.parse(raw).toLocal();
  }

  /// 按名字取枚举值；不认识的名字抛 [FormatException]（较新版本加的模式等），
  /// 由 sidecar 读取把这个 mark 变成占位项、原样保留
  static T parseEnum<T extends Enum>(
    List<T> values,
    Object? raw,
    String field, {
    required T fallback,
  }) {
    if (raw == null) return fallback;
    for (final v in values) {
      if (v.name == raw) return v;
    }
    throw FormatException('未知的 $field：$raw');
  }
}
