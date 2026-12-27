import 'dart:math' as math;

import 'package:flutter/foundation.dart' show immutable;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;

import '../../core/document/document.dart';
import '../../core/geometry/geometry_chain.dart';
import '../../core/geometry/vec.dart';
import '../../core/registry/registry.dart';
import '../providers.dart';

/// 当前正在编辑的局部调整；null 表示在编辑全局
class SelectedLocalIdNotifier extends Notifier<NodeId?> {
  @override
  NodeId? build() {
    // 换图：选中的局部调整属于那张图
    ref.listen(documentProvider.select((s) => s.path), (prev, next) {
      if (prev != next) state = null;
    });
    return null;
  }

  void set(NodeId? v) => state = v;
}

final selectedLocalIdProvider =
    NotifierProvider<SelectedLocalIdNotifier, NodeId?>(
      SelectedLocalIdNotifier.new,
    );

/// 选中的局部调整里正在编辑的组件（画笔落到哪个画笔组件、拖哪个渐变）；null = 自动选
class SelectedComponentIdNotifier extends Notifier<NodeId?> {
  @override
  NodeId? build() {
    ref.listen(selectedLocalIdProvider, (prev, next) {
      if (prev != next) state = null;
    });
    return null;
  }

  void set(NodeId? v) => state = v;
}

final selectedComponentIdProvider =
    NotifierProvider<SelectedComponentIdNotifier, NodeId?>(
      SelectedComponentIdNotifier.new,
    );

/// 局部调整蒙版提示（红色）的显隐：局部调整面板、减淡 / 加深 / 海绵面板的开关和快捷键（默认 O）。
/// 只管选中项的蒙版；涂抹中的笔迹示意总是显示
class MaskOverlayVisibleNotifier extends Notifier<bool> {
  @override
  bool build() => true;
  void set(bool v) => state = v;
  void toggle() => state = !state;
}

final maskOverlayVisibleProvider =
    NotifierProvider<MaskOverlayVisibleNotifier, bool>(MaskOverlayVisibleNotifier.new);

/// 当前选中的局部调整
final selectedLocalProvider = Provider<LocalAdjustment?>((ref) {
  final id = ref.watch(selectedLocalIdProvider);
  if (id == null) return null;
  return ref.watch(documentProvider.select((s) => s.doc?.localById(id)));
});

/// 读一个 provider 的当前值：控件的 `ref.read`，或者 `ProviderContainer.read`
typedef ProviderReader = T Function<T>(ProviderListenable<T> provider);

/// 一笔画笔笔画放进文档的哪里（阶段 7b）。涂抹中每帧的画面（实时会话）和松手时的提交用同一个 [apply]，所以
/// 提交前最后一帧就是提交后的文档。落笔之前就定好（选中的局部调整、选中的组件、要新建的东西的 id）。
///
/// 修饰工具的一笔（仿制、历史画笔，阶段 7c）也是它：[apply] 把这一笔包成修饰笔画追加到修饰层（取样偏移、快照、
/// 要新建的层的 id 都是落笔前定的），[local] 为 null
@immutable
class BrushStrokePlacement {
  /// 这一笔所在的局部调整（预设画笔新建一个时是新建的那一个）；修饰工具的一笔为 null
  final NodeId? local;

  /// 把这一笔放进文档。纯函数：同样的文档、同样的笔画给出内容相同的文档（要新建的组件 / 局部调整的 id 在建这个
  /// 对象时就取好了）
  final EditDocument Function(EditDocument doc, Stroke stroke) apply;

  /// 历史里这一步的名字
  final List<String> labelKeys;

  /// 提交之后选中 [local]（它是这一笔新建的）
  final bool selectsLocal;

  /// 指的是不是同一个地方：选中的局部调整、组件、边缘感知、预设和它的参数都相同时相等（新取的 id 不算）。
  /// 提前备好的实时会话按它判断落笔时还能不能用
  final Object key;

  const BrushStrokePlacement({
    required this.local,
    required this.apply,
    required this.labelKeys,
    required this.key,
    this.selectsLocal = false,
  });
}

/// 局部调整的修改。所有坐标在规范空间 C（§3.1.2）：界面上的默认位置按当前几何从输出空间换过来
class LocalAdjustmentActions {
  final ProviderReader _read;
  LocalAdjustmentActions(WidgetRef ref) : _read = ref.read;

  /// 不经过控件的 `ref`：控件已经卸载、还要把画到一半的一笔提交进去时用（`ref` 在 dispose 之后不能用），
  /// 传 `ProviderContainer.read`
  LocalAdjustmentActions.reading(ProviderReader read) : _read = read;

