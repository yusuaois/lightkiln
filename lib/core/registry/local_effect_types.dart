import '../document/local_adjustment.dart';
import '../document/node_id.dart';
import 'json_support.dart';
import 'local_params.dart';

/// Data side of a local effect: type id, version, codec.
///
/// `DocGraphBuilder._placeLocals` places the nodes in an exhaustive switch; the shaders are in
/// `ShaderRegistry`.
abstract class LocalEffectType<E extends LocalEffect> {
  const LocalEffectType();

  String get typeId;

  /// The `v` in files. An effect with a higher version becomes [UnknownEffect] and is kept
  /// verbatim.
  int get schemaVersion;

  bool accepts(LocalEffect e) => e is E;

  /// Reads the body of the effect. `type` and `v` were already read.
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

  /// Writes only values that are not neutral, in the order of [localParamDefs], so that encoding
  /// and fingerprint do not depend on how [LocalParamValues] was made.
  @override
  void encodeBody(ParamsEffect e, Map<String, Object?> out) {
    out['params'] = withExtras({
      for (final d in localParamDefs)
        if (e.params.values.containsKey(d.key) && e.params.values[d.key] != d.neutral)
          d.key: e.params.values[d.key],
    }, e.params.extras);
  }
}

/// History restore.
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
      throw FormatException('invalid snapshot id: ${id.value}');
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
  orElse: () => throw ArgumentError('local effect type is not registered: ${e.runtimeType}'),
);
