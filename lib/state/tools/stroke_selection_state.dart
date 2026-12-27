import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/document/document.dart';
import '../../widgets/develop/sections/local/preset_brush_section.dart' show activePresetBrushProvider, presetStrokeLocal;
import '../document/document_state.dart';
import '../watermark/watermark_state.dart';
import 'brush_state.dart';
import 'color_picker_state.dart';
import 'compare_state.dart';
import 'crop_state.dart';
import 'develop_tool_state.dart';
import 'local_state.dart';

/// 画过的笔画里选中的一笔。[radius] 是选中时的半径（C 像素）：大小是相对它改的
typedef SelectedStroke = ({NodeId local, NodeId component, NodeId id, double radius});

/// 改画过的笔画：选中的是哪一笔，「选择笔画」开没开。两样各是各的，都不进历史、不存盘
@immutable
class StrokeSelection {
  final SelectedStroke? stroke;

  /// 「选择笔画」是给哪个局部调整开的，关着时为 null。开着时点一下照片是选一笔，不画
  final NodeId? picking;
  const StrokeSelection({this.stroke, this.picking});

  /// 在哪个局部调整里；两样都关着时为 null
  NodeId? get local => stroke?.local ?? picking;

  @override
  bool operator ==(Object other) => other is StrokeSelection && other.stroke == stroke && other.picking == picking;

  @override
  int get hashCode => Object.hash(stroke, picking);
}

/// [l] 里能选的笔画所在的组件：开着的画笔组件里有笔画的
Iterable<BrushComponent> pickableBrushes(LocalAdjustment l) =>
    l.components.whereType<BrushComponent>().where((c) => c.enabled && c.strokes.isNotEmpty);

/// 「上一笔」看的画笔组件：现在往 [l] 里画的一笔会落进的那一个（选中的组件是 [selectedComponent]）。它关着、
/// 还没有笔画，或者这一笔要新建组件时为 null
BrushComponent? previousStrokeTarget(LocalAdjustment l, NodeId? selectedComponent) {
  final t = LocalAdjustmentActions.brushTarget(l, selectedComponent);
  return t != null && t.enabled && t.strokes.isNotEmpty ? t : null;
}

/// 这一页上现在落笔会接着画进去的局部调整：画过的笔画只在它里面选、改。
///
/// 局部调整页是选中的那一个，手里要是画笔（手绘模式）；减淡 / 加深、海绵、恢复历史画面页上，
/// 选中的要是这支画笔自己生成的、能接着画的。别的页面、只读、裁剪、左右对比、水印预览时为 null
final strokeEditLocalProvider = Provider<NodeId?>((ref) => _strokeEditLocal(ref.watch));

/// [strokeEditLocalProvider] 的值，用 [get] 读：`ref.watch`，或者要当下的值时 `ref.read`
NodeId? _strokeEditLocal(ProviderReader get) {
  if (get(cropEditModeProvider) ||
      get(compareViewModeProvider) == CompareViewMode.split ||
      get(watermarkConfigProvider.select((c) => c.enabled))) {
    return null;
  }
  final id = get(selectedLocalIdProvider);
  final preset = get(activePresetBrushProvider);
  if (id == null) return null;
  if (preset == null) {
    final painting = get(brushSettingsProvider.select((b) => b.mode == BrushMode.paint));
    if (!painting || get(developToolProvider) != DevelopTool.local) return null;
  }
  return get(
    documentProvider.select((s) {
      final doc = s.doc;
      if (doc == null || s.readOnly) return null;
      if (preset != null) return presetStrokeLocal(doc, id, preset)?.id;
      final l = doc.localById(id);
      return l == null || l.isPlaceholder ? null : id;
    }),
  );
}