  DocumentNotifier get _doc => _read(documentProvider.notifier);
  EditDocument? get _current => _read(documentProvider).doc;

  LocalAdjustment _newLocal(
    List<MaskComponent> components, {
    LocalEffect? effect,
    String? presetId,
  }) => LocalAdjustment(
    id: NodeId.generate(NodeId.local),
    components: components,
    effect: effect ?? ParamsEffect(LocalParamValues(const {})),
    presetId: presetId,
  );

  NodeId? _add(LocalAdjustment l) {
    if (!_doc.canEdit) return null;
    _doc.apply((d) => d.addLocal(l), labelKeys: const ['local']);
    _read(selectedLocalIdProvider.notifier).set(l.id);
    return l.id;
  }

  /// 输出空间（L0 像素）里的点 → C；落在定义域外时退回源图里同一相对位置
  static Vec2 _toC(GeometryChain chain, double ox, double oy) {
    final out = chain.outputSize;
    final c = chain.toCanonical(Vec2(ox * out.width, oy * out.height));
    return c ?? Vec2(ox * chain.source.width, oy * chain.source.height);
  }

  /// 线性渐变：画面上从顶边中点到中心（与 v1 的默认值相同，按当前几何换到 C）
  NodeId? addLinear() {
    final d = _current;
    if (d == null) return null;
    final chain = d.chain;
    return _add(
      _newLocal([
        LinearGradientComponent(
          id: NodeId.generate(NodeId.component),
          start: _toC(chain, 0.5, 0),
          end: _toC(chain, 0.5, 0.5),
        ),
      ]),
    );
  }

  /// 径向渐变：画面中心、直径为画面短边一半的圆
  NodeId? addRadial() {
    final d = _current;
    if (d == null) return null;
    final chain = d.chain;
    final center = _toC(chain, 0.5, 0.5);
    final out = chain.outputSize;
    final rOut = 0.25 * math.min(out.width, out.height);
    final s = chain.similarityAt(center)?.scale ?? 1.0;
    final r = rOut / math.max(s, 1e-6);
    return _add(
      _newLocal([
        RadialGradientComponent(
          id: NodeId.generate(NodeId.component),
          center: center,
          rx: r,
          ry: r,
        ),
      ]),
    );
  }

  /// 只有一个颜色范围的局部调整：选中这个组件，马上开着取样（还没有颜色时它什么都不选）
  NodeId? addColorRange() {
    final c = ColorRangeComponent(id: NodeId.generate(NodeId.component), op: MaskOp.add);
    final id = _add(_newLocal([c]));
    if (id == null) return null;
    _read(selectedComponentIdProvider.notifier).set(c.id);
    _read(componentSampleProvider.notifier).toggle(id, c.id);
    return id;
  }

  /// 空的画笔局部调整
  NodeId? addBrush() => _add(
    _newLocal([BrushComponent(id: NodeId.generate(NodeId.component))]),
  );

  /// 按画笔预设新建（减淡 / 加深 / 海绵，§3.1.5 ③）：组件配方 + 局部参数。[range] 覆盖配方里
  /// 范围组件的预设曲线；[firstStroke] 直接放进画笔组件（落笔时新建：新建和这一笔是同一次编辑）
  NodeId? addFromPreset(
    BrushToolPreset preset, {
    double paramValue = 0,
    LumPreset? range,
    Stroke? firstStroke,
  }) => _add(_presetLocal(preset, paramValue: paramValue, range: range, firstStroke: firstStroke));

  /// 预设 [preset] 的一个新的局部调整（还没有放进文档；id 是新取的）。[effect] 不给时是参数效果
  LocalAdjustment _presetLocal(
    BrushToolPreset preset, {
    double paramValue = 0,
    LumPreset? range,
    Stroke? firstStroke,
    LocalEffect? effect,
  }) {
    final components = <MaskComponent>[
      for (final r in preset.recipe)
        switch (r.typeId) {
          'lumRange' => LuminanceRangeComponent(
            id: NodeId.generate(NodeId.component),
            op: r.op,
            curve: LumPresetCurve(range ?? r.lumPreset ?? LumPreset.midtones),
          ),
          _ => BrushComponent(
            id: NodeId.generate(NodeId.component),
            op: r.op,
            strokes: [?firstStroke],
          ),
        },
    ];
    final key = preset.paramKey;
    return _newLocal(
      components,
      effect: effect ??
          ParamsEffect(
            LocalParamValues({
              if (key != null && paramValue != 0) key: paramValue,
            }),
          ),
      presetId: preset.id,
    );
  }

