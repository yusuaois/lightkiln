import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/document/document.dart';
import '../../../../core/geometry/geometry_chain.dart';
import '../../../../core/geometry/vec.dart';
import '../../../../core/geometry/view_transform.dart';
import '../../../../input/pen_cursor_expiry.dart';
import '../../../../input/stroke_gestures.dart';
import '../../../../input/stroke_input_sampler.dart';
import '../../../../render/graph/shader_registry.dart';
import '../../../../render/graph/v2/doc_executor.dart';
import '../../../../render/graph/v2/doc_graph.dart';
import '../../../../render/graph/v2/doc_lod.dart';
import '../../../../render/graph/v2/doc_purposes.dart';
import '../../../../services/local/segmentation_service.dart';
import '../../../../services/local/smart_region_service.dart';
import '../../../../state/providers.dart';
import '../../../../utils/single_pointer_gesture_detector.dart';
import 'mask_tint.dart';

enum _Handle {
  none,
  linearStart,
  linearEnd,
  linearBody,
  radialCenter,
  radialRight,
  radialBottom,
}

/// 局部调整的 overlay：渐变手柄、画笔、智能选区 / 主体点击（5c，文档 v2）。
///
/// 所有数据在规范空间 C（§3.1.2）：屏幕 → 显示框 → 输出 L0（[ViewTransform]）→ C
/// （`GeometryChain.toCanonical`）。手柄、椭圆按 `toOutput` / `similarityAt` 画回输出（D2：
/// 渐变在输出空间求值，屏幕上是直线 / 正椭圆）。蒙版的样子来自渲染图（`DocPurpose.maskView`），
/// 不在这里另画一套。
///
/// **涂抹中的画面不在这里画**（阶段 7b）：这里只把点攒起来、每来一个点把「到目前为止的这一笔」交给预览区的调度
/// （`ViewportRenderNotifier.liveStart` / `liveUpdate` / `liveCommit` / `liveCancel`），画面上看到的是真实的效果
/// （实时会话，逐帧与松手后的结果相同）。蒙版提示开着时它也跟着逐帧更新；关着、而这个局部调整的效果还是中性的
/// （画上去看不出来）时，涂抹期间临时显示蒙版提示，松手后收起。
///
/// [presetPlacement] 不为 null 时是减淡 / 加深 / 海绵的预设画笔（§3.1.5 ③）：一笔落在它给的地方——选中的不是
/// 同一预设生成的局部调整时新建一个
class LocalMaskOverlay extends ConsumerStatefulWidget {
  final Size imageDisplaySize;

  /// 预设画笔：现在画一笔会落在哪里（必要时新建局部调整）；没有文档时为 null。[read] 是控件的 `ref.read`，
  /// 或者 `ProviderContainer.read`（画到一半 overlay 被卸载时）
  final BrushStrokePlacement? Function(ProviderReader read)? presetPlacement;

  /// 预设画笔：哪些局部调整是这支画笔的项（只显示它们的蒙版）
  final bool Function(LocalAdjustment l)? isPresetItem;

  const LocalMaskOverlay({
    super.key = const ValueKey('localMaskOverlay'),
    required this.imageDisplaySize,
    this.presetPlacement,
    this.isPresetItem,
  });

  /// 显示哪个局部调整的蒙版（红色提示）：选中的那个；开关关掉时不显示；预设画笔只显示自己的项
  @visibleForTesting
  static NodeId? maskLocalToShow({
    required LocalAdjustment? selected,
    required bool visible,
    bool Function(LocalAdjustment l)? isPresetItem,
  }) {
    if (!visible || selected == null || selected.isPlaceholder) return null;
    if (isPresetItem != null && !isPresetItem(selected)) return null;
    return selected.id;
  }

  @override
  ConsumerState<LocalMaskOverlay> createState() => _LocalMaskOverlayState();
}

class _LocalMaskOverlayState extends ConsumerState<LocalMaskOverlay> {
  _Handle _drag = _Handle.none;
  NodeId? _dragLocal;
  NodeId? _dragComponent;
  Offset _dragStartPos = Offset.zero;
  MaskComponent? _componentAtDragStart;

  /// 正在画的一笔（阶段 7a）：从指针落下那一刻起，点由采样器攒着（C 坐标）。
  /// 还没认定是一笔（[_strokeConfirmed] 为 false：手指的路程没过拖动阈值）时也在；放弃时整个丢掉
  StrokeInputSampler? _stroke;
  bool _strokeConfirmed = false;

  /// 这一笔开始时的几何、是哪张图：提交用（控件在一笔中途被卸载时也靠它们）
  GeometryChain? _strokeChain;
  String? _strokePath;

  /// 这一笔的放法（落笔时向预览区要的：提前备好的实时会话对得上时是备它时用的那一个）、它在文档里的 id、落笔时
  /// 的画笔设置和缩放、半径（C 像素，有了第一个点才定）。落笔时就定下来：涂抹中每帧交出去的和松手时提交的是
  /// 同一笔，只是点多了
  BrushStrokePlacement? _strokePlacement;
  NodeId? _strokeId;
  BrushSettings? _strokeBrush;
  double _strokeZoom = 1.0;
  double? _strokeRadius;

  /// 这一笔期间显示哪个局部调整的实时蒙版（蒙版提示关着、效果是中性的时候也有：临时显示）
  NodeId? _strokeMask;

  /// 预览区的调度：涂抹中的画面由它出（实时会话，阶段 7b）
  late final ViewportRenderNotifier _viewport = ref.read(viewportRenderProvider.notifier);

