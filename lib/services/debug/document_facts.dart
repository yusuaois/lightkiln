import '../../core/document/document.dart';
import '../../persistence/codec_v2/document_codec.dart';

/// What was edited in a photo, for a log line: `exposure 0.50, curves, crop, 2 local adjustments with 14 strokes`.
///
/// Settings with a text, such as the name of a LUT, are listed without it.
///
/// Never throws: a log line must not stop the export, the save or the report that it is part of.
String describeEdits(EditDocument? document) {
  if (document == null) return 'no edits';
  try {
    final encoder = DocumentEncoder.write();
    final brushes = document.locals.expand((local) => local.components).whereType<BrushComponent>();
    final edits = [
      ..._changes(encoder.develop(document.develop), encoder.develop(DevelopParams.neutral)),
      ..._changes(encoder.geometry(document.geometry), encoder.geometry(DocumentGeometry.identity)),
      if (document.locals.isNotEmpty)
        '${document.locals.length} local adjustments with ${brushes.fold(0, (sum, b) => sum + b.strokes.length)} strokes',
      if (document.retouch.layers.isNotEmpty)
        '${document.retouch.layers.fold(0, (sum, layer) => sum + layer.strokes.length)} retouch strokes',
      if (document.output.srEnabled) 'super-resolution',
    ];
    return edits.isEmpty ? 'no edits' : edits.join(', ');
  } catch (e) {
    return 'edits unknown: $e';
  }
}

/// Why a picture is not rendered, for a log line: the error, the edits, and the stack trace.
String describeFailedRender(Object error, StackTrace stack, EditDocument? document) =>
    '$error\nedits: ${describeEdits(document)}\n$stack';

Iterable<String> _changes(Map<String, Object?> now, Map<String, Object?> neutral) => [
  for (final MapEntry(:key, :value) in now.entries)
    if ('$value' != '${neutral[key]}')
      switch (value) {
        final int number => '$key $number',
        final double number => '$key ${number.toStringAsFixed(2)}',
        _ => key,
      },
];