  /// 落笔时按预设 [preset] 新建一个局部调整、这一笔放进它的画笔组件——作为一个放法（[BrushStrokePlacement]）。
  /// 新的局部调整和它的组件的 id 现在就取好：涂抹中每帧算出来的文档与提交的是同一份
  BrushStrokePlacement presetPlacement(BrushToolPreset preset, {double paramValue = 0, LumPreset? range}) =>
      _freshPlacement(
        _presetLocal(preset, paramValue: paramValue, range: range),
        key: ('preset', preset.id, paramValue, range),
      );

  /// 落笔时用源 [source] 新建一个恢复历史画面（同 [presetPlacement]）：源的快照和它引用的快照与这一笔一起写进文档
  BrushStrokePlacement historyRestorePlacement(BrushToolPreset preset, HistoryBrushSource source) => _freshPlacement(
    _presetLocal(preset, effect: HistoryRestoreEffect(source.snapshotId)),
    key: ('preset', preset.id, source),
    prepare: source.writeInto,
  );

  /// 新建 [fresh]、第一笔放进它的画笔组件。[prepare]：同一次编辑里先对文档做的事
  static BrushStrokePlacement _freshPlacement(
    LocalAdjustment fresh, {
    required Object key,
    EditDocument Function(EditDocument d)? prepare,
  }) => BrushStrokePlacement(
    local: fresh.id,
    labelKeys: const ['local'],
    selectsLocal: true,
    key: key,
    apply: (d, stroke) => (prepare?.call(d) ?? d).addLocal(
      fresh.copyWith(
        components: [
          for (final c in fresh.components)
            if (c is BrushComponent) c.copyWith(strokes: [stroke]) else c,
        ],
      ),
    ),
  );

  /// 给 [id] 追加一笔（C 坐标）。落到选中的画笔组件；没有选中时落到最后一个画笔组件，
  /// 没有画笔组件时新建一个（add）
  void addStroke(NodeId id, Stroke stroke, {EdgeRefine? refine}) =>
      commitStroke(placementFor(id, refine: refine), stroke);

  /// 往 [l] 里画的一笔落到哪个画笔组件：选中的（[selected]）那个，它不是画笔时最后一个；没有画笔组件时为 null
  static BrushComponent? brushTarget(LocalAdjustment l, NodeId? selected) {
    final sel = selected == null ? null : l.componentById(selected);
    return sel is BrushComponent ? sel : l.components.whereType<BrushComponent>().lastOrNull;
  }

  /// 自动蒙版是画笔组件的：往 [l] 里画的一笔要落的组件（[brushTarget]）里有笔画时，开关和容差就是它的，画一笔不改它。
  /// 没有笔画、没有组件时为 null：第一笔把画笔现在的设置写进去
  static BrushComponent? autoMaskTarget(LocalAdjustment l, NodeId? selected) {
    final t = brushTarget(l, selected);
    return t == null || t.strokes.isEmpty ? null : t;
  }

  /// 现在往 [id] 里画的一笔擦除有没有可擦的：它要落的画笔组件里有笔画
  bool canErase(NodeId id) {
    final local = _read(documentProvider).doc?.localById(id);
    return local != null && (brushTarget(local, _read(selectedComponentIdProvider))?.strokes.isNotEmpty ?? false);
  }

  /// 现在往 [id] 里画一笔会落在哪里（[addStroke] 的规则），作为一个放法。[refine]：画笔现在的自动蒙版设置，
  /// [autoMaskTarget] 为 null 时写进组件
  BrushStrokePlacement placementFor(NodeId id, {EdgeRefine? refine}) {
    final selected = _read(selectedComponentIdProvider);
    // 没有画笔组件时新建的那一个的 id：现在就取好（放法要是纯函数）
    final fresh = NodeId.generate(NodeId.component);
    return BrushStrokePlacement(
      local: id,
      labelKeys: const ['brush'],
      key: ('local', id, selected, refine),
      apply: (d, stroke) => d.updateLocal(id, (l) {
        final t = brushTarget(l, selected);
        if (t == null) {
          return l.addComponent(BrushComponent(id: fresh, strokes: [stroke], refine: refine));
        }
        final next = t.copyWith(strokes: [...t.strokes, stroke]);
        return l.updateComponent(t.id, (_) => t.strokes.isEmpty ? next.withRefine(refine) : next);
      }),
    );
  }

  /// 按放法 [p] 把 [stroke] 提交进文档（一步历史）；放法新建了局部调整时选中它
  void commitStroke(BrushStrokePlacement p, Stroke stroke) {
    if (p.selectsLocal && !_doc.canEdit) return;
    _doc.apply((d) => p.apply(d, stroke), labelKeys: p.labelKeys);
    if (p.selectsLocal) _read(selectedLocalIdProvider.notifier).set(p.local);
  }

