import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/document/document.dart';
import '../../retouch/retouch_tool_state.dart';

import '../providers.dart';

/// Leaves the active state of the previous tool when switching (selected local adjustment, brush
/// mode).
void exitToolOnChange(
  WidgetRef ref, {
  required DevelopTool? prev,
  required DevelopTool next,
}) {
  if (prev == null || prev == next) return;
  if (prev == DevelopTool.local) exitLocalTool(ref);
  // Retouch tools: turn off sampling, but keep the source.
  if (RetouchToolKind.ofTool(prev) != null && ref.read(retouchToolProvider).sampling) {
    ref.read(retouchToolProvider.notifier).toggleSampling();
  }
}

/// Leaves local adjustments: clears the selection and returns to painting.
void exitLocalTool(WidgetRef ref) {
  ref.read(selectedLocalIdProvider.notifier).set(null);
  final mode = ref.read(brushSettingsProvider).mode;
  if (mode != BrushMode.paint) {
    ref.read(brushSettingsProvider.notifier).setMode(BrushMode.paint);
  }
}

/// Leaves the current tool when switching photos.
void exitCurrentTool(WidgetRef ref) {
  if (ref.read(developToolProvider) == DevelopTool.local) exitLocalTool(ref);
}

/// "Reset": removes all edits (global, geometry, local adjustments, retouching), undoable. Unknown
/// data that is kept verbatim stays.
void resetDocument(WidgetRef ref) {
  ref.read(documentProvider.notifier).apply(
    (d) => EditDocument(source: d.source, extras: d.extras),
    labelKeys: const ['reset'],
  );
}