  /// 上一次报给预览区的「画笔工具指着哪里」（放法的键、蒙版提示的那一张）：变了才再报
  Object? _armed;

  Offset? _cursorScreen;

  /// 光标是笔的事件带来的时，一阵子没有新的笔事件就收起来（笔离开感应范围没有事件；一笔还在画时不收）
  late final PenCursorExpiry _penCursor = PenCursorExpiry(() {
    if (mounted && _stroke == null && _cursorScreen != null) setState(() => _cursorScreen = null);
  });
  bool _interactionWasWand = false;
  bool _interactionWasSubject = false;

  /// 选中局部调整的蒙版（DocPurpose.maskView，输出空间、预览 LOD）
  ui.Image? _maskViz;

  /// [_maskViz] 是哪个局部调整的、它的内容键（`DocRenderResult.contentKey`：实时会话拿它核对这一张是不是
  /// 落笔前的文档的内容）
  NodeId? _maskVizLocal;
  int? _maskVizKey;

  /// 最近一次请求渲染蒙版时的文档和局部调整（渲染不了时也记下，免得反复重试）
  EditDocument? _maskReqDoc;
  NodeId? _maskReqLocal;
  bool _maskRendering = false;

  /// 蒙版显示的执行器：跨次缓存修饰层和画笔覆盖率，画一笔、撤销后只补画变了的笔画
  DocRenderExecutor? _maskExecutor;

  static const double _hitRadius = 14;

  /// 正在画一笔（告诉调度器：预加载让路、重的渲染积在 GPU 上的工作更少）
  bool _stroking = false;
  late final RenderScheduler _scheduler = ref.read(renderSchedulerProvider);

  /// 「正在拖动」的标志（拖手柄时设）：是不是这个 overlay 设成 true 的。拖动中被卸载时由
  /// dispose 复位，否则事务一直开着（见 [IsUserDraggingSliderNotifier]）
  late final IsUserDraggingSliderNotifier _dragFlag = ref.read(
    isUserDraggingSliderProvider.notifier,
  );
  bool _holdingDragFlag = false;

  void _setStroking(bool v) {
    if (_stroking == v) return;
    _stroking = v;
    v ? _scheduler.interactionBegan() : _scheduler.interactionEnded();
  }

  /// 控件卸载之后还要用的：画到一半被卸载时把这一笔提交进去（[_commitAfterUnmount]）
  late final ProviderContainer _container = ProviderScope.containerOf(context, listen: false);

  @override
  void initState() {
    super.initState();
    _scheduler; // dispose 里不能再 ref.read：先取好
    _dragFlag;
    _container;
    _viewport;
  }

  @override
  void dispose() {
    _setStroking(false);
    if (_holdingDragFlag) _dragFlag.releaseAfterUnmount();
    _commitAfterUnmount();
    _penCursor.dispose();
    _maskViz?.dispose();
    _maskViz = null;
    super.dispose();
  }

  /// 一笔画到一半（已经认定）控件被卸载——手机上一根手指画着、另一根手指切了工具：指针的抬起不会再来，这一笔
  /// 画到这里为止，提交（与拖滑块途中被卸载同一条规则，§3.5.30 规则 3：谁开始谁收尾，不丢用户画的东西）。
  /// 还没认定的一笔不算。dispose 时控件树锁着、不能改 provider：延后一拍，经 [ProviderContainer] 提交。
  /// 图已经换了（这一笔属于上一张图）就不提交
  void _commitAfterUnmount() {
    final sampler = _stroke, placement = _strokePlacement;
    _stroke = null;
    _strokePlacement = null;
    final commit = sampler != null && _strokeConfirmed && sampler.length > 0 && placement != null;
    final stroke = commit ? _strokeOf(sampler, sampler.toStrokePoints()) : null;
    final path = _strokePath, container = _container, viewport = _viewport;
    scheduleMicrotask(() {
      try {
        if (stroke != null && container.read(documentProvider).path == path) {
          final before = container.read(documentProvider).doc;
          viewport.liveCommit(stroke);
          LocalAdjustmentActions.reading(container.read).commitStroke(placement!, stroke);
          if (identical(container.read(documentProvider).doc, before)) viewport.liveCancelCommitted();
        } else if (sampler != null) {
          viewport.liveCancel();
        }
        // 画笔工具收起来了：备好的实时会话、留着的蒙版放掉（已经有另一个 overlay 接手时不动）
        viewport.liveDisarm(this);
      } catch (e) {
        // 容器已经销毁（整个应用在退出）：没有地方可以提交了
        debugPrint('[LocalMaskOverlay] stroke not committed after unmount: $e');
      }
    });
  }

  /// 画笔工具现在指着哪里（[read] 是 `ref.read`）：这一笔的放法，和涂抹中要逐帧更新的蒙版提示。没有可画的
  /// 地方（没有文档、没有选中的局部调整）时为 null。
  ///
  /// 蒙版提示（你 2026-11-25 定的三种情况）：① 开着——显示的那一个逐帧更新；② 关着、效果不是中性的——没有，
  /// 只看真实效果；③ 关着、效果是中性的（画上去逐位不变，`DocGraphBuilder.localApplies`：渲染里的同一个判断）
  /// ——涂抹期间临时显示。放法新建局部调整时（预设画笔的第一笔）没有蒙版可显示
  LiveBrushIntent? _intent(ProviderReader read) {
    final doc = read(debouncedDocumentProvider);
    if (doc == null) return null;
    final preset = widget.presetPlacement;
    final BrushStrokePlacement? p;
    if (preset != null) {
      p = preset(read);
    } else {
      final id = read(selectedLocalIdProvider);
      p = id == null
          ? null
          : LocalAdjustmentActions.reading(read).placementFor(id, refine: _refineOf(read(brushSettingsProvider)));
    }
    if (p == null) return null;
    final at = p.local;
    final local = at == null ? null : doc.localById(at);
    NodeId? mask;
    if (local != null && !local.isPlaceholder) {
      mask =
          LocalMaskOverlay.maskLocalToShow(
            selected: local,
            visible: read(maskOverlayVisibleProvider),
            isPresetItem: widget.isPresetItem,
          ) ??
          (DocGraphBuilder.localApplies(local) ? null : local.id);
    }
    return LiveBrushIntent(
      p,
      mask: mask == null
          ? null
          : LiveMaskTarget(
              mask,
              wholeImageLod(doc, DocPurpose.maskView, 1024),
              // 手里的那一张（要用的时候再取：它会被换掉、释放）
              current: () => mounted && _maskViz != null && _maskVizLocal == mask && _maskVizKey != null
                  ? (image: _maskViz!, key: _maskVizKey!)
                  : null,
            ),
    );
  }

