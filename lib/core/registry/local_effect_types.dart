import '../document/local_adjustment.dart';
import '../document/node_id.dart';
import 'json_support.dart';
import 'local_params.dart';

/// 扩展点 ⑤（§3.5.2）：一种局部效果的数据侧（类型 id、版本、编解码）。求值节点在渲染图里按效果的种类放
/// （`DocGraphBuilder._placeLocals` 的穷尽 switch），shader 在 `ShaderRegistry`
abstract class LocalEffectType<E extends LocalEffect> {
  const LocalEffectType();

  String get typeId;

  /// 文件里的 `v`。读到比它大的版本时效果变成 [UnknownEffect]，原样保留
  int get schemaVersion;

  bool accepts(LocalEffect e) => e is E;

  /// 读效果体（`type`、`v` 已经读过）
  E decode(JsonReader r);

  void encodeBody(E e, Map<String, Object?> out);

  void encodeBodyOf(LocalEffect e, Map<String, Object?> out) =>
      encodeBody(e as E, out);
}

/// `local_apply.frag` + [LocalParamValues]
final class ParamsEffectType extends LocalEffectType<ParamsEffect> {
  const ParamsEffectType();
  @override
  String get typeId => 'params';
  @override
  int get schemaVersion => 1;

  @override
  ParamsEffect decode(JsonReader r) {
    final p = JsonReader(r.raw('params'), 'params');
    final values = <String, double>{};
    for (final d in localParamDefs) {
      if (!p.has(d.key)) continue;
      final v = p.dbl(d.key);
      if (v != d.neutral) values[d.key] = v;
    }
    return ParamsEffect(
      LocalParamValues(values, extras: p.extras()),
      extras: r.extras(),
    );
  }

  /// 稀疏、规范：按 [localParamDefs] 的顺序，只写非中性值（编码和指纹与 [LocalParamValues]
  /// 是怎么构造的无关）
  @override
  void encodeBody(ParamsEffect e, Map<String, Object?> out) {
    out['params'] = withExtras({
      for (final d in localParamDefs)
        if (e.params.values.containsKey(d.key) && e.params.values[d.key] != d.neutral)
          d.key: e.params.values[d.key],
    }, e.params.extras);
  }
}

/// H2「恢复历史画面」
final class HistoryRestoreEffectType
    extends LocalEffectType<HistoryRestoreEffect> {
  const HistoryRestoreEffectType();
  @override
  String get typeId => 'historyRestore';
  @override
  int get schemaVersion => 1;

  @override
  HistoryRestoreEffect decode(JsonReader r) {
    final id = NodeId(r.str('snapshot'));
    if (!id.isValid || id.prefix != NodeId.snapshot) {
      throw FormatException('snapshot id 无效：${id.value}');
    }
    return HistoryRestoreEffect(id, extras: r.extras());
  }

  @override
  void encodeBody(HistoryRestoreEffect e, Map<String, Object?> out) {
    out['snapshot'] = e.snapshotId.value;
  }
}

const localEffectTypes = <LocalEffectType>[
  ParamsEffectType(),
  HistoryRestoreEffectType(),
];

LocalEffectType? effectTypeById(String typeId) {
  for (final t in localEffectTypes) {
    if (t.typeId == typeId) return t;
  }
  return null;
}

LocalEffectType effectTypeOf(LocalEffect e) => localEffectTypes.firstWhere(
  (t) => t.accepts(e),
  orElse: () => throw ArgumentError('没有登记的局部效果类型：${e.runtimeType}'),
);
