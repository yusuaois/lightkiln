import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/document/document.dart';
import '../../../../state/providers.dart';

/// Whether two local adjustments are equal except for their strokes.
bool _sameExceptStrokes(LocalAdjustment? a, LocalAdjustment? b) {
  if (identical(a, b)) return true;
  if (a == null || b == null || a.isPlaceholder || b.isPlaceholder) return a == b;
  if (a.components.length != b.components.length) return false;
  for (var i = 0; i < a.components.length; i++) {
    final x = a.components[i], y = b.components[i];
    if (identical(x, y)) continue;
    final same = x is BrushComponent && y is BrushComponent
        ? x.copyWith(strokes: const []) == y.copyWith(strokes: const [])
        : x == y;
    if (!same) return false;
  }
  return a.copyWith(components: const []) == b.copyWith(components: const []);
}

@immutable
class _ExceptStrokes {
  final LocalAdjustment? local;
  const _ExceptStrokes(this.local);

  @override
  bool operator ==(Object other) => other is _ExceptStrokes && _sameExceptStrokes(local, other.local);

  @override
  int get hashCode => local?.id.hashCode ?? 0;
}

/// The selected local adjustment for display in a panel. Does not rebuild when only strokes were
/// added or removed, so its strokes may be stale: write to the document by id with `updateLocal(id,
/// …)`.
LocalAdjustment? watchSelectedLocal(WidgetRef ref) {
  final id = ref.watch(selectedLocalIdProvider);
  return ref.watch(documentProvider.select((s) => _ExceptStrokes(id == null ? null : s.doc?.localById(id)))).local;
}

/// An item in the list: its position in `locals` of the document and its id.
typedef LocalItem = ({int index, NodeId id});

@immutable
class _Items {
  final List<LocalItem> items;
  const _Items(this.items);

  @override
  bool operator ==(Object other) => other is _Items && listEquals(items, other.items);

  @override
  int get hashCode => Object.hashAll(items);
}

/// Local adjustments of the document that satisfy [where], in order. Rebuilds only when that list
/// changes. Each row watches its own content.
List<LocalItem> watchLocalItems(WidgetRef ref, [bool Function(LocalAdjustment l)? where]) => ref
    .watch(
      documentProvider.select((s) {
        final locals = s.doc?.locals ?? const <LocalAdjustment>[];
        return _Items([
          for (var i = 0; i < locals.length; i++)
            if (where == null || where(locals[i])) (index: i, id: locals[i].id),
        ]);
      }),
    )
    .items;