  /// 把「画笔工具现在指着哪里」报给预览区（它趁空闲把实时会话备好）。build 里调用：变了才报，延后一拍
  /// （build 途中不能改 provider）
  void _arm(LiveBrushIntent? intent) {
    final m = intent?.mask;
    final sig = intent == null ? null : (intent.placement.key, m?.local, m?.lod, m == null ? null : _maskVizKey);
    if (sig == _armed) return;
    _armed = sig;
    scheduleMicrotask(() {
      if (mounted) _viewport.liveArm(intent, owner: this);
    });
  }

  /// 采样器里的点 → 文档里的一笔（[points]：涂抹中是采样器的视图，提交时是拷贝）。点带着事件的时间差和
  /// （手写笔的）原始压力；压力映射是 none（7f 才有选项）。大小、硬度、流量是落笔时的画笔设置
  Stroke _strokeOf(StrokeInputSampler sampler, StrokePoints points) {
    final brush = _strokeBrush!, chain = _strokeChain!;
    // 画笔大小相对输出宽度（÷ 缩放，屏幕上大小不变）→ 输出像素 → C 像素，按**第一个点**处的局部尺度。原来按
    // 整笔中点处的：那要等这一笔画完才知道，涂抹中每帧的宽度都会变（透视、镜头校正下各处的尺度不同）
    final radius = _strokeRadius ??= () {
      final rOut = brush.radius / _strokeZoom * chain.outputSize.width;
      final s = chain.similarityAt(sampler[0])?.scale ?? 1.0;
      return rOut / math.max(s, 1e-9);
    }();
    return Stroke(
      id: _strokeId!,
      mode: brush.erase ? StrokeMode.erase : StrokeMode.paint,
      radius: radius,
      hardness: brush.hardness,
      // v1 的「流量」是每笔的上限（PS 的不透明度），与迁移相同（§3.5.11）
      flow: 1.0,
      opacity: brush.flow,
      points: points,
    );
  }

  /// 到目前为止的这一笔交给预览区（采样器的视图，不拷贝；它每帧只算一次）
  void _feedLive() {
    final sampler = _stroke;
    if (sampler == null || sampler.isEmpty || _strokePlacement == null) return;
    // 显示坐标的点和落笔处笔的直径：真实结果出不来的帧里画面画这条折线（笔迹，7b 第四段）。直径 = 输出空间里的
    // 半径（画笔大小相对输出宽度 ÷ 缩放，与 [_strokeOf] 同一个）× 2 × 每个输出像素的显示宽度
    final width = 2 * _strokeBrush!.radius / _strokeZoom * widget.imageDisplaySize.width;
    _viewport.liveUpdate(_strokeOf(sampler, sampler.points), display: sampler.displayOffsets, displayWidth: width);
  }

  DocRenderExecutor _maskExecutorFor(ShaderRegistry shaders) {
    var e = _maskExecutor;
    if (e == null || !identical(e.shaders, shaders)) {
      // 用这张图的渲染缓存（与预览共用）：拖渐变手柄、改这一项的组件时只重算它自己的蒙版节点
      e = _maskExecutor = DocRenderExecutor(shaders, cache: ref.read(renderCacheProvider));
    }
    return e;
  }

  // ── 坐标 ──

  ViewTransform _view(GeometryChain chain) => ViewTransform(
    outputSize: chain.sizeOf(GeoSpace.output),
    displaySize: widget.imageDisplaySize,
  );

  /// 显示坐标 → C；落在几何定义域外（强桶形折叠区、地平线以外）时为 null
  Vec2? _toC(GeometryChain chain, Offset display) =>
      chain.toCanonical(_view(chain).displayToOutput(display));

  Offset? _toScreen(GeometryChain chain, Vec2 c) {
    final o = chain.toOutput(c);
    return o == null ? null : _view(chain).outputToDisplay(o);
  }

  /// 显示坐标 → 输出归一化（SAM / 智能选区的种子）
  Offset _toOutputNorm(GeometryChain chain, Offset display) {
    final o = _view(chain).displayToOutput(display);
    final out = chain.outputSize;
    return Offset(o.x / out.width, o.y / out.height);
  }

  /// 径向渐变在输出空间的样子：中心、两个半轴（显示像素）、角度
  ({Offset c, double rx, double ry, double theta})? _radialScreen(
    GeometryChain chain,
    RadialGradientComponent g,
  ) {
    final c = _toScreen(chain, g.center);
    final sim = chain.similarityAt(g.center);
    if (c == null || sim == null) return null;
    final v = _view(chain);
    return (
      c: c,
      rx: v.outputLengthToDisplay(sim.scale * g.rx),
      ry: v.outputLengthToDisplay(sim.scale * g.ry),
      theta: sim.mapAngle(g.rotation),
    );
  }

