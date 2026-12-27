import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/document/document.dart';
import '../../../../core/geometry/geometry_chain.dart';
import '../../../../core/geometry/vec.dart';
import '../../../../core/geometry/view_transform.dart';
import '../../../../input/pen_cursor_expiry.dart';
import '../../../../input/stroke_gestures.dart';
import '../../../../input/stroke_input_sampler.dart';
import '../../../../input/stroke_smoother.dart';
import '../../../../render/graph/v2/doc_graph.dart';
import '../../../../render/tiles/stroke_hit.dart';
import '../../../../services/local/segmentation_service.dart';
import '../../../../services/local/smart_region_service.dart';
import '../../../../state/providers.dart';
import '../../../../utils/single_pointer_gesture_detector.dart';
import '../../../preview/brush_cursor.dart';
import '../../../preview/brush_resize_region.dart';
import 'stroke_outline.dart';

enum _Handle {
  none,
  linearStart,
  linearEnd,
  linearBody,
  radialCenter,
  radialRight,
  radialBottom,
}

/// 一次按下做什么：画一笔，取样，选一笔画过的。落下时定，抬起之前不变
enum _Press { stroke, sample, pick }

/// 局部调整的 overlay：渐变手柄、画笔、智能选区 / 主体点击（5c，文档 v2）。
///
/// 所有数据在规范空间 C（§3.1.2）：屏幕 → 显示框 → 输出 L0（[ViewTransform]）→ C
/// （`GeometryChain.toCanonical`）。手柄、椭圆按 `toOutput` / `similarityAt` 画回输出（D2：
/// 渐变在输出空间求值，屏幕上是直线 / 正椭圆）。
///
/// **蒙版提示不在这里画**（7d）：这里只把「显示哪个局部调整的」报给预览区（`ViewportRenderNotifier.showMask`），图由
/// 视口按可见的 tile 渲染（与效果同一批、同一套键），画在预览的 `MaskHintLayer` 里。这里只画手柄和光标。
///
/// **涂抹中的画面不在这里画**（阶段 7b）：这里只把点攒起来、每来一个点把「到目前为止的这一笔」交给预览区的调度
/// （`ViewportRenderNotifier.liveStart` / `liveUpdate` / `liveCommit` / `liveCancel`），画面上看到的是真实的效果
/// （实时会话，逐帧与松手后的结果相同）。蒙版提示开着时它也跟着逐帧更新；关着、而这个局部调整的效果还是中性的
/// （画上去看不出来）时，涂抹期间临时显示蒙版提示，松手后收起。
///
/// [presetPlacement] 不为 null 时是预设画笔（减淡 / 加深、海绵、恢复历史画面）：一笔落在它给的地方——选中的不是
/// 同一预设生成的局部调整时新建一个；它给不出地方时（恢复历史画面没有源）落笔不收
class LocalMaskOverlay extends ConsumerStatefulWidget {
  final Size imageDisplaySize;

  /// 预设画笔：现在画一笔会落在哪里（必要时新建局部调整）；没有文档、没有可用的历史源时为 null。[read] 是控件的 `ref.read`，
  /// 或者 `ProviderContainer.read`（画到一半 overlay 被卸载时）
  final BrushStrokePlacement? Function(ProviderReader read)? presetPlacement;

  /// 预设画笔：哪些局部调整是这支画笔的项（只显示它们的蒙版）
  final bool Function(LocalAdjustment l)? isPresetItem;

  /// 渐变手柄的命中半径（屏幕上的逻辑像素，不随缩放变，7d）：手指 [kHandleHitTouch]，鼠标 / 笔 [kHandleHitPointer]。
  /// 原来是 overlay 本地坐标的 14，放大 8 倍时在屏幕上是 112 px
  static const double kHandleHitTouch = 22, kHandleHitPointer = 10;

  /// 点在画过的一笔旁边，离它多近算点中（屏幕上的逻辑像素）：手指、鼠标 / 笔
  static const double kStrokeHitTouch = 12, kStrokeHitPointer = 4;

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

class _LocalMaskOverlayState extends ConsumerState<LocalMaskOverlay> implements ActiveBrush {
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

  /// 这一笔的压力映射：笔落下的一笔是落笔时的压感选项，手指、鼠标的是 none
  PressureMapping _strokePressure = PressureMapping.none;

  /// 预览区的调度：涂抹中的画面由它出（实时会话，阶段 7b）
  late final ViewportRenderNotifier _viewport = ref.read(viewportRenderProvider.notifier);

  /// 上一次报给预览区的「画笔工具指着哪里」（放法的键、蒙版提示的那一张）：变了才再报
  Object? _armed;

  final _cursorAt = ValueNotifier<Offset?>(null);
  Offset? get _cursorScreen => _cursorAt.value;
  set _cursorScreen(Offset? v) => _cursorAt.value = v;

