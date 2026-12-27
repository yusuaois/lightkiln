import '../geometry/source_info.dart';
import 'document_geometry.dart';
import 'edit_document.dart';
import 'local_adjustment.dart';
import 'mask_component.dart';
import 'node_id.dart';
import 'retouch.dart';
import 'snapshot.dart';
import 'stroke.dart';

T _mark<T>(void Function() note, T value) {
  note();
  return value;
}

/// 文档的常用修改（纯函数，返回新文档；没变的子对象原样共享，§3.1.4「结构共享」）。
///
/// UI 和状态层只经过这些函数改局部调整 / 修饰层，不在各处手写列表拼接
extension EditDocumentEdits on EditDocument {
  /// 文档里有没有任何编辑（除了读不懂的数据）。没有编辑 = 与 [EditDocument.original] 渲染相同
  bool get hasEdits =>
      develop != EditDocument.original(source).develop ||
      geometry != EditDocument.original(source).geometry ||
      retouch.layers.isNotEmpty ||
      locals.isNotEmpty ||
      snapshots.isNotEmpty ||
      output != OutputParams.neutral;

  int indexOfLocal(NodeId id) => locals.indexWhere((l) => l.id == id);

  LocalAdjustment? localById(NodeId id) {
    final i = indexOfLocal(id);
    return i < 0 ? null : locals[i];
  }

  EditDocument addLocal(LocalAdjustment l) => copyWith(locals: [...locals, l]);

  /// 改 [id] 那一项（找不到或是占位时原样返回）
  EditDocument updateLocal(
    NodeId id,
    LocalAdjustment Function(LocalAdjustment l) f,
  ) {
    final i = indexOfLocal(id);
    if (i < 0 || locals[i].isPlaceholder) return this;
    final next = f(locals[i]);
    if (identical(next, locals[i])) return this;
    return copyWith(locals: [...locals.sublist(0, i), next, ...locals.sublist(i + 1)]);
  }

  EditDocument removeLocal(NodeId id) =>
      copyWith(locals: [for (final l in locals) if (l.id != id) l]);

  /// 把一笔修饰追加到最后一个可编辑的修饰层；没有时新建一层（名字为空，界面显示默认名）
  EditDocument appendRetouchStroke(RetouchStroke s, {NodeId? newLayerId}) {
    final layers = retouch.layers;
    for (var i = layers.length - 1; i >= 0; i--) {
      final l = layers[i];
      if (l.isPlaceholder) continue;
      final next = [...layers];
      next[i] = l.copyWith(strokes: [...l.strokes, s]);
      return copyWith(retouch: RetouchStack(layers: next, extras: retouch.extras));
    }
    final layer = RetouchLayer(
      id: newLayerId ?? NodeId.generate(NodeId.retouchLayer),
      strokes: [s],
    );
    return copyWith(
      retouch: RetouchStack(layers: [...layers, layer], extras: retouch.extras),
    );
  }

  /// 替换 id 为 [id] 的修饰笔画（例如污点修复提交后写回选定的源点）
  EditDocument replaceRetouchStroke(NodeId id, RetouchItem replacement) {
    final next = retouch.replaceStroke(id, replacement);
    return identical(next, retouch) ? this : copyWith(retouch: next);
  }

  /// 删掉满足 [test] 的修饰笔画（读不懂的笔画不动）。删空的层保留
  EditDocument removeRetouchStrokesWhere(bool Function(RetouchStroke s) test) {
    final next = retouch.removeStrokesWhere(test);
    return identical(next, retouch) ? this : copyWith(retouch: next);
  }

  /// 所有能读懂的修饰笔画（按文档顺序）
  Iterable<RetouchStroke> get retouchStrokes => retouch.readableStrokes;

  EditDocument withSnapshot(NodeId id, HistorySnapshot s) =>
      copyWith(snapshots: {...snapshots, id: s});

  /// 修饰层的内容都过一遍 [f]：当前的（[retouch]）和每个历史快照（[HistorySnapshot]）里的——快照记的是那一刻的
  /// 完整内容（§3.5.2），同一笔（同一个 id）在快照里的那一份与文档里的是同一笔。[f] 没有要改的时返回原来的对象；
  /// 哪里都没变时返回 this（读不懂的快照不动）
  EditDocument mapRetouchStacks(RetouchStack Function(RetouchStack s) f) {
    final r = f(retouch);
    Map<NodeId, Snapshot>? snaps;
    for (final e in snapshots.entries) {
      final s = e.value;
      if (s is! HistorySnapshot) continue;
      final sr = f(s.retouch);
      if (identical(sr, s.retouch)) continue;
      (snaps ??= {...snapshots})[e.key] = s.withRetouch(sr);
    }
    if (identical(r, retouch) && snaps == null) return this;
    return copyWith(retouch: r, snapshots: snaps ?? snapshots);
  }