  bool _near(Offset a, Offset b) => (a - b).distance < _hitRadius;

  (NodeId, NodeId, _Handle)? _hitTest(
    GeometryChain chain,
    Offset pos,
    List<LocalAdjustment> locals,
    NodeId? selectedId,
  ) {
    final ordered = [
      if (selectedId != null) ...locals.where((l) => l.id == selectedId),
      ...locals.where((l) => l.id != selectedId),
    ];
    for (final local in ordered) {
      if (local.isPlaceholder) continue;
      for (final comp in local.components.reversed) {
        switch (comp) {
          case LinearGradientComponent():
            final s = _toScreen(chain, comp.start);
            final e = _toScreen(chain, comp.end);
            if (s == null || e == null) continue;
            if (_near(pos, s)) return (local.id, comp.id, _Handle.linearStart);
            if (_near(pos, e)) return (local.id, comp.id, _Handle.linearEnd);
            final dir = e - s;
            final lenSq = dir.dx * dir.dx + dir.dy * dir.dy;
            if (lenSq > 1) {
              final t = ((pos - s).dx * dir.dx + (pos - s).dy * dir.dy) / lenSq;
              if (t > 0 && t < 1 && (pos - (s + dir * t)).distance < _hitRadius) {
                return (local.id, comp.id, _Handle.linearBody);
              }
            }
          case RadialGradientComponent():
            final r = _radialScreen(chain, comp);
            if (r == null) continue;
            if (_near(pos, r.c)) return (local.id, comp.id, _Handle.radialCenter);
            final right = r.c + Offset(math.cos(r.theta), math.sin(r.theta)) * r.rx;
            final bottom = r.c + Offset(-math.sin(r.theta), math.cos(r.theta)) * r.ry;
            if (_near(pos, right)) return (local.id, comp.id, _Handle.radialRight);
            if (_near(pos, bottom)) return (local.id, comp.id, _Handle.radialBottom);
          default:
            continue;
        }
      }
    }
    return null;
  }

  // ── 交互 ──

  /// 手柄、点选（智能选区 / 主体）的一次按下从这里开始（onTapDown 和 onPanStart 都调用，位置都是落点；S8 B1：
  /// 触摸落下后马上移动时 onTapDown 不触发，onPanStart 不能依赖它）。画笔不走这里（见 [_strokeStart]）
  void _beginInteraction(
    GeometryChain chain,
    Offset pos, {
    required List<LocalAdjustment> locals,
    required NodeId? selectedId,
    required bool isWand,
    required bool isSubject,
  }) {
    _interactionWasWand = isWand;
    _interactionWasSubject = isSubject;
    _drag = _Handle.none;
    _dragLocal = null;
    if (isWand || isSubject) {
      setState(() => _cursorScreen = pos);
      return;
    }
    final hit = _hitTest(chain, pos, locals, selectedId);
    if (hit == null) return;
    _dragLocal = hit.$1;
    _dragComponent = hit.$2;
    _drag = hit.$3;
    _dragStartPos = pos;
    _componentAtDragStart = locals
        .firstWhere((l) => l.id == hit.$1)
        .componentById(hit.$2);
    if (selectedId != hit.$1) {
      ref.read(selectedLocalIdProvider.notifier).set(hit.$1);
    }
    ref.read(selectedComponentIdProvider.notifier).set(hit.$2);
  }

  void _applyDrag(GeometryChain chain, Offset pos) {
    final start = _componentAtDragStart;
    final local = _dragLocal, compId = _dragComponent;
    if (start == null || local == null || compId == null) return;
    MaskComponent? next;
    switch (start) {
      case LinearGradientComponent():
        final s0 = _toScreen(chain, start.start);
        final e0 = _toScreen(chain, start.end);
        if (s0 == null || e0 == null) return;
        final delta = pos - _dragStartPos;
        final (s1, e1) = switch (_drag) {
          _Handle.linearStart => (pos, e0),
          _Handle.linearEnd => (s0, pos),
          _ => (s0 + delta, e0 + delta),
        };
        final sc = _toC(chain, s1), ec = _toC(chain, e1);
        if (sc == null || ec == null) return;
        next = start.copyWith(start: sc, end: ec);
      case RadialGradientComponent():
        final r = _radialScreen(chain, start);
        final sim = chain.similarityAt(start.center);
        if (r == null || sim == null) return;
        final v = _view(chain);
        switch (_drag) {
          case _Handle.radialCenter:
            final c = _toC(chain, r.c + (pos - _dragStartPos));
            if (c == null) return;
            next = start.copyWith(center: c);
          case _Handle.radialRight || _Handle.radialBottom:
            final d = pos - r.c;
            final len = d.distance;
            if (len < 2) return;
            // 屏幕上的半轴长度和角度 → C：长度除以局部尺度，角度经 Q 的逆
            final lenC = v.displayToOutput(Offset(len, 0)).x / math.max(sim.scale, 1e-9);
            final axisAngle = math.atan2(d.dy, d.dx);
            if (_drag == _Handle.radialRight) {
              next = start.copyWith(rx: lenC, rotation: sim.unmapAngle(axisAngle));
            } else {
              // 下手柄在屏幕上位于长轴角 + 90°（与绘制一致）
              next = start.copyWith(
                ry: lenC,
                rotation: sim.unmapAngle(axisAngle - math.pi / 2),
              );
            }
          default:
            return;
        }
      default:
        return;
    }
    final comp = next;
    ref.read(documentProvider.notifier).edit(
      (d) => d.updateLocal(local, (l) => l.updateComponent(compId, (_) => comp)),
      labelKeys: const ['local'],
    );
  }