/// 改画过的笔画的状态。
///
/// 只取消选中：那一笔不在文档里了，它的组件关掉了，选中的组件换成了别的画笔组件。
/// 两样都关：[strokeEditLocalProvider] 换了（换了局部调整、它没了、只读、离开这一页、进裁剪、左右对比、水印预览、
/// 画笔换成点选、选中的组件不是画笔了），换了照片，开着「选择笔画」时一笔能选的都没有了。都是主动关：回来时不会还开着。
/// 「选择笔画」和顶栏的取色器只能开一个；在照片上取样时选中的组件不是画笔，这里本来就关着
class StrokeSelectionNotifier extends Notifier<StrokeSelection> {
  @override
  StrokeSelection build() {
    ref.listen(developToolProvider, (_, _) => close());
    ref.listen(selectedLocalIdProvider, (_, _) => _recheck());
    ref.listen(cropEditModeProvider, (_, _) => _recheck());
    ref.listen(compareViewModeProvider, (_, _) => _recheck());
    ref.listen(watermarkConfigProvider.select((c) => c.enabled), (_, _) => _recheck());
    ref.listen(brushSettingsProvider.select((b) => b.mode), (_, _) => _recheck());
    ref.listen(activePresetBrushProvider, (_, _) => _recheck());
    ref.listen(selectedComponentIdProvider, (_, next) {
      final local = state.local, c = local == null || next == null ? null : _local(local)?.componentById(next);
      if (c != null && c is! BrushComponent) return close();
      if (state.stroke case final s? when s.component != next) deselect();
    });
    ref.listen(documentProvider, (_, _) => _recheck());
    ref.listen(colorPickerModeProvider, (_, on) {
      if (on) _stopPicking();
    });
    return const StrokeSelection();
  }

  LocalAdjustment? _local(NodeId id) => ref.read(documentProvider).doc?.localById(id);

  /// 当下的 [strokeEditLocalProvider]：它自己要到下一次刷新才跟上刚变的那一样
  NodeId? get _editLocal => _strokeEditLocal(ref.read);

  /// 开着的那些还站不站得住
  void _recheck() {
    final local = state.local;
    if (local == null) return;
    final l = _editLocal == local ? _local(local) : null;
    if (l == null) return close();
    if (state.stroke case final s?) {
      final c = l.componentById(s.component);
      if (c is! BrushComponent || !c.enabled || c.strokeById(s.id) == null) deselect();
    }
    if (state.picking != null && pickableBrushes(l).isEmpty) close();
  }

  /// 选中现在能选的局部调整里 [component] 的那一笔 [stroke]；那里没有这一笔、组件关着时不选
  void select(NodeId component, NodeId stroke) {
    final local = _editLocal;
    final c = local == null ? null : _local(local)?.componentById(component);
    final s = c is BrushComponent && c.enabled ? c.strokeById(stroke) : null;
    if (local == null || s == null) return;
    // 先换选中的组件：反过来的话，刚选中的这一笔会被「选中的组件换了」取消掉
    ref.read(selectedComponentIdProvider.notifier).set(component);
    state = StrokeSelection(
      stroke: (local: local, component: component, id: stroke, radius: s.radius),
      picking: state.picking,
    );
  }

  /// 「上一笔」：[previousStrokeTarget] 的最后一笔；选中的一笔就在那个组件里时，是它前面的那一笔，到头了回到最后一笔
  void selectPrevious() {
    final local = _editLocal;
    final l = local == null ? null : _local(local);
    final target = l == null ? null : previousStrokeTarget(l, ref.read(selectedComponentIdProvider));
    if (target == null) return;
    final strokes = target.strokes, cur = state.stroke;
    final i = cur != null && cur.component == target.id ? strokes.indexWhere((s) => s.id == cur.id) : -1;
    select(target.id, strokes[i > 0 ? i - 1 : strokes.length - 1].id);
  }

  /// 开、关「选择笔画」；选中的一笔不动。没有能选的笔画时开不了。开的时候关掉顶栏的取色器
  void togglePicking() {
    if (state.picking != null) return _stopPicking();
    final local = _editLocal;
    final l = local == null ? null : _local(local);
    if (l == null || pickableBrushes(l).isEmpty) return;
    ref.read(colorPickerModeProvider.notifier).set(false);
    state = StrokeSelection(stroke: state.stroke, picking: local);
  }

  void _stopPicking() {
    if (state.picking != null) state = StrokeSelection(stroke: state.stroke);
  }

  /// 只取消选中
  void deselect() {
    if (state.stroke != null) state = StrokeSelection(picking: state.picking);
  }

  /// 两样都关
  void close() {
    if (state.local != null) state = const StrokeSelection();
  }
}

final strokeSelectionProvider = NotifierProvider<StrokeSelectionNotifier, StrokeSelection>(
  StrokeSelectionNotifier.new,
);