  /// 光标是笔的事件带来的时，一阵子没有新的笔事件就收起来（笔离开感应范围没有事件；一笔还在画时不收）
  late final PenCursorExpiry _penCursor = PenCursorExpiry(() {
    if (mounted && _stroke == null && _cursorScreen != null) setState(() => _cursorScreen = null);
  });

  /// 正按住 Alt 用右键拖着改大小、硬度：光标钉在按下的地方，不画减号
  bool _resizing = false;

  /// 按下之后鼠标离开了照片露出来的部分（被预览区裁掉的地方也算离开），还没有回来
  bool _mouseOut = false;

  /// 按下的地方：这一下没有历史源可画，认定之后在这里说一句
  Offset? _noSourceAt;
  bool _interactionWasWand = false;
  bool _interactionWasSubject = false;

  _Press _press = _Press.stroke;

  /// 选一笔的那一次按下
  PointerDownEvent? _pickDown;

  /// 上一次选一笔时点的地方（L0 输出空间）：又点在这里是换下面的一笔
  Vec2? _lastPick;

  /// 上一次报给预览区的蒙版提示（[_reportMask]）
  NodeId? _reportedMask;
  bool _maskReported = false;

  /// 拖手柄时画在指针那里的那个组件（7d）：文档经 33 ms 的节流才到，手柄不等它。拖完留到节流后的文档里是同一个组件
  /// 为止（[build] 里核对）
  MaskComponent? _dragShown;
  NodeId? _dragShownLocal;
  Timer? _dragShownExpiry;

  /// 这一次按下用哪个命中半径（overlay 本地坐标：屏幕上的大小 ÷ 缩放）
  double _hitRadiusFor(PointerDeviceKind? kind) =>
      (kind == PointerDeviceKind.touch ? LocalMaskOverlay.kHandleHitTouch : LocalMaskOverlay.kHandleHitPointer) /
      ref.read(zoomScaleProvider);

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

  late final ActiveBrushTarget _brushTarget = ref.read(activeBrushProvider);

  @override
  void initState() {
    super.initState();
    _brushTarget.attach(this);
    _scheduler; // dispose 里不能再 ref.read：先取好
    _dragFlag;
    _container;
    _viewport;
  }