  void _endDrag() {
    if (_holdingDragFlag) {
      _holdingDragFlag = false;
      _dragFlag.set(false);
    }
    _drag = _Handle.none;
    _dragLocal = null;
    _componentAtDragStart = null;
  }

  // ── 画笔的一笔（StrokeInputRegion 的回调）──

  /// 指针落下：这一笔从落点开始攒点、马上交给预览区显示（手指的路程没过拖动阈值之前是「待定」，见
  /// [_strokeGiveUp]）
  void _strokeStart(GeometryChain chain, PointerDownEvent e) {
    _stroke = StrokeInputSampler(toCanonical: (d) => _toC(chain, d))..add(e);
    _strokeConfirmed = false;
    _strokeChain = chain;
    _strokePath = ref.read(documentProvider).path;
    _strokeId = NodeId.generate(NodeId.stroke);
    _strokeBrush = ref.read(brushSettingsProvider);
    _strokeZoom = ref.read(zoomScaleProvider);
    _strokeRadius = null;
    _setStroking(true);
    _cursorScreen = e.localPosition;
    _penCursor.seen(e.kind);
    // 这一笔会落在哪里现在就定；预览区按它出涂抹中的画面
    final intent = _intent(ref.read);
    _strokePlacement = intent == null ? null : _viewport.liveStart(intent);
    _strokeMask = intent?.mask?.local;
    _feedLive();
    setState(() {});
  }

  /// 每个移动事件一个点（落在几何定义域外的点由采样器丢弃，§3.5.12）
  void _strokePoint(PointerMoveEvent e) {
    final sampler = _stroke;
    if (sampler == null) return;
    _cursorScreen = e.localPosition;
    _penCursor.seen(e.kind);
    sampler.add(e);
    _feedLive();
    setState(() {});
  }

  /// 这一笔不作数（认定之前第二根手指落下：交给外层缩放；指针被系统取消）：画面回到落笔前，不提交
  void _strokeGiveUp() {
    _setStroking(false);
    final had = _stroke != null;
    _stroke = null;
    _strokePlacement = null;
    _strokeMask = null;
    _strokeConfirmed = false;
    _cursorScreen = null;
    if (had) _viewport.liveCancel();
    if (mounted) setState(() {});
  }

  EdgeRefine? _refineOf(BrushSettings brush) =>
      brush.autoMask ? EdgeRefine(tolerance: brush.tolerance, edgeStrength: brush.edgeStrength) : null;

  void _commitBrushStroke() {
    _setStroking(false);
    final sampler = _stroke, placement = _strokePlacement;
    _stroke = null;
    _strokePlacement = null;
    _strokeMask = null;
    _strokeConfirmed = false;
    _cursorScreen = null;
    setState(() {});
    if (sampler == null) return;
    if (sampler.isEmpty || placement == null) {
      // 没有可提交的（点都落在几何定义域外、没有可画的地方）
      _viewport.liveCancel();
      return;
    }
    final stroke = _strokeOf(sampler, sampler.toStrokePoints());
    // 先告诉预览区这一笔定了（它把涂抹中最后的画面按提交后的文档的键放进缓存、换进画面），再提交进文档：
    // 提交后的渲染全部命中，画面不动
    final before = ref.read(documentProvider).doc;
    _viewport.liveCommit(stroke);
    LocalAdjustmentActions(ref).commitStroke(placement, stroke);
    if (identical(ref.read(documentProvider).doc, before)) _viewport.liveCancelCommitted();
  }

  Future<void> _runWand(GeometryChain chain, Offset pos) async {
    final id = ref.read(selectedLocalIdProvider);
    if (id == null) return;
    ref.read(brushSettingsProvider.notifier).setWandBusy(true);
    try {
      await SmartRegionService.compute(ref, localId: id, seed: _toOutputNorm(chain, pos));
    } finally {
      if (mounted) ref.read(brushSettingsProvider.notifier).setWandBusy(false);
    }
  }

  Future<void> _runSubject(GeometryChain chain, Offset pos) async {
    final id = ref.read(selectedLocalIdProvider);
    if (id == null) return;
    final bs = ref.read(brushSettingsProvider);
    ref.read(brushSettingsProvider.notifier).setSamBusy(true);
    try {
      final r = await SegmentationService.compute(
        ref,
        localId: id,
        seed: _toOutputNorm(chain, pos),
        invert: bs.wandInvert,
        negative: bs.samNegative,
      );
      if (!mounted) return;
      // 只有模型真的不可用才显示「模型不可用」（以前点到折叠区也报这个，§3.5.8）
      ref
          .read(brushSettingsProvider.notifier)
          .setSamUnavailable(r == SegmentationResult.modelUnavailable);
    } finally {
      if (mounted) ref.read(brushSettingsProvider.notifier).setSamBusy(false);
    }
  }

  // ── 蒙版显示（渲染图的 maskView）──

  void _ensureMaskViz(EditDocument doc, NodeId? localId) {
    if (localId == null || doc.localById(localId) == null) {
      _maskReqDoc = null;
      _maskReqLocal = null;
      if (_maskViz != null) {
        _maskViz?.dispose();
        _maskViz = null;
        _maskVizLocal = null;
        _maskVizKey = null;
      }
      return;
    }
    if (identical(doc, _maskReqDoc) && localId == _maskReqLocal) return;
    if (_maskRendering) return;
    _maskRendering = true;
    _maskReqDoc = doc;
    _maskReqLocal = localId;
    scheduleMicrotask(() => _renderMask(doc, localId));
  }