  /// 快照 [id] 的子文档：源图、当前几何、快照的 develop 和修饰层，加上比它早的快照（它里面的历史画笔只能引用
  /// 更早的快照）；不含局部调整。快照缺失、读不懂时为 null。渲染快照（历史画笔、恢复历史画面）和在快照那一刻的
  /// 内容上搜污点修复的源点都用它
  EditDocument? snapshotDocument(NodeId id) {
    final snap = snapshots[id];
    if (snap is! HistorySnapshot) return null;
    final earlier = {
      for (final e in snapshots.entries)
        if (e.value is HistorySnapshot && (e.value as HistorySnapshot).at.isBefore(snap.at)) e.key: e.value,
    };
    return EditDocument(
      source: source,
      develop: snap.develop,
      geometry: geometry,
      retouch: snap.retouch,
      snapshots: earlier,
    );
  }

  /// 快照 [id] 连同它的局部调整的子文档（恢复历史画面渲染的就是它）：源图、这份文档的几何、快照的 develop、修饰层和
  /// 局部调整，加上比它早的快照（读不懂的不带，与 [snapshotDocument] 相同）。在被渲染的那份文档（用途派生之后的）上
  /// 取，几何跟着它。快照缺失、读不懂时为 null。
  ///
  /// 记在快照对象上：同一个快照在同一组几何、源图、快照表对象上再取，得到的是同一个对象
  EditDocument? snapshotDocumentWithLocals(NodeId id) {
    final snap = snapshots[id];
    if (snap is! HistorySnapshot) return null;
    return _SnapshotDocMemo.of(snap, this);
  }
}

/// [EditDocumentEdits.snapshotDocumentWithLocals] 的记忆：记在快照对象上，按几何、源图、快照表对象取；每个快照留最近的
/// 几组（同一个快照在历史里的各份文档、各个用途下都会用到）
final class _SnapshotDocMemo {
  static final _memo = Expando<_SnapshotDocMemo>('snapshotDocumentWithLocals');
  static const _kEach = 4;

  final _entries = <(DocumentGeometry, SourceInfo, Map<NodeId, Snapshot>, EditDocument)>[];

  static EditDocument of(HistorySnapshot snap, EditDocument doc) {
    final m = _memo[snap] ??= _SnapshotDocMemo();
    final entries = m._entries;
    for (var i = 0; i < entries.length; i++) {
      final e = entries[i];
      if (identical(e.$1, doc.geometry) && identical(e.$2, doc.source) && identical(e.$3, doc.snapshots)) {
        if (i != entries.length - 1) {
          entries
            ..removeAt(i)
            ..add(e);
        }
        return e.$4;
      }
    }
    final sub = EditDocument(
      source: doc.source,
      develop: snap.develop,
      geometry: doc.geometry,
      retouch: snap.retouch,
      locals: snap.locals,
      snapshots: {
        for (final e in doc.snapshots.entries)
          if (e.value case final HistorySnapshot h when h.at.isBefore(snap.at)) e.key: h,
      },
    );
    entries.add((doc.geometry, doc.source, doc.snapshots, sub));
    if (entries.length > _kEach) entries.removeAt(0);
    return sub;
  }
}

/// 修饰层的常用修改（[EditDocumentEdits] 里文档的那几样，和快照里的修饰层共用）。没有要改的时返回原来的对象
extension RetouchStackEdits on RetouchStack {
  /// 替换 id 为 [id] 的修饰笔画
  RetouchStack replaceStroke(NodeId id, RetouchItem replacement) {
    var changed = false;
    final next = [
      for (final l in layers)
        if (l.isPlaceholder)
          l
        else
          l.copyWith(
            strokes: <RetouchItem>[
              for (final s in l.strokes)
                if (s.id == id) _mark(() => changed = true, replacement) else s,
            ],
          ),
    ];
    if (!changed) return this;
    return RetouchStack(layers: next, extras: extras);
  }

