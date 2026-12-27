import '../../core/document/document.dart';
import '../../core/models/local_adjustment.dart' as v1;
import '../../core/models/v1_document_interop.dart';
import 'v1_to_v2.dart';

/// Converts new v1 local adjustments, such as gradients suggested by AI, to canonical space.
///
/// Uses the migration rules of v1 sidecars with the current geometry of [doc]. The results get new
/// ids that do not clash with the document.
List<LocalAdjustment> convertV1Locals(
  EditDocument doc,
  List<v1.LocalAdjustment> locals,
) {
  if (locals.isEmpty) return const [];
  final params = doc.v1Global.toJson()
    ..['locals'] = [for (final l in locals) l.toJsonValue()];
  final model = V1ToV2.toModel(
    {'version': 1, 'params': params},
    doc.source,
    const {},
  );
  return [
    for (final l in model.document.locals)
      if (l.isPlaceholder)
        l
      else
        LocalAdjustment(
          id: NodeId.generate(NodeId.local),
          name: l.name,
          enabled: l.enabled,
          amount: l.amount,
          invert: l.invert,
          components: [for (final c in l.components) _rekey(c)],
          effect: l.effect,
          presetId: l.presetId,
          extras: l.extras,
        ),
  ];
}

/// Migrated ids derive from the content, so applying one suggestion twice would repeat them: make a
/// new id.
///
/// AI suggestions contain only gradients; other types are returned unchanged.
MaskComponent _rekey(MaskComponent c) {
  final id = NodeId.generate(NodeId.component);
  return switch (c) {
    final LinearGradientComponent g => LinearGradientComponent(
      id: id,
      op: g.op,
      enabled: g.enabled,
      opacity: g.opacity,
      start: g.start,
      end: g.end,
      extras: g.extras,
    ),
    final RadialGradientComponent g => RadialGradientComponent(
      id: id,
      op: g.op,
      enabled: g.enabled,
      opacity: g.opacity,
      center: g.center,
      rx: g.rx,
      ry: g.ry,
      rotation: g.rotation,
      feather: g.feather,
      inverted: g.inverted,
      extras: g.extras,
    ),
    _ => c,
  };
}
