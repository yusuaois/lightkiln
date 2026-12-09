import 'package:flutter/foundation.dart';

import 'develop_params.dart';
import 'local_adjustment.dart';
import 'raw_json.dart';
import 'retouch.dart';

/// `doc.snapshots` 里的一项：H1（修饰层里的历史工具）和 H2（局部效果「恢复历史画面」）共用
sealed class Snapshot {
  const Snapshot();
}

/// 一个历史时刻的完整内容（§3.5.2）：develop（含降噪）+ 修饰层 + 局部调整。
/// **不含几何**：渲染时总是套用当前几何。H1 只用其中的降噪和 [retouch]，H2 全部都用。
///
/// 持久化时存完整内容、不存差异；体积靠「笔画按 id + fp 引用去重」控制（codec_v2）
@immutable
final class HistorySnapshot extends Snapshot {
  final String label;

  /// 创建时间（UTC）。H2 局部调整只能引用比所在快照更早的快照（无环）
  final DateTime at;

  /// 从哪个文档版本（`EditDocument.revision`）生成
  final int fromRevision;
  final DevelopParams develop;
  final RetouchStack retouch;
  final List<LocalAdjustment> locals;
  JsonExtras get extras => _extras ?? JsonExtras.empty;
  final JsonExtras? _extras;

  const HistorySnapshot({
    required this.label,
    required this.at,
    required this.fromRevision,
    this.develop = DevelopParams.neutral,
    this.retouch = RetouchStack.empty,
    this.locals = const [],
    JsonExtras? extras,
  }) : _extras = extras;

  /// 同一个快照，修饰层换成 [retouch]（污点修复的源点写回：同一笔到处一个结果）
  HistorySnapshot withRetouch(RetouchStack retouch) => HistorySnapshot(
    label: label,
    at: at,
    fromRevision: fromRevision,
    develop: develop,
    retouch: retouch,
    locals: locals,
    extras: _extras,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is HistorySnapshot &&
          label == other.label &&
          at == other.at &&
          fromRevision == other.fromRevision &&
          develop == other.develop &&
          retouch == other.retouch &&
          extras == other.extras &&
          listEquals(locals, other.locals));

  @override
  int get hashCode => Object.hash(
    label,
    at,
    fromRevision,
    develop,
    retouch,
    extras,
    Object.hashAll(locals),
  );
}

/// 读不懂的快照（结构不对、笔画引用解析不了……）：原样保留；引用它的 H1 笔画和
/// H2 局部调整渲染时禁用
@immutable
final class UnknownSnapshot extends Snapshot {
  final RawJson raw;
  const UnknownSnapshot(this.raw);

  @override
  bool operator ==(Object other) =>
      identical(this, other) || (other is UnknownSnapshot && raw == other.raw);

  @override
  int get hashCode => raw.hashCode;
}