  /// 改 [local] 的画笔组件 [component] 里 id 为 [stroke] 的那一笔（拖着滑块时一次拖动是一步历史）。
  /// 历史快照里的同一笔不跟着变：快照是那个时刻的文档
  void editStroke(NodeId local, NodeId component, NodeId stroke, Stroke Function(Stroke s) f) {
    _doc.edit(
      (d) => d.updateLocal(
        local,
        (l) => l.updateComponent(component, (c) {
          final s = c is BrushComponent ? c.strokeById(stroke) : null;
          return s == null ? c : (c as BrushComponent).replaceStroke(stroke, f(s));
        }),
      ),
      labelKeys: const ['localStrokeEdit'],
    );
  }

  /// 改 [local] 的画笔组件 [component] 的自动蒙版（null = 关掉），它的笔画一起变（拖着滑块时一次拖动是一步历史）
  void setAutoMask(NodeId local, NodeId component, EdgeRefine? refine) {
    _doc.edit(
      (d) => d.updateLocal(
        local,
        (l) => l.updateComponent(component, (c) => c is BrushComponent ? c.withRefine(refine) : c),
      ),
      labelKeys: const ['localBrushAutoMask'],
    );
  }

  /// 删掉那一笔（一步历史）；组件留着
  void deleteStroke(NodeId local, NodeId component, NodeId stroke) {
    _doc.apply(
      (d) => d.updateLocal(
        local,
        (l) => l.updateComponent(component, (c) => c is BrushComponent ? c.removeStroke(stroke) : c),
      ),
      labelKeys: const ['localStrokeDelete'],
    );
  }

  /// 清空 [id] 里所有画笔组件的笔画（保留组件本身和其他组件）
  void clearBrushStrokes(NodeId id) {
    _doc.apply((d) => d.updateLocal(id, (l) => l.copyWith(
      components: [
        for (final c in l.components)
          if (c is BrushComponent) c.copyWith(strokes: const []) else c,
      ],
    )), labelKeys: const ['localBrushStrokeClear']);
  }

  /// SAM / 智能选区的结果：替换 [id] 里同一来源（[RasterProvenance.producer]）的栅格组件，
  /// 没有时追加一个
  void setRaster(NodeId id, RasterComponent raster) {
    final producer = raster.provenance?.producer;
    _doc.apply((d) => d.updateLocal(id, (l) {
      final i = l.components.indexWhere(
        (c) => c is RasterComponent && c.provenance?.producer == producer,
      );
      if (i < 0) return l.addComponent(raster);
      final old = l.components[i];
      final replaced = RasterComponent(
        id: old.id,
        op: old.op,
        enabled: old.enabled,
        opacity: old.opacity,
        asset: raster.asset,
        frame: raster.frame,
        provenance: raster.provenance,
      );
      return l.updateComponent(old.id, (_) => replaced);
    }), labelKeys: const ['local']);
  }

  /// 去掉 [id] 里所有栅格组件（SAM / 智能选区），其余不动
  void clearRasters(NodeId id) {
    _doc.apply((d) => d.updateLocal(id, (l) => l.copyWith(
      components: [for (final c in l.components) if (c is! RasterComponent) c],
    )), labelKeys: const ['localBrushIntellgentAreaClear']);
  }

  /// 改 [id] 那一项（滑块类：拖动中预览、松手提交）
  void updateLocal(NodeId id, LocalAdjustment Function(LocalAdjustment l) f) {
    _doc.edit((d) => d.updateLocal(id, f), labelKeys: const ['local']);
  }

  /// 恢复历史画面 [id] 换成快照 [snapshotId]（一步历史）。换成的是还没有进文档的源时，它的快照和引用的一起写进去
  void setHistorySnapshot(NodeId id, NodeId snapshotId) {
    final effect = _current?.localById(id)?.effect;
    if (effect is! HistoryRestoreEffect || effect.snapshotId == snapshotId) return;
    final source = _read(historyPanelProvider).brushSource;
    _doc.apply(
      (d) => (source?.snapshotId == snapshotId ? source!.writeInto(d) : d).updateLocal(
        id,
        (l) => l.copyWith(effect: HistoryRestoreEffect(snapshotId, extras: effect.extras)),
      ),
      labelKeys: const ['historyRestoreTitle'],
    );
  }

  void deleteLocal(NodeId id) {
    _doc.apply((d) => d.removeLocal(id), labelKeys: const ['local']);
    if (_read(selectedLocalIdProvider) == id) {
      _read(selectedLocalIdProvider.notifier).set(null);
    }
  }

  /// 取消选中（返回到全局调整面板）
  void deselect() {
    _read(selectedLocalIdProvider.notifier).set(null);
  }
}