  @override
  void dispose() {
    _brushTarget.detach(this);
    _setStroking(false);
    if (_holdingDragFlag) _dragFlag.releaseAfterUnmount();
    _commitAfterUnmount();
    _penCursor.dispose();
    _cursorAt.dispose();
    _dragShownExpiry?.cancel();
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
        // 画笔工具收起来了：备好的实时会话放掉、蒙版提示不再显示（已经有另一个 overlay 接手时不动）
        viewport.liveDisarm(this);
        viewport.hideMask(this);
      } catch (e) {
        // 容器已经销毁（整个应用在退出）：没有地方可以提交了
        debugPrint('[LocalMaskOverlay] stroke not committed after unmount: $e');
      }
    });
  }

  /// 要新建局部调整的放法：文档和放法的键没有变就一直用同一个。备好的蒙版提示按它新建的 id 认，每次另取一个的话
  /// 永远备不好
  (EditDocument, BrushStrokePlacement)? _fresh;

  /// 画笔工具现在指着哪里（[read] 是 `ref.read`）：这一笔的放法，和涂抹中要逐帧更新的蒙版提示。没有可画的
  /// 地方（没有文档、没有选中的局部调整、恢复历史画面没有源）时为 null。
  ///
  /// 蒙版提示（你 2026-11-25 定的三种情况）：① 开着——显示的那一个逐帧更新；② 关着、效果不是中性的——没有，
  /// 只看真实效果；③ 关着、效果是中性的（画上去逐位不变，`DocGraphBuilder.localApplies`：渲染里的同一个判断）
  /// ——涂抹期间临时显示。放法新建局部调整时（预设画笔的第一笔，7d）按「放进一笔之后的文档」里的那个局部调整判断：
  /// 这一笔也有实时的蒙版提示；预设画笔的强度拖到 0 时它的效果是中性的，按 ③ 临时显示
  LiveBrushIntent? _intent(ProviderReader read) {
    final doc = read(debouncedDocumentProvider);
    if (doc == null) return null;
    final preset = widget.presetPlacement;
    BrushStrokePlacement? p;
    if (preset != null) {
      p = preset(read);
    } else {
      final id = read(selectedLocalIdProvider);
      p = id == null
          ? null
          : LocalAdjustmentActions.reading(read).placementFor(id, refine: _refineOf(read(brushSettingsProvider)));
    }
    if (p == null) return null;
    if (p.selectsLocal) {
      final f = _fresh;
      if (f != null && identical(f.$1, doc) && f.$2.key == p.key) {
        p = f.$2;
      } else {
        _fresh = (doc, p);
      }
    }
    final at = p.local;
    var local = at == null ? null : doc.localById(at), within = doc;
    if (at != null && local == null) (local, within) = _probedLocal(p, doc, at);
    NodeId? mask;
    if (local != null && !local.isPlaceholder) {
      mask =
          LocalMaskOverlay.maskLocalToShow(
            selected: local,
            visible: read(maskOverlayVisibleProvider),
            isPresetItem: widget.isPresetItem,
          ) ??
          (DocGraphBuilder.localApplies(local, within) ? null : local.id);
    }
    return LiveBrushIntent(p, mask: mask == null ? null : LiveMaskTarget(mask));
  }

  /// 放法 [p] 这一笔才新建的局部调整 [id]（预设画笔的第一笔）：把一笔探测用的笔画放进 [doc] 之后的那一个（与实时会话
  /// 定截断点的办法相同，`DocRenderExecutor.beginLive`），连同放进之后的文档——新建的恢复历史画面的快照只在那一份里
  static (LocalAdjustment?, EditDocument) _probedLocal(BrushStrokePlacement p, EditDocument doc, NodeId id) {
    final probe = Stroke(id: const NodeId('s_overlay_probe'), radius: 1, points: StrokePoints.fromVecs(const [Vec2(0, 0)]));
    final after = p.apply(doc, probe);
    return (after.localById(id), after);
  }

  /// 把「画笔工具现在指着哪里」报给预览区（它趁空闲把实时会话备好）。build 里调用：变了才报，延后一拍
  /// （build 途中不能改 provider）
  void _arm(LiveBrushIntent? intent) {
    final sig = intent == null ? null : (intent.placement.key, intent.mask?.local);
    if (sig == _armed) return;
    _armed = sig;
    scheduleMicrotask(() {
      if (mounted) _viewport.liveArm(intent, owner: this);
    });
  }

  /// 采样器里的点 → 文档里的一笔（[points]：涂抹中是采样器的视图，提交时是拷贝）。点带着事件的时间差和
  /// （手写笔的）原始压力。大小、硬度、流量、压力映射是落笔时的设置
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
      pressure: _strokePressure,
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

  /// 把「蒙版提示显示哪个局部调整的」报给预览区（变了才报；build 里调用，延后一拍）
  void _reportMask(NodeId? local) {
    if (_maskReported && local == _reportedMask) return;
    _maskReported = true;
    _reportedMask = local;
    scheduleMicrotask(() {
      if (mounted) _viewport.showMask(local, owner: this);
    });
  }

  // ── 手里的画笔（ActiveBrush）──

  /// 这一页有画笔：预设画笔的页面总有；局部调整页看选中的那一项有没有画笔组件（一个组件都没有时，一笔新建一个）
  bool _hasBrush(LocalAdjustment? selected) =>
      widget.presetPlacement != null ||
      selected != null && (selected.components.isEmpty || selected.components.any((c) => c is BrushComponent));

  /// 手里是画笔，不是智能选区、主体的点选（只在局部调整页上有）
  bool _paints(BrushSettings brush) => widget.presetPlacement != null || brush.mode == BrushMode.paint;

  /// 正在给选中的这一项的一个组件在照片上取样（只在局部调整页）：这时画面上没有画笔，手柄不能拖
  bool _sampling(ProviderReader read) {
    if (widget.presetPlacement != null) return false;
    final t = read(componentSampleProvider);
    return t != null && t.local == read(selectedLocalIdProvider) && !read(documentProvider).readOnly;
  }

  /// 「选择笔画」开着：点一下照片是选画过的一笔，画面上没有画笔
  bool _picking(ProviderReader read) => read(strokeSelectionProvider).picking != null;

  /// 这一次按下是选画过的一笔：「选择笔画」开着，或者用鼠标、笔按着 Ctrl（⌘）。Alt 一起按着的不算（AltGr）
  bool _picks(PointerDownEvent e) {
    if (_picking(ref.read)) return true;
    if (e.kind != PointerDeviceKind.mouse && !StrokeInputSampler.isPen(e)) return false;
    final keys = HardwareKeyboard.instance;
    return (keys.isControlPressed || keys.isMetaPressed) && !ref.read(altHeldProvider.notifier).pressed;
  }

  /// 现在落笔的话是擦除：面板上选了擦除，或者按着 Alt。落笔时定下来，画到一半不变
  bool _erases(BrushSettings brush) => brush.erase || ref.read(altHeldProvider);

  BrushSettings get _brush => ref.read(brushSettingsProvider);
  BrushSettingsNotifier get _brushNotifier => ref.read(brushSettingsProvider.notifier);

  @override
  bool get isUsable {
    final DocumentState(:doc, :readOnly) = ref.read(documentProvider);
    final id = ref.read(selectedLocalIdProvider);
    return doc != null &&
        !readOnly &&
        !_sampling(ref.read) &&
        !_picking(ref.read) &&
        _hasBrush(id == null ? null : doc.localById(id)) &&
        _paints(_brush);
  }

  @override
  double get radius => _brush.radius;
  @override
  double get radiusMin => kBrushRadiusMin;
  @override
  double get radiusMax => kBrushRadiusMax;
  @override
  double get hardness => _brush.hardness;
  @override
  void setRadius(double v) => _brushNotifier.setRadius(v);
  @override
  void setHardness(double v) => _brushNotifier.setHardness(v);
  @override
  String get sizeText => formatBrushSize(radius);
  @override
  String get hardnessText => (hardness * 100).toStringAsFixed(0);

  @override
  ({Offset at, bool ring})? get cursor {
    final at = _cursorScreen;
    return at == null ? null : (at: at, ring: _paints(_brush) && !_sampling(ref.read) && !_picking(ref.read));
  }

  @override
  Listenable get cursorChanges => _cursorAt;

  @override
  BrushTip? tipAt(Offset at) {
    final chain = ref.read(debouncedDocumentProvider)?.chain;
    return chain == null ? null : _tipAt(chain, at, _brush, ref.read(zoomScaleProvider));
  }

  void _resizeStart(Offset at) {
    _penCursor.seen(PointerDeviceKind.mouse);
    setState(() {
      _resizing = true;
      _cursorScreen = at;
    });
  }

  void _resizeEnd(Offset? pointer) => setState(() {
    _resizing = false;
    if (_stroke == null) _cursorScreen = pointer;
  });

  // ── 坐标 ──

  ViewTransform _view(GeometryChain chain) => ViewTransform(
    outputSize: chain.sizeOf(GeoSpace.output),
    displaySize: widget.imageDisplaySize,
  );

  /// 显示坐标 → C；落在几何定义域外（强桶形折叠区、地平线以外）时为 null
  /// 光标处的笔尖：落笔前按光标处的局部尺度定 C 里的半径；涂抹中用这一笔的（第一个点处定的，[_strokeOf]）。
  /// 光标在定义域外时为 null（不画）
  BrushTip? _tipAt(GeometryChain chain, Offset display, BrushSettings brush, double zoom) {
    final c = _toC(chain, display);
    if (c == null) return null;
    final stroking = _stroke != null && _strokeRadius != null;
    final rC = stroking
        ? _strokeRadius!
        : brush.radius / zoom * chain.outputSize.width / math.max(chain.similarityAt(c)?.scale ?? 1.0, 1e-9);
    return BrushTip.of(chain, _view(chain), c, rC, stroking ? _strokeBrush!.hardness : brush.hardness, display: display);
  }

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

  (NodeId, NodeId, _Handle)? _hitTest(
    GeometryChain chain,
    Offset pos,
    List<LocalAdjustment> locals,
    NodeId? selectedId,
    double hitRadius,
  ) {
    bool near(Offset a, Offset b) => (a - b).distance < hitRadius;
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
            if (near(pos, s)) return (local.id, comp.id, _Handle.linearStart);
            if (near(pos, e)) return (local.id, comp.id, _Handle.linearEnd);
            final dir = e - s;
            final lenSq = dir.dx * dir.dx + dir.dy * dir.dy;
            if (lenSq > 1) {
              final t = ((pos - s).dx * dir.dx + (pos - s).dy * dir.dy) / lenSq;
              if (t > 0 && t < 1 && (pos - (s + dir * t)).distance < hitRadius) {
                return (local.id, comp.id, _Handle.linearBody);
              }
            }
          case RadialGradientComponent():
            final r = _radialScreen(chain, comp);
            if (r == null) continue;
            if (near(pos, r.c)) return (local.id, comp.id, _Handle.radialCenter);
            final right = r.c + Offset(math.cos(r.theta), math.sin(r.theta)) * r.rx;
            final bottom = r.c + Offset(-math.sin(r.theta), math.cos(r.theta)) * r.ry;
            if (near(pos, right)) return (local.id, comp.id, _Handle.radialRight);
            if (near(pos, bottom)) return (local.id, comp.id, _Handle.radialBottom);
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
    required PointerDeviceKind? kind,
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
    final hit = _hitTest(chain, pos, locals, selectedId, _hitRadiusFor(kind));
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
    // 手柄马上画在指针那里（7d）：文档照旧经节流（拖动途中 33 ms 一次）
    _dragShownExpiry?.cancel();
    setState(() {
      _dragShown = comp;
      _dragShownLocal = local;
    });
    ref.read(documentProvider.notifier).edit(
      (d) => d.updateLocal(local, (l) => l.updateComponent(compId, (_) => comp)),
      labelKeys: const ['local'],
    );
  }

  void _endDrag() {
    if (_holdingDragFlag) {
      _holdingDragFlag = false;
      _dragFlag.set(false);
      if (mounted) setState(() {});
    }
    _drag = _Handle.none;
    _dragLocal = null;
    _componentAtDragStart = null;
    // 画在指针那里的手柄留到节流后的文档跟上（[build] 里核对）；文档一直没有它（只读、提交被拒绝）时过一会儿撤掉
    if (_dragShown != null) {
      _dragShownExpiry?.cancel();
      _dragShownExpiry = Timer(const Duration(milliseconds: 300), () {
        if (mounted && _drag == _Handle.none) setState(() => _dragShown = null);
      });
    }
  }

  // ── 画笔的一笔（StrokeInputRegion 的回调）──

  /// 指针落下：这一笔从落点开始攒点、马上交给预览区显示（手指的路程没过拖动阈值之前是「待定」，见
  /// [_strokeGiveUp]）。没有可画的地方时不收：不攒点、不出笔迹、不提交
  void _strokeStart(GeometryChain chain, PointerDownEvent e) {
    ref.read(brushHudProvider.notifier).hide();
    _press = _sampling(ref.read)
        ? _Press.sample
        : _picks(e)
        ? _Press.pick
        : _Press.stroke;
    if (_press != _Press.stroke) {
      // 上一次的读数还没回来：作废
      if (_press == _Press.sample) ref.read(componentSampleProvider.notifier).pressed();
      _pickDown = e;
      _noSourceAt = null;
      _mouseOut = false;
      _penCursor.seen(e.kind);
      setState(() => _cursorScreen = e.localPosition);
      return;
    }
    // 这一笔会落在哪里现在就定；预览区按它出涂抹中的画面
    final intent = _intent(ref.read);
    // 这里没有放法的只有恢复历史画面没有源
    _noSourceAt = intent == null ? e.localPosition : null;
    if (intent == null) return;
    final brush = ref.read(brushSettingsProvider), erase = _erases(brush);
    // 没有可擦的擦除不收：要新建一项，或者要落的画笔组件里一笔都没有
    if (erase && !_canErase(intent.placement)) return;
    _strokeZoom = ref.read(zoomScaleProvider);
    _stroke = StrokeInputSampler(
      toCanonical: (d) => _toC(chain, d),
      smoother: StrokeSmoother.of(ref.read(strokeSmoothingProvider), _strokeZoom),
    )..add(e);
    _strokeConfirmed = false;
    _strokeChain = chain;
    _strokePath = ref.read(documentProvider).path;
    _strokeId = NodeId.generate(NodeId.stroke);
    _strokeBrush = brush.copyWith(erase: erase);
    _strokePressure = ref.read(pressureOptionsProvider).mappingFor(pen: StrokeInputSampler.isPen(e));
    _strokeRadius = null;
    _setStroking(true);
    _cursorScreen = e.localPosition;
    _mouseOut = false;
    _penCursor.seen(e.kind);
    _strokePlacement = _viewport.liveStart(intent);
    _feedLive();
    setState(() {});
  }

  /// 认定是一笔（点一下也算）。没有历史源的这时才说：手指落下接着变成双指缩放的不说。真的画下新的一笔，选中的就
  /// 不再选中
  void _strokeOwned() {
    if (_press != _Press.stroke) return;
    _strokeConfirmed = true;
    if (_stroke != null) ref.read(strokeSelectionProvider.notifier).deselect();
    final at = _noSourceAt;
    _noSourceAt = null;
    if (at != null) ref.read(brushHudProvider.notifier).noSource(at);
  }

  /// 每个移动事件一个点（落在几何定义域外的点由采样器丢弃，§3.5.12）
  void _strokePoint(PointerMoveEvent e) {
    if (_press != _Press.stroke) {
      _penCursor.seen(e.kind);
      setState(() => _cursorScreen = e.localPosition);
      return;
    }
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
    _press = _Press.stroke;
    _setStroking(false);
    _noSourceAt = null;
    final had = _stroke != null;
    _stroke = null;
    _strokePlacement = null;
    _strokeConfirmed = false;
    _cursorScreen = null;
    if (had) _viewport.liveCancel();
    if (mounted) setState(() {});
  }

  bool _canErase(BrushStrokePlacement p) {
    final local = p.local;
    return !p.selectsLocal && local != null && LocalAdjustmentActions(ref).canErase(local);
  }

  bool _onPicture(Offset at) => (Offset.zero & widget.imageDisplaySize).contains(at);

  EdgeRefine? _refineOf(BrushSettings brush) =>
      brush.autoMask ? EdgeRefine(tolerance: brush.tolerance, edgeStrength: brush.edgeStrength) : null;

  /// 取样、选一笔的那一下抬起：十字、圈留不留下（和画完一笔一样）。应用切走时补的抬起不算，回 false
  bool _pressEnd(PointerUpEvent e) {
    _press = _Press.stroke;
    final stays = e.kind == PointerDeviceKind.mouse && !_mouseOut && _onPicture(e.localPosition);
    setState(() => _cursorScreen = stays ? e.localPosition : null);
    final life = WidgetsBinding.instance.lifecycleState;
    return life == null || life == AppLifecycleState.resumed;
  }

  /// 取在抬起的地方。在照片外面抬起的不取，取样还开着
  void _sampleEnd(GeometryChain chain, PointerUpEvent e) {
    if (!_pressEnd(e) || !_onPicture(e.localPosition)) return;
    final o = _view(chain).displayToOutput(e.localPosition);
    ref.read(componentSampleProvider.notifier).take(Offset(o.x, o.y));
  }

  /// 离按下的地方不到 [kTouchSlop] 算点一下：选按下的地方那一笔；点在空处是取消选中。拖得更远的不算
  void _pickEnd(GeometryChain chain, PointerUpEvent e) {
    final down = _pickDown!;
    if (!_pressEnd(e) || (e.position - down.position).distance >= kTouchSlop) return;
    final id = ref.read(strokeEditLocalProvider);
    final local = id == null ? null : ref.read(documentProvider).doc?.localById(id);
    if (local == null) return;
    final view = _view(chain), at = view.displayToOutput(down.localPosition);
    final px = down.kind == PointerDeviceKind.touch
        ? LocalMaskOverlay.kStrokeHitTouch
        : LocalMaskOverlay.kStrokeHitPointer;
    final tolerance = view.displayToOutput(Offset(px / ref.read(zoomScaleProvider), 0)).x;
    final last = _lastPick;
    _lastPick = at;
    final hit = cycleStrokeHit(
      strokesAtOutput(chain, local, at, toleranceOut: tolerance),
      selected: ref.read(strokeSelectionProvider).stroke?.id,
      sameSpot: last != null && (at - last).length < tolerance,
    );
    final selection = ref.read(strokeSelectionProvider.notifier);
    hit == null ? selection.deselect() : selection.select(hit.component, hit.stroke.id);
  }

  void _commitBrushStroke(GeometryChain chain, PointerUpEvent e) {
    if (_press == _Press.sample) return _sampleEnd(chain, e);
    if (_press == _Press.pick) return _pickEnd(chain, e);
    // 落点还留在采样器里（压力不可信、又一直没有下一个事件）、平滑的笔尖还没有跟到指针那里：现在补上，交给预览区
    if (_stroke?.finish(e.timeStamp) ?? false) _feedLive();
    _setStroking(false);
    final sampler = _stroke, placement = _strokePlacement;
    _stroke = null;
    _strokePlacement = null;
    _strokeConfirmed = false;
    // 鼠标不动就没有新的事件：圈留在松开的地方。那里看不见照片的不留：鼠标已经离开，之后不会再有 onExit
    final stays = e.kind == PointerDeviceKind.mouse && !_mouseOut && _onPicture(e.localPosition);
    _cursorScreen = stays ? e.localPosition : null;
    setState(() {});
    if (sampler == null) return;
    if (sampler.isEmpty || placement == null || ref.read(documentProvider).path != _strokePath) {
      // 没有可提交的（点都落在几何定义域外、没有可画的地方），或者这一笔属于上一张图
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
    // 光标上的减号跟着 Alt 的按下、松开（[_erases]）
    ref.watch(altHeldProvider);
    final presetMode = widget.presetPlacement != null;
    final maskVisible = ref.watch(maskOverlayVisibleProvider);
    // 这一笔落在哪个组件上跟着选中的组件走，恢复历史画面新建时跟着历史源走（备好的实时会话要跟着换）
    ref.watch(selectedComponentIdProvider);
    ref.watch(historyPanelProvider.select((s) => s.brushSource));
    // 在照片上取样、选画过的一笔：开着时画面上算没有画笔。手柄还在拖的那一下等它结束
    final sampleTarget = presetMode ? null : ref.watch(componentSampleProvider);
    final sampling = !readOnly && sampleTarget != null && sampleTarget.local == selectedId;
    final picking = ref.watch(strokeSelectionProvider.select((s) => s.picking != null));
    final clickMode = (sampling || picking) && !_holdingDragFlag;
    // 手柄还在拖的时候这一项有了画笔：拖完再换成画布，不然这一次拖动没有结尾
    final isBrush = !readOnly && !_holdingDragFlag && _hasBrush(selected);
    final isWand = !presetMode && isBrush && brush.mode == BrushMode.wand;
    final isSubject = !presetMode && isBrush && brush.mode == BrushMode.subject;
    final busy = brush.wandBusy || brush.samBusy;
    // 触控笔模式：手指不画、也不碰手柄和点选，留给预览区平移、缩放；笔、鼠标照常
    final stylusMode = ref.watch(stylusModeProvider.select((s) => s.enabled));
    // 画笔：整个 overlay 是画布（一笔还在画的时候不换成别的，等它结束）
    final strokeMode = (isBrush && !isWand && !isSubject && !sampling && !picking) || _stroke != null;
    // 按着的时候画布没有了：那一次不会再有回调，留在按下的地方的十字也收掉
    if (!strokeMode && !clickMode && _press != _Press.stroke) {
      _press = _Press.stroke;
      _cursorScreen = null;
    }

    // 蒙版提示显示哪个局部调整的：报给预览区，图由视口出（7d）。涂抹中这一笔的蒙版提示（关着、效果是中性时临时
    // 显示）由预览区按这一笔的放法自己定
    _reportMask(
      LocalMaskOverlay.maskLocalToShow(selected: selected, visible: maskVisible, isPresetItem: widget.isPresetItem),
    );
    // 画笔工具指着哪里：报给预览区备好实时会话。涂抹中不报（这一笔的放法落笔时已经定了）
    if (_stroke == null) _arm(strokeMode ? _intent(ref.read) : null);

    // 拖手柄：画在指针那里的那个组件代替文档里的（节流后的文档跟上了就不再需要）
    final shown = _dragShown, shownLocal = _dragShownLocal;
    var drawLocals = locals;
    if (shown != null && shownLocal != null) {
      final inDoc = doc.localById(shownLocal)?.componentById(shown.id);
      if (_drag == _Handle.none && (inDoc == null || identical(inDoc, shown))) {
        _dragShown = null;
      } else {
        drawLocals = [
          for (final l in locals)
            if (l.id == shownLocal) l.updateComponent(shown.id, (_) => shown) else l,
        ];
      }
    }

    void begin(Offset pos, PointerDeviceKind? kind) => _beginInteraction(
      chain,
      pos,
      kind: kind,
      locals: locals,
      selectedId: selectedId,
      isWand: isWand,
      isSubject: isSubject,
    );

    final radiusScreen = brush.radius / zoomScale * widget.imageDisplaySize.width;
    // 一笔还在画的时候光标、输入区域都留着，哪怕选中的已经不是画笔了（画到一半撤销掉了那一项）
    final painting = isBrush || _stroke != null;
    // 取样、选一笔的十字：一笔还在画的时候先不换
    final clickCursor = _press == _Press.sample || (clickMode && _stroke == null);
    final cursorAt = painting || clickCursor ? _cursorScreen : null;
    final tip = cursorAt == null ? null : _tipAt(chain, cursorAt, brush, zoomScale);

    final paint = CustomPaint(
      size: widget.imageDisplaySize,
      painter: LocalMaskOverlayPainter(
        chain: chain,
        view: _view(chain),
        locals: drawLocals,
        selectedId: selectedId,
        primary: Theme.of(context).colorScheme.primary,
        paintRadius: radiusScreen,
        tip: tip,
        cursor: cursorAt,
        leash: tip == null ? null : brushLeashEnd(_stroke, cursorAt, 1 / zoomScale),
        cursorStyle: clickCursor || isWand || isSubject
            ? LocalCursorStyle.crosshair
            : LocalCursorStyle.brushRing,
        // 主体的排除点：十字中心是红点
        negativePoint: !clickCursor && isSubject && brush.samNegative,
        erases: _stroke != null ? _strokeBrush!.erase : !_resizing && _erases(brush),
        markScale: 1 / zoomScale,
      ),
    );

    Widget content = strokeMode || clickMode
        // 画笔（阶段 7a）：点从落下那一刻起逐个事件攒，不等拖动阈值；归属由识别器定——手写笔落下即画，手指 / 鼠标
        // 过了阈值或点一下才认定，认定之前第二根手指落下就放弃（交给缩放），认定之后落下的手指不起作用
        ? StrokeInputRegion(
            penOnly: stylusMode,
            onStart: (e) => _strokeStart(chain, e),
            onPoint: _strokePoint,
            onConfirmed: _strokeOwned,
            onEnd: (e, {required tap}) => _commitBrushStroke(chain, e),
            onGiveUp: _strokeGiveUp,
            // 被系统取消、在等是不是离开应用：这期间被卸载的话不提交
            onSuspended: () => _strokeConfirmed = false,
            child: paint,
          )
        // 手柄、点选（智能选区 / 主体）、选中：原来的手势
        : SinglePointerGestureDetector(
            behavior: HitTestBehavior.translucent,
            dragStartBehavior: DragStartBehavior.down,
            supportedDevices: stylusMode ? kStylusModeOverlayDevices : null,
            onTapDown: (d) => begin(d.localPosition, d.kind),
            onPanStart: (d) {
              begin(d.localPosition, d.kind);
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
              final hit = _hitTest(chain, d.localPosition, locals, selectedId, _hitRadiusFor(d.kind));
              if (hit == null) {
                ref.read(selectedLocalIdProvider.notifier).set(null);
              } else if (hit.$1 != selectedId) {
                ref.read(selectedLocalIdProvider.notifier).set(hit.$1);
              }
            },
            child: paint,
          );

    // 一直包着：算完、开始算时 [content] 在树上的位置不变，正在画的一笔不会断
    content = Stack(
      fit: StackFit.passthrough,
      children: [
        Positioned.fill(child: SelectedStrokeOutline(displaySize: widget.imageDisplaySize)),
        content,
        if (busy)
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
    if (!painting && !clickMode) {
      _resizing = false;
      return content;
    }
    return MouseRegion(
      // 鼠标和笔的悬停都到这里；笔离开时没有 onExit（见 [PenCursorExpiry]）
      onHover: (e) {
        if (_resizing) return;
        _penCursor.seen(e.kind);
        setState(() => _cursorScreen = e.localPosition);
      },
      onEnter: (_) => _mouseOut = false,
      onExit: (_) {
        _mouseOut = true;
        if (_stroke == null && !_resizing) setState(() => _cursorScreen = null);
      },
      child: BrushResizeRegion(
        displayWidth: widget.imageDisplaySize.width,
        onStart: _resizeStart,
        onEnd: _resizeEnd,
        child: content,
      ),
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

/// 这一笔是擦除时光标上的减号的半长（屏幕上的逻辑像素）。圈的半径不到 [kBrushMinusInside] 时放不下，画在圈外右下
const double kBrushMinusArm = 4, kBrushMinusInside = 8;

/// 擦除的减号：横着一条，黑边白线，与点选十字同样的线。[scale] 与 [drawPointCrosshair] 相同
void drawBrushMinus(Canvas canvas, BrushTip tip, {double scale = 1}) {
  var c = tip.at;
  if (tip.screenRadius(scale) < kBrushMinusInside) {
    final ring = tip.circle ?? math.max(tip.bounds.width, tip.bounds.height) / 2;
    c += const Offset(1, 1) * (ring * math.sqrt1_2 + (kBrushMinusArm + kBrushRingTickGap) * scale);
  }
  final arm = Offset(kBrushMinusArm * scale, 0);
  for (final (width, color) in [(2.5, Colors.black54), (1.2, Colors.white)]) {
    canvas.drawLine(
      c - arm,
      c + arm,
      Paint()
        ..color = color
        ..strokeWidth = width * scale,
    );
  }
}

/// 局部调整 overlay 的画面：渐变手柄、光标（字段公开给测试看）。涂抹中的笔迹不在这里（阶段 7b：画面上是真实的
/// 效果）；蒙版提示也不在这里（7d：预览的 `MaskHintLayer` 画视口渲染的那几张）
class LocalMaskOverlayPainter extends CustomPainter {
  final GeometryChain chain;
  final ViewTransform view;
  final List<LocalAdjustment> locals;
  final NodeId? selectedId;
  final Color primary;
  final double paintRadius;

  /// 画笔光标的笔尖（[BrushTip]：透视、镜头校正下是真实的形状，带硬度的内圈）；光标在定义域外时为 null，不画
  final BrushTip? tip;
  final Offset? cursor;

  /// 平滑的笔尖落在光标后面时它的位置：从圈心连一条线过去（[brushLeashEnd]）；圈不画时线也不画
  final Offset? leash;

  /// 画笔：笔刷大小的圆圈；智能选区 / 主体：十字准星（点选用，v1 的样子）
  final LocalCursorStyle cursorStyle;

  /// 十字中心画成红点（主体的排除点）
  final bool negativePoint;

  /// 这一笔（正在画的，或者现在落笔的话）是擦除：圈上加一个减号
  final bool erases;

  /// 屏幕上 1 个逻辑像素在 overlay 本地坐标里有多长（= 1 / 缩放）。overlay 在 `InteractiveViewer` 里面：光标圈和
  /// 十字的线宽、十字的臂长、渐变手柄的圆点和连线乘上它，在屏幕上才是固定的大小。[paintRadius] 代表笔的大小，不乘。
  /// 手柄的命中半径不在这里（[LocalMaskOverlay.kHandleHitTouch] / [LocalMaskOverlay.kHandleHitPointer]，同样是屏幕上的大小）
  final double markScale;

  LocalMaskOverlayPainter({
    required this.chain,
    required this.view,
    required this.locals,
    required this.selectedId,
    required this.primary,
    required this.paintRadius,
    this.tip,
    required this.cursor,
    this.leash,
    required this.cursorStyle,
    this.negativePoint = false,
    this.erases = false,
    this.markScale = 1,
  });

  Offset? _screen(Vec2 c) {
    final o = chain.toOutput(c);
    return o == null ? null : view.outputToDisplay(o);
  }

  @override
  void paint(Canvas canvas, Size size) {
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
      switch (cursorStyle) {
        case LocalCursorStyle.brushRing:
          final t = tip;
          if (t == null) break;
          t.paint(canvas, markScale: markScale);
          final end = leash;
          if (end != null) drawBrushLeash(canvas, t.at, end, scale: markScale);
          // 圈太小（屏幕上不到 kBrushRingTickBelow 个逻辑像素）：圈照实际大小，外面加四条短线标出位置
          if (t.screenRadius(markScale) < kBrushRingTickBelow) {
            drawBrushRingTicks(canvas, t.at, t.circle ?? math.max(t.bounds.width, t.bounds.height) / 2, scale: markScale);
          }
          if (erases) drawBrushMinus(canvas, t, scale: markScale);
        case LocalCursorStyle.crosshair:
          drawPointCrosshair(canvas, cur, negativePoint ? Colors.redAccent : primary, scale: markScale);
      }
    }
  }

  @override
  bool shouldRepaint(LocalMaskOverlayPainter old) => true;
}
