import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/document/document.dart';
import '../../../../state/providers.dart';

/// 两个局部调整除了笔画以外是不是一样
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

/// 面板显示的选中项：只多了、少了笔画时不重建。所以它里面的笔画可能是旧的，只拿来显示；写回文档一律按 id 改当下的那一项
/// （`updateLocal(id, …)`）
LocalAdjustment? watchSelectedLocal(WidgetRef ref) {
  final id = ref.watch(selectedLocalIdProvider);
  return ref.watch(documentProvider.select((s) => _ExceptStrokes(id == null ? null : s.doc?.localById(id)))).local;
}

/// 列表里的一项：在文档的 `locals` 里排第几、id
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

/// 文档里满足 [where] 的局部调整，按次序：只在增删、换次序、满足的变了时重建，每一项的内容由它的行自己看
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