  Future<void> _renderMask(EditDocument doc, NodeId localId) async {
    // 整图预览那一档：可见的 tile 在画的时候等它们画完（阶段 6 子步骤 h）
    final ticket = _scheduler.begin(RenderLane.preview);
    try {
      await ticket.turn();
      if (!mounted) return;
      final shaders = ref.read(shaderRegistryProvider).value;
      if (shaders == null) return;
      final image = ref.read(imageNotifierProvider).value;
      if (image == null) return;
      // 没有可显示的蒙版（占位、组件全关）：清掉上一次的提示，不留旧的形状
      if (!DocGraphBuilder.build(doc, maskLocal: localId).maskEnd.containsKey(localId)) {
        final old = _maskViz;
        if (old != null && mounted) {
          setState(() {
            _maskViz = null;
            _maskVizLocal = null;
            _maskVizKey = null;
          });
          old.dispose();
        }
        return;
      }
      final r = await _maskExecutorFor(shaders).render(
        DocRenderRequest(
          document: doc,
          purpose: DocPurpose.maskView,
          maskLocal: localId,
          source: CanonicalSource(image.uiImage, doc.source),
          outputLod: wholeImageLod(doc, DocPurpose.maskView, 1024),
          pause: ticket.pause,
        ),
      );
      if (!mounted) {
        r.dispose();
        return;
      }
      final old = _maskViz;
      setState(() {
        _maskViz = r.image;
        _maskVizLocal = localId;
        _maskVizKey = r.contentKey;
      });
      old?.dispose();
      // 这一张已经是当前文档的了：松手之后预览区替我们留着显示的那一张（实时会话晋升出来的）可以放掉
      if (identical(doc, ref.read(debouncedDocumentProvider))) _viewport.liveMaskAdopted();
    } catch (e) {
      debugPrint('[LocalMaskOverlay] mask view failed: $e');
    } finally {
      ticket.end();
      _maskRendering = false;
      // 渲染期间文档又变了：用最新的再来一次（只在与这次请求不同时）
      if (mounted) {
        final latest = ref.read(debouncedDocumentProvider);
        final selId = ref.read(selectedLocalIdProvider);
        final sel = LocalMaskOverlay.maskLocalToShow(
          selected: selId == null ? null : latest?.localById(selId),
          visible: ref.read(maskOverlayVisibleProvider),
          isPresetItem: widget.isPresetItem,
        );
        if (latest != null && (!identical(latest, _maskReqDoc) || sel != _maskReqLocal)) {
          _ensureMaskViz(latest, sel);
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final doc = ref.watch(debouncedDocumentProvider);
    final readOnly = ref.watch(documentProvider.select((s) => s.readOnly));
    if (doc == null) return const SizedBox.shrink();
    final chain = doc.chain;
    final locals = doc.locals;
    final selectedId = ref.watch(selectedLocalIdProvider);
    final selected = selectedId == null ? null : doc.localById(selectedId);
    final brush = ref.watch(brushSettingsProvider);
    final zoomScale = ref.watch(zoomScaleProvider);
    final presetMode = widget.presetPlacement != null;
    final maskVisible = ref.watch(maskOverlayVisibleProvider);
    // 这一笔落在哪个组件上跟着选中的组件走（备好的实时会话要跟着换）
    ref.watch(selectedComponentIdProvider);
    final selectedHasBrush = selected != null &&
        (selected.components.any((c) => c is BrushComponent) ||
            selected.components.isEmpty);
    final isBrush = !readOnly && (presetMode || selectedHasBrush);
    final isWand = !presetMode && isBrush && brush.mode == BrushMode.wand;
    final isSubject = !presetMode && isBrush && brush.mode == BrushMode.subject;
    final busy = brush.wandBusy || brush.samBusy;
    // 画笔：整个 overlay 是画布（一笔还在画的时候不换成别的，等它结束）
    final strokeMode = (isBrush && !isWand && !isSubject) || _stroke != null;

    final hint = LocalMaskOverlay.maskLocalToShow(
      selected: selected,
      visible: maskVisible,
      isPresetItem: widget.isPresetItem,
    );
    _ensureMaskViz(doc, hint);
    // 涂抹中的蒙版提示由预览区的实时会话出（松手之后它替我们留着，到这里重新渲染的那一张出来为止）。蒙版提示
    // 关着时只在这一笔期间显示（[_strokeMask]：效果是中性的局部调整）
    final live = ref.watch(viewportRenderProvider.select((s) => (s.liveMask, s.liveMaskLocal)));
    final liveFor = hint ?? (_stroke != null ? _strokeMask : null);
    final shownMask = live.$1 != null && live.$2 != null && live.$2 == liveFor ? live.$1 : _maskViz;
    // 画笔工具指着哪里：报给预览区备好实时会话。涂抹中不报（这一笔的放法落笔时已经定了）
    if (_stroke == null) _arm(strokeMode ? _intent(ref.read) : null);

    void begin(Offset pos) => _beginInteraction(
      chain,
      pos,
      locals: locals,
      selectedId: selectedId,
      isWand: isWand,
      isSubject: isSubject,
    );

    final radiusScreen = brush.radius / zoomScale * widget.imageDisplaySize.width;

    final paint = CustomPaint(
      size: widget.imageDisplaySize,
      painter: LocalMaskOverlayPainter(
        chain: chain,
        view: _view(chain),
        locals: locals,
        selectedId: selectedId,
        primary: Theme.of(context).colorScheme.primary,
        maskViz: shownMask,
        paintRadius: radiusScreen,
        cursor: isBrush || isWand || isSubject ? _cursorScreen : null,
        cursorStyle: isWand || isSubject
            ? LocalCursorStyle.crosshair
            : LocalCursorStyle.brushRing,
        // 主体的排除点：十字中心是红点
        negativePoint: isSubject && brush.samNegative,
        markScale: 1 / zoomScale,
      ),
    );

    Widget content = strokeMode
        // 画笔（阶段 7a）：点从落下那一刻起逐个事件攒，不等拖动阈值；归属由识别器定——手写笔落下即画，手指 / 鼠标
        // 过了阈值或点一下才认定，认定之前第二根手指落下就放弃（交给缩放），认定之后落下的手指不起作用
        ? StrokeInputRegion(
            onStart: (e) => _strokeStart(chain, e),
            onPoint: _strokePoint,
            onConfirmed: () => _strokeConfirmed = true,
            onEnd: (_, {required tap}) => _commitBrushStroke(),
            onGiveUp: _strokeGiveUp,
            child: paint,
          )
        // 手柄、点选（智能选区 / 主体）、选中：原来的手势
        : SinglePointerGestureDetector(
            behavior: HitTestBehavior.translucent,
            dragStartBehavior: DragStartBehavior.down,
            onTapDown: (d) => begin(d.localPosition),
            onPanStart: (d) {
              begin(d.localPosition);
              if (_drag != _Handle.none) {
                _holdingDragFlag = true;
                _dragFlag.set(true);
              }
            },
            onPanUpdate: (d) {
              if (_interactionWasWand || _interactionWasSubject) {
                setState(() => _cursorScreen = d.localPosition);
                return;
              }
              if (_drag == _Handle.none) return;
              _applyDrag(chain, d.localPosition);
            },
            onPanEnd: (_) {
              if (_interactionWasWand || _interactionWasSubject) return;
              _endDrag();
            },
            onPanCancel: () {
              if (_interactionWasWand || _interactionWasSubject) return;
              _endDrag();
            },
            onTapUp: (d) {
              if (_interactionWasWand) {
                _runWand(chain, d.localPosition);
                return;
              }
              if (_interactionWasSubject) {
                _runSubject(chain, d.localPosition);
                return;
              }
              if (presetMode) return;
              final hit = _hitTest(chain, d.localPosition, locals, selectedId);
              if (hit == null) {
                ref.read(selectedLocalIdProvider.notifier).set(null);
              } else if (hit.$1 != selectedId) {
                ref.read(selectedLocalIdProvider.notifier).set(hit.$1);
              }
            },
            child: paint,
          );

    if (busy) {
      content = Stack(
        children: [
          content,
          const Positioned.fill(
            child: IgnorePointer(
              child: Center(
                child: SizedBox(
                  width: 28,
                  height: 28,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            ),
          ),
        ],
      );
    }
    if (!isBrush) return content;
    return MouseRegion(
      // 鼠标和笔的悬停都到这里；笔离开时没有 onExit（见 [PenCursorExpiry]）
      onHover: (e) {
        _penCursor.seen(e.kind);
        setState(() => _cursorScreen = e.localPosition);
      },
      onExit: (_) {
        if (_stroke == null) setState(() => _cursorScreen = null);
      },
      child: content,
    );
  }
}

enum LocalCursorStyle { brushRing, crosshair }

/// 点选用的十字准星：黑边白线，臂长 [kCrosshairArm]，中心一个 [dot] 颜色的圆点。
/// [scale]：屏幕上 1 个逻辑像素在画布坐标里有多长（画在缩放之下时给 1 / 缩放，屏幕上的大小才不变）
const double kCrosshairArm = 11;

void drawPointCrosshair(Canvas canvas, Offset c, Color dot, {double scale = 1}) {
  final arm = kCrosshairArm * scale;
  final outline = Paint()
    ..color = Colors.black54
    ..strokeWidth = 2.5 * scale;
  final line = Paint()
    ..color = Colors.white
    ..strokeWidth = 1.2 * scale;
  for (final p in [outline, line]) {
    canvas.drawLine(c + Offset(-arm, 0), c + Offset(arm, 0), p);
    canvas.drawLine(c + Offset(0, -arm), c + Offset(0, arm), p);
  }
  canvas.drawCircle(c, 3 * scale, Paint()..color = dot);
}

/// 画笔的光标圈在屏幕上的半径小于这么多逻辑像素时，圈外加四条短线（[drawBrushRingTicks]）：最小的画笔在屏幕上
/// 只有一两个像素，圈被笔尖 / 手指挡住，悬停时也几乎看不见
const double kBrushRingTickBelow = 4;

/// 短线离圈的距离、长度（屏幕上的逻辑像素）
const double kBrushRingTickGap = 3, kBrushRingTickLength = 5;

/// 很小的光标圈外面的四条短线（上下左右各一条，黑边白线，与点选十字同样的线）：只标出光标在哪里。**圈本身照笔的
/// 实际大小画**（[radius]，画布坐标），短线从圈外 [kBrushRingTickGap] 开始、不碰圈，所以看得出它们不是笔的大小。
/// [scale] 与 [drawPointCrosshair] 相同
void drawBrushRingTicks(Canvas canvas, Offset c, double radius, {double scale = 1}) {
  final from = radius + kBrushRingTickGap * scale, to = from + kBrushRingTickLength * scale;
  final outline = Paint()
    ..color = Colors.black54
    ..strokeWidth = 2.5 * scale;
  final line = Paint()
    ..color = Colors.white
    ..strokeWidth = 1.2 * scale;
  for (final p in [outline, line]) {
    for (final d in const [Offset(1, 0), Offset(-1, 0), Offset(0, 1), Offset(0, -1)]) {
      canvas.drawLine(c + d * from, c + d * to, p);
    }
  }
}

/// 局部调整 overlay 的画面：蒙版提示、渐变手柄、光标（字段公开给测试看）。涂抹中的笔迹不在这里（阶段 7b：
/// 画面上是真实的效果，蒙版提示也是渲染出来的那一张）
class LocalMaskOverlayPainter extends CustomPainter {
  final GeometryChain chain;
  final ViewTransform view;
  final List<LocalAdjustment> locals;
  final NodeId? selectedId;
  final Color primary;

  /// 蒙版提示的那一张（渲染图的 maskView；涂抹中是实时会话逐帧出的）
  final ui.Image? maskViz;
  final double paintRadius;
  final Offset? cursor;

  /// 画笔：笔刷大小的圆圈；智能选区 / 主体：十字准星（点选用，v1 的样子）
  final LocalCursorStyle cursorStyle;

  /// 十字中心画成红点（主体的排除点）
  final bool negativePoint;

  /// 屏幕上 1 个逻辑像素在 overlay 本地坐标里有多长（= 1 / 缩放）。overlay 在 `InteractiveViewer` 里面：光标圈和
  /// 十字的线宽、十字的臂长、渐变手柄的圆点和连线乘上它，在屏幕上才是固定的大小。[paintRadius] 代表笔的大小，不乘。
  /// 手柄的命中半径不在这里（7d）
  final double markScale;

  LocalMaskOverlayPainter({
    required this.chain,
    required this.view,
    required this.locals,
    required this.selectedId,
    required this.primary,
    required this.maskViz,
    required this.paintRadius,
    required this.cursor,
    required this.cursorStyle,
    this.negativePoint = false,
    this.markScale = 1,
  });

  Offset? _screen(Vec2 c) {
    final o = chain.toOutput(c);
    return o == null ? null : view.outputToDisplay(o);
  }

  @override
  void paint(Canvas canvas, Size size) {
    // 选中局部调整的蒙版：红色半透明，透明度跟覆盖率连续变化（渲染图的 maskView，覆盖整个输出）。只有这一张图，
    // 着色放在这一次 draw 上，不用另开一层（原来涂抹中的笔迹要先合成进覆盖率再着色，才开的层）
    final viz = maskViz;
    if (viz != null) {
      canvas.drawImageRect(
        viz,
        Rect.fromLTWH(0, 0, viz.width.toDouble(), viz.height.toDouble()),
        Offset.zero & size,
        Paint()
          ..filterQuality = FilterQuality.low
          ..colorFilter = kMaskTintFilter,
      );
    }

    for (final l in locals) {
      if (l.isPlaceholder) continue;
      final selected = l.id == selectedId;
      final stroke = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = (selected ? 2.0 : 1.0) * markScale
        ..color = selected ? primary : Colors.white54;
      final fill = Paint()..color = selected ? primary : Colors.white38;
      final r = (selected ? 7.0 : 5.0) * markScale;
      for (final c in l.components) {
        switch (c) {
          case LinearGradientComponent():
            final s = _screen(c.start), e = _screen(c.end);
            if (s == null || e == null) continue;
            canvas.drawLine(s, e, stroke);
            canvas.drawCircle(s, r, fill);
            canvas.drawCircle(e, r, fill);
          case RadialGradientComponent():
            final ctr = _screen(c.center);
            final sim = chain.similarityAt(c.center);
            if (ctr == null || sim == null) continue;
            final rx = view.outputLengthToDisplay(sim.scale * c.rx);
            final ry = view.outputLengthToDisplay(sim.scale * c.ry);
            final th = sim.mapAngle(c.rotation);
            // 输出空间里的椭圆（显示坐标直接算点，不旋转画布）
            final cs = math.cos(th), sn = math.sin(th);
            final path = Path();
            for (var i = 0; i <= 64; i++) {
              final t = i * 2 * math.pi / 64;
              final lx = rx * math.cos(t), ly = ry * math.sin(t);
              final q = ctr + Offset(lx * cs - ly * sn, lx * sn + ly * cs);
              i == 0 ? path.moveTo(q.dx, q.dy) : path.lineTo(q.dx, q.dy);
            }
            canvas.drawPath(path..close(), stroke);
            canvas.drawCircle(ctr, r, fill);
            if (selected) {
              canvas.drawCircle(ctr + Offset(math.cos(th), math.sin(th)) * rx, r, fill);
              canvas.drawCircle(ctr + Offset(-math.sin(th), math.cos(th)) * ry, r, fill);
            }
          default:
            continue;
        }
      }
    }

    final cur = cursor;
    if (cur != null) {
      final ring = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2 * markScale
        ..color = Colors.white;
      switch (cursorStyle) {
        case LocalCursorStyle.brushRing:
          canvas.drawCircle(cur, paintRadius, ring);
          canvas.drawCircle(cur, paintRadius, ring..color = Colors.black54..strokeWidth = 0.6 * markScale);
          // 圈太小（屏幕上不到 kBrushRingTickBelow 个逻辑像素）：圈照实际大小，外面加四条短线标出位置
          if (paintRadius < kBrushRingTickBelow * markScale) {
            drawBrushRingTicks(canvas, cur, paintRadius, scale: markScale);
          }
        case LocalCursorStyle.crosshair:
          drawPointCrosshair(canvas, cur, negativePoint ? Colors.redAccent : primary, scale: markScale);
      }
    }
  }

  @override
  bool shouldRepaint(LocalMaskOverlayPainter old) => true;
}