  /// 删掉满足 [test] 的修饰笔画（读不懂的笔画不动）。删空的层保留
  RetouchStack removeStrokesWhere(bool Function(RetouchStroke s) test) {
    var changed = false;
    final next = [
      for (final l in layers)
        if (l.isPlaceholder)
          l
        else
          (() {
            final kept = <RetouchItem>[
              for (final s in l.strokes)
                if (s is! RetouchStroke || !test(s)) s,
            ];
            if (kept.length == l.strokes.length) return l;
            changed = true;
            return l.copyWith(strokes: kept);
          })(),
    ];
    if (!changed) return this;
    return RetouchStack(layers: next, extras: extras);
  }

  /// 所有能读懂的修饰笔画（按顺序，占位层跳过）
  Iterable<RetouchStroke> get readableStrokes sync* {
    for (final l in layers) {
      if (l.isPlaceholder) continue;
      for (final s in l.strokes) {
        if (s is RetouchStroke) yield s;
      }
    }
  }
}

extension LocalAdjustmentEdits on LocalAdjustment {
  int indexOfComponent(NodeId id) => components.indexWhere((c) => c.id == id);

  MaskComponent? componentById(NodeId id) {
    final i = indexOfComponent(id);
    return i < 0 ? null : components[i];
  }

  LocalAdjustment addComponent(MaskComponent c) =>
      copyWith(components: [...components, c]);

  /// 改 [id] 那个组件（找不到或读不懂时原样返回）
  LocalAdjustment updateComponent(
    NodeId id,
    MaskComponent Function(MaskComponent c) f,
  ) {
    final i = indexOfComponent(id);
    if (i < 0 || components[i] is UnknownComponent) return this;
    final next = f(components[i]);
    if (identical(next, components[i])) return this;
    return copyWith(
      components: [...components.sublist(0, i), next, ...components.sublist(i + 1)],
    );
  }

  LocalAdjustment removeComponent(NodeId id) =>
      copyWith(components: [for (final c in components) if (c.id != id) c]);

  /// 参数效果的取值（其他效果为 null）
  LocalParamValues? get paramValues => switch (effect) {
    ParamsEffect(:final params) => params,
    _ => null,
  };

  /// 改一个局部参数（只对参数效果）。等于中性值时从稀疏表里去掉
  LocalAdjustment withParam(String key, double value, {double neutral = 0}) {
    final e = effect;
    if (e is! ParamsEffect) return this;
    final values = {...e.params.values};
    if (value == neutral) {
      values.remove(key);
    } else {
      values[key] = value;
    }
    return copyWith(
      effect: ParamsEffect(
        LocalParamValues(values, extras: e.params.extras),
        extras: e.extras,
      ),
    );
  }
}

/// 画笔组件里的一笔，按 id 找。没有要改的时返回原来的对象
extension BrushComponentEdits on BrushComponent {
  Stroke? strokeById(NodeId id) {
    for (final s in strokes) {
      if (s.id == id) return s;
    }
    return null;
  }

  /// 换掉 id 为 [id] 的那一笔，别的笔画还是原来的对象
  BrushComponent replaceStroke(NodeId id, Stroke replacement) {
    final i = strokes.indexWhere((s) => s.id == id);
    if (i < 0 || identical(strokes[i], replacement)) return this;
    return copyWith(strokes: [...strokes.sublist(0, i), replacement, ...strokes.sublist(i + 1)]);
  }

  /// 去掉 id 为 [id] 的那一笔；一笔不剩时组件还在
  BrushComponent removeStroke(NodeId id) {
    final i = strokes.indexWhere((s) => s.id == id);
    if (i < 0) return this;
    return copyWith(strokes: [...strokes.sublist(0, i), ...strokes.sublist(i + 1)]);
  }
}

/// 组件头部（组合方式、开关、强度）的统一修改：各组件类型各自的 copyWith。
/// 读不懂的组件原样返回
extension MaskComponentHeader on MaskComponent {
  MaskComponent withHeader({MaskOp? op, bool? enabled, double? opacity}) =>
      switch (this) {
        final BrushComponent c => c.copyWith(op: op, enabled: enabled, opacity: opacity),
        final LinearGradientComponent c => c.copyWith(op: op, enabled: enabled, opacity: opacity),
        final RadialGradientComponent c => c.copyWith(op: op, enabled: enabled, opacity: opacity),
        final RasterComponent c => c.copyWith(op: op, enabled: enabled, opacity: opacity),
        final LuminanceRangeComponent c => c.copyWith(op: op, enabled: enabled, opacity: opacity),
        final ColorRangeComponent c => c.copyWith(op: op, enabled: enabled, opacity: opacity),
        final UnknownComponent c => c,
      };
}
