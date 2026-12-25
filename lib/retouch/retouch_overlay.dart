import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/document/document.dart';
import '../core/geometry/geometry_chain.dart';
import '../core/geometry/vec.dart';
import '../core/geometry/view_transform.dart';
import '../core/registry/registry.dart';
import '../input/pen_cursor_expiry.dart';
import '../input/stroke_gestures.dart';
import '../input/stroke_input_sampler.dart';
import '../input/stroke_smoother.dart';
import '../state/providers.dart';
import '../widgets/preview/brush_cursor.dart';
import '../widgets/preview/brush_resize_region.dart';
import 'retouch_runtime.dart' show healHaloForRadius;
import 'retouch_tool_state.dart';

/// 修饰工具的 overlay（5c，从 `lib/brushes` 的各画笔 overlay 迁来）：取样、涂抹，一笔提交成文档里的
/// 一条修饰笔画（C 坐标，§3.1.4）。渲染由新管线完成（修饰层在 develop 之前、几何之前，§3.1.8）。
///
/// 仿制 / 修复按 PS 默认的「对齐」取样：取样后的第一笔定下源与目标的偏移，之后每一笔都按这个偏移
/// 取样，取样点跟着光标走；重新取样（Alt + 点击 / 「取样」按钮）后重新定偏移。
///
/// 涂抹中的画面由预览区出（阶段 7c）：这一笔从第一个点起逐点交给预览区（`ViewportRenderNotifier.liveStart` /
/// `liveUpdate` / `liveCommit` / `liveCancel`，与局部画笔同一套）。仿制、历史画笔每帧是真实结果，修复的结果不逐帧
/// （算完一次换一次），污点修复只有笔迹（源点松手之后才搜）；真实结果出不来的帧里预览区画这一笔的笔迹。松手时
/// 预览区把最后的画面晋升进缓存，画面不动。这里只画光标和取样点。
/// 这一笔放进文档的哪里（工具、取样偏移 / 快照、要新建的层的 id）在第一个点上就定（[retouchLiveIntent]），涂抹中
/// 每帧的画面和提交用同一个；笔的大小按第一个点处的局部尺度。「第一个点」是落进几何定义域的第一个点：落点在定义域
/// 之外（强桶形校正下空的角）时，这一笔在走进来的那个点上开始，与从那个点落笔的一笔相同
class RetouchOverlay extends ConsumerStatefulWidget {
  final Size imageDisplaySize;
  final RetouchToolKind tool;
  const RetouchOverlay({
    super.key,
    required this.imageDisplaySize,
    required this.tool,
  });

  @override
  ConsumerState<RetouchOverlay> createState() => _RetouchOverlayState();
}

class _RetouchOverlayState extends ConsumerState<RetouchOverlay> implements ActiveBrush {
  /// 正在画的一笔（阶段 7a）：从指针落下那一刻起，点由采样器攒着（C 坐标用来提交，显示坐标给预览区画笔迹）。
  /// 还没认定是一笔（[_strokeConfirmed] 为 false）时也在；放弃时整个丢掉
  StrokeInputSampler? _stroke;
  bool _strokeConfirmed = false;

  /// 这一笔开始时的几何、是哪张图：提交用（控件在一笔中途被卸载时也靠它们）
  GeometryChain? _strokeChain;
  String? _strokePath;

  /// 这一笔的放法（[retouchLiveIntent]，预览区在第一个点上给的那一个；还没有落进定义域的点、只读时为 null：
  /// 什么都不提交）；这一笔的 id、落笔时的笔刷和缩放、按第一个点定下来的半径（C 像素）
  BrushStrokePlacement? _strokePlacement;
  NodeId? _strokeId;
  RetouchBrush? _strokeBrush;
  double _strokeZoom = 1.0;
  double? _strokeRadius;

  /// 这一笔的压力映射：笔落下的一笔是落笔时的压感选项（修复、污点修复只用大小），手指、鼠标的是 none
  PressureMapping _strokePressure = PressureMapping.none;

  late final ViewportRenderNotifier _viewport = ref.read(viewportRenderProvider.notifier);

  /// 上一次报给预览区的「修饰工具现在指着哪里」（放法的 key；没有可画的地方时为 null）
  Object? _armed;

  final _cursorAt = ValueNotifier<Offset?>(null);
  Offset? get _cursor => _cursorAt.value;
  set _cursor(Offset? v) => _cursorAt.value = v;

  /// 光标是笔的事件带来的时，一阵子没有新的笔事件就收起来（笔离开感应范围没有事件；笔还按着时不收）
  late final PenCursorExpiry _penCursor = PenCursorExpiry(() {
    if (mounted && _stroke == null && !_sampleThis && _cursor != null) setState(() => _cursor = null);
  });
  bool _sampleThis = false;

  /// 正按住 Alt 用右键拖着改大小、硬度：光标钉在按下的地方
  bool _resizing = false;

  /// 按下之后鼠标离开了照片露出来的部分（被预览区裁掉的地方也算离开），还没有回来
  bool _mouseOut = false;

  /// 这次交互的落点（拖动时在落点取样，S8 B1）
  Offset? _downPos;

  /// 按下的地方：这一下没有历史源可画，认定之后在这里说一句
  Offset? _noSourceAt;

  /// 正在画的这一笔的取样偏移（源 − 目标，C 像素）：对齐之后的那一个；取样后的第一笔是「取样点 − 落点」。涂抹中
  /// 取样点的十字画在「光标（平滑时是笔尖）的 C 坐标 + 它」映回屏幕的位置——偏移是存在 C 里的，有透视 / 镜头校正时屏幕上的
  /// 偏移随位置变，按落笔时的屏幕偏移画的话十字指的不是真正取样的地方，松手时会跳一下
  Vec2? _strokeOffset;

  /// 正在画一笔（告诉调度器：预加载让路、重的渲染积在 GPU 上的工作更少）
  bool _stroking = false;
  late final RenderScheduler _scheduler = ref.read(renderSchedulerProvider);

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
    _container;
    _viewport;
  }

  @override
  void dispose() {
    _brushTarget.detach(this);
    _setStroking(false);
    _commitAfterUnmount(widget.tool, disarm: true);
    _penCursor.dispose();
    _cursorAt.dispose();
    super.dispose();
  }

  /// 一笔画到一半（已经认定）控件被卸载、或者同一个 overlay 换了工具——手机上一根手指画着、另一根手指切了工具：
  /// 指针的抬起不会再来，这一笔画到这里为止，提交（与拖滑块途中被卸载同一条规则，§3.5.30 规则 3）。还没认定的、
  /// 还没有放法的（没有落进定义域的点、只读）不提交。这时控件树锁着、不能改 provider：延后一拍，经 [ProviderContainer]
  /// 提交。图已经换了就不提交。污点修复的源点由 `SpotHealResolver` 搜、写回，与这里无关
  ///
  /// [disarm]：控件卸载了（不是换工具）：修饰工具收起来，预览区备好的实时会话放掉
  void _commitAfterUnmount(RetouchToolKind tool, {bool disarm = false}) {
    final sampler = _stroke, confirmed = _strokeConfirmed;
    final placement = _strokePlacement;
    _stroke = null;
    _strokeConfirmed = false;
    _strokePlacement = null;
    if (placement == null && !disarm) return;
    // 现在就把提交用的那一笔做好（之后落笔时的笔刷、缩放可能被下一笔换掉）
    final stroke = placement != null && sampler != null && confirmed && sampler.isNotEmpty
        ? _strokeOf(sampler, sampler.toStrokePoints())
        : null;
    final path = _strokePath, container = _container, viewport = _viewport;
    scheduleMicrotask(() {
      try {
        if (placement != null) {
          if (stroke != null && container.read(documentProvider).path == path) {
            final before = container.read(documentProvider).doc;
            viewport.liveCommit(stroke);
            _commitPlaced(container.read, tool, placement, stroke);
            if (identical(container.read(documentProvider).doc, before)) viewport.liveCancelCommitted();
          } else {
            viewport.liveCancel();
          }
        }
        // 已经有另一个 overlay 接手时不动
        if (disarm) viewport.liveDisarm(this);
      } catch (e) {
        // 容器已经销毁（整个应用在退出）：没有地方可以提交了
        debugPrint('[RetouchOverlay] stroke not committed after unmount: $e');
      }
    });
  }

  /// 把「修饰工具现在指着哪里」报给预览区（它趁空闲把实时会话备好）。build 里调用：变了才报，延后一拍
  /// （build 途中不能改 provider）。仿制取样之后、第一笔之前偏移还没有定（落笔时才定）：报 null，那一笔落笔时现开
  void _arm(LiveBrushIntent? intent) {
    final sig = intent?.placement.key;
    if (sig == _armed) return;
    _armed = sig;
    scheduleMicrotask(() {
      if (mounted) _viewport.liveArm(intent, owner: this);
    });
  }

  /// 采样器里的点 → 这一笔（[points]：涂抹中是采样器的视图，提交时是拷贝）。大小、硬度是落笔时的笔刷设置；
  /// 半径相对输出宽度（÷ 缩放）→ 输出像素 → C 像素，按**第一个点**处的局部尺度
  Stroke _strokeOf(StrokeInputSampler sampler, StrokePoints points) {
    final brush = _strokeBrush!, chain = _strokeChain!;
    final radius = _strokeRadius ??= () {
      final rOut = brush.radius / _strokeZoom * chain.outputSize.width;
      final s = chain.similarityAt(sampler[0])?.scale ?? 1.0;
      return rOut / math.max(s, 1e-9);
    }();
    return Stroke(id: _strokeId!, radius: radius, hardness: brush.hardness, pressure: _strokePressure, points: points);
  }

  /// 到目前为止的这一笔交给预览区（采样器的视图，不拷贝；它每帧只算一次）。显示坐标的点和落笔处笔的直径：
  /// 真实结果出不来的帧里画面画这条折线
  void _feedLive() {
    final sampler = _stroke;
    if (sampler == null || sampler.isEmpty || _strokePlacement == null) return;
    final width = 2 * _strokeBrush!.radius / _strokeZoom * widget.imageDisplaySize.width;
    _viewport.liveUpdate(_strokeOf(sampler, sampler.points), display: sampler.displayOffsets, displayWidth: width);
  }

  /// 走实时会话的一笔提交进文档（[placement] 的 `apply`：与涂抹中每帧的画面同一个）
  static void _commitPlaced(ProviderReader read, RetouchToolKind tool, BrushStrokePlacement placement, Stroke stroke) {
    final docs = read(documentProvider.notifier);
    // 文档拒绝提交（落笔之后变成只读）：对齐偏移、取样点都不动
    if (!docs.canEdit) return;
    final tools = read(retouchToolProvider.notifier);
    // 对齐：取样后的第一笔定下偏移（放法里用的就是它）
    if (tool.needsSource) tools.offsetForStroke(stroke.points[0]);
    docs.apply((d) => placement.apply(d, stroke), labelKeys: placement.labelKeys);
    if (tool.needsSource) tools.strokeEnded(stroke.points[stroke.points.length - 1]);
  }

  @override
  void didUpdateWidget(RetouchOverlay old) {
    super.didUpdateWidget(old);
    // 换了工具（同一个 overlay 复用）：上一支工具画到一半的一笔、取样状态都不带过来
    if (old.tool != widget.tool) {
      _commitAfterUnmount(old.tool);
      // 上一支工具报的不作数了：这一次 build 按新的工具重新报
      _armed = const Object();
      _strokeOffset = null;
      _sampleThis = false;
      _setStroking(false);
    }
  }

  /// 这一笔没有真实结果时的笔迹的颜色
  Color _traceColor() => retouchTraceColor(Theme.of(context).colorScheme.primary);

  ViewTransform _view(GeometryChain chain) => ViewTransform(
    outputSize: chain.sizeOf(GeoSpace.output),
    displaySize: widget.imageDisplaySize,
  );

  /// 笔在 C 里的半径：涂抹中是这一笔的（第一个点处定的，[_strokeOf]），否则按 [at] 处的局部尺度
  double _radiusC(GeometryChain chain, Vec2 at, RetouchBrush brush, double zoom) {
    final r = _stroke != null ? _strokeRadius : null;
    return r ?? brush.radius / zoom * chain.outputSize.width / math.max(chain.similarityAt(at)?.scale ?? 1.0, 1e-9);
  }

  /// 笔在 [at]（显示坐标）时的笔尖；涂抹中是这一笔的。定义域外为 null
  BrushTip? _tipAt(GeometryChain chain, Offset at, double zoom) {
    final c = _toC(chain, at);
    if (c == null) return null;
    final brush = _stroke != null ? _strokeBrush! : _brush;
    return BrushTip.of(chain, _view(chain), c, _radiusC(chain, c, brush, zoom), brush.hardness, display: at);
  }

  /// 光标是取样的十字：按了取样，或者还没有取样
  bool _samples(RetouchToolState st) => widget.tool.needsSource && (st.sampling || st.source == null);

  // ── 手里的画笔（ActiveBrush）──

  RetouchBrush get _brush => ref.read(retouchToolProvider).brushOf(widget.tool);
  void _setBrush(RetouchBrush brush) => ref.read(retouchToolProvider.notifier).setBrush(widget.tool, brush);

  @override
  bool get isUsable => ref.read(documentProvider.notifier).canEdit;
  @override
  double get radius => _brush.radius;
  @override
  double get radiusMin => kRetouchRadiusMin;
  @override
  double get radiusMax => kRetouchRadiusMax;
  @override
  double get hardness => _brush.hardness;
  @override
  void setRadius(double v) => _setBrush(_brush.copyWith(radius: v));
  @override
  void setHardness(double v) => _setBrush(_brush.copyWith(hardness: v));
  @override
  String get sizeText => '${(radius * 1000).toStringAsFixed(0)}‰';
  @override
  String get hardnessText => '${(hardness * 100).toStringAsFixed(0)}%';

  @override
  ({Offset at, bool ring})? get cursor {
    final at = _cursor;
    return at == null ? null : (at: at, ring: !_samples(ref.read(retouchToolProvider)));
  }

  @override
  Listenable get cursorChanges => _cursorAt;

  @override
  BrushTip? tipAt(Offset at) {
    final chain = ref.read(debouncedDocumentProvider)?.chain;
    return chain == null ? null : _tipAt(chain, at, ref.read(zoomScaleProvider));
  }

  void _resizeStart(Offset at) {
    _penCursor.seen(PointerDeviceKind.mouse);
    setState(() {
      _resizing = true;
      _cursor = at;
    });
  }

  void _resizeEnd(Offset? pointer) => setState(() {
    _resizing = false;
    if (_stroke == null) _cursor = pointer;
  });

  Vec2? _toC(GeometryChain chain, Offset d) =>
      chain.toCanonical(_view(chain).displayToOutput(d));

  Offset? _toScreen(GeometryChain chain, Vec2 c) {
    final o = chain.toOutput(c);
    return o == null ? null : _view(chain).outputToDisplay(o);
  }

  /// 指针落下（StrokeInputRegion 的 onStart）：取样，或者一笔从落点开始攒点、马上交给预览区。手指的路程没过拖动阈值
  /// 之前是「待定」（见 [_giveUp]）
  void _begin(GeometryChain chain, PointerDownEvent e) {
    final pos = e.localPosition;
    final st = ref.read(retouchToolProvider);
    ref.read(brushHudProvider.notifier).hide();
    _noSourceAt = null;
    _penCursor.seen(e.kind);
    _downPos = pos;
    _mouseOut = false;
    _sampleThis = _samples(st) || widget.tool.needsSource && ref.read(altHeldProvider);
    if (_sampleThis) {
      setState(() => _cursor = pos);
      return;
    }
    if (widget.tool == RetouchToolKind.history &&
        ref.read(historyPanelProvider).brushSource == null) {
      _noSourceAt = pos;
      return;
    }
    _strokeZoom = ref.read(zoomScaleProvider);
    final sampler = StrokeInputSampler(
      toCanonical: (d) => _toC(chain, d),
      smoother: StrokeSmoother.of(ref.read(strokeSmoothingProvider), _strokeZoom),
    )..add(e);
    _stroke = sampler;
    _strokeConfirmed = false;
    _strokeChain = chain;
    _strokePath = ref.read(documentProvider).path;
    _strokeId = NodeId.generate(NodeId.stroke);
    _strokeBrush = st.brushOf(widget.tool);
    _strokePressure = ref.read(pressureOptionsProvider).mappingFor(
      pen: StrokeInputSampler.isPen(e),
      allowFlow: widget.tool.pressureFlow,
    );
    _strokeRadius = null;
    _strokePlacement = null;
    _strokeOffset = null;
    _cursor = pos;
    _setStroking(true);
    // 落点有原像：这一笔从这里开始。没有的（落在几何定义域之外）：等第一个落进来的点（[_move]）
    if (sampler.isNotEmpty) _startLive();
    setState(() {});
  }

  /// 这一笔有了第一个点（落进几何定义域的第一个点）：它落在哪里现在就定，交给预览区（会话 / 笔迹从这个点开始）。
  /// 只在第一个点上试一次，与从这个点落笔的一笔相同；只读时不开，这一笔什么都不提交
  void _startLive() {
    final sampler = _stroke!;
    final c = sampler.first;
    final intent = ref.read(documentProvider).readOnly
        ? null
        : retouchLiveIntent(ref.read, widget.tool, first: c, traceColor: _traceColor());
    _strokePlacement = intent == null ? null : _viewport.liveStart(intent);
    // 这一笔的源点：对齐之后是这个点 + 对齐偏移，否则是取样点（第一笔由它定下对齐偏移）
    final src = widget.tool.needsSource ? ref.read(retouchToolProvider).sourceFor(c) : null;
    _strokeOffset = src == null ? null : Vec2(src.x - c.x, src.y - c.y);
    _feedLive();
  }

  /// 认定是一笔（点一下也算）。没有历史源的这时才说：手指落下接着变成双指缩放的不说
  void _owned() {
    _strokeConfirmed = true;
    final at = _noSourceAt;
    _noSourceAt = null;
    if (at != null) ref.read(brushHudProvider.notifier).noSource(at);
  }

  /// 每个移动事件一个点（落在几何定义域外的点由采样器丢弃，§3.5.12）；取样时只是光标跟着走
  void _move(PointerMoveEvent e) {
    _cursor = e.localPosition;
    _penCursor.seen(e.kind);
    final sampler = _stroke;
    if (sampler != null && !_sampleThis) {
      final first = sampler.isEmpty;
      sampler.add(e);
      if (sampler.isNotEmpty) first ? _startLive() : _feedLive();
    }
    setState(() {});
  }

  /// 这一下不作数（认定之前第二根手指落下：交给外层缩放；指针被系统取消）：不取样、不提交，撤掉预览区的画面
  void _giveUp() {
    _penCursor.touch();
    _sampleThis = false;
    _noSourceAt = null;
    final live = _strokePlacement != null;
    _stroke = null;
    _strokeConfirmed = false;
    _strokePlacement = null;
    _strokeOffset = null;
    _setStroking(false);
    // 涂抹中的实时画面撤掉，缓存里什么都没有放
    if (live) _viewport.liveCancel();
    if (mounted) setState(() {});
  }

  /// 抬起（已经认定）。取样：点一下（[tap]）取在抬起的位置，拖动取在落点（S8 B1）
  void _end(GeometryChain chain, PointerUpEvent e, {required bool tap}) {
    // 笔抬起之后可能再没有事件（直接离开了感应范围）：从这一刻起计时
    _penCursor.touch();
    // 在看不见照片的地方抬起：圈不留在那里。鼠标已经离开，之后不会再有 onExit
    final out = e.kind == PointerDeviceKind.mouse && _mouseOut;
    if (out || !(Offset.zero & widget.imageDisplaySize).contains(e.localPosition)) _cursor = null;
    if (_sampleThis) {
      _sampleThis = false;
      final pos = tap ? e.localPosition : _downPos;
      if (pos == null) return;
      final c = _toC(chain, pos);
      if (c != null) ref.read(retouchToolProvider.notifier).setSource(c);
      setState(() {});
      return;
    }
    final sampler = _stroke;
    if (sampler != null) {
      // 落点还留在采样器里（压力不可信、又一直没有下一个事件）：现在补上，它就是这一笔的第一个点。平滑的笔尖还没有
      // 跟到指针那里：补到那里
      final first = sampler.isEmpty;
      if (sampler.finish(e.timeStamp)) first ? _startLive() : _feedLive();
    }
    final placement = _strokePlacement;
    _stroke = null;
    _strokeConfirmed = false;
    _strokePlacement = null;
    _strokeOffset = null;
    _setStroking(false);
    // 没有放法：没有落进定义域的点、只读——什么都不提交
    if (placement != null) {
      // 图已经换了：这一笔属于上一张图
      if (sampler == null || sampler.isEmpty || ref.read(documentProvider).path != _strokePath) {
        _viewport.liveCancel();
      } else {
        // 先告诉预览区这一笔定了（它把涂抹中最后的画面按提交后的文档的键放进缓存、换进画面），再提交进文档：
        // 提交后的渲染全部命中，画面不动
        final stroke = _strokeOf(sampler, sampler.toStrokePoints());
        final before = ref.read(documentProvider).doc;
        _viewport.liveCommit(stroke);
        _commitPlaced(ref.read, widget.tool, placement, stroke);
        if (identical(ref.read(documentProvider).doc, before)) _viewport.liveCancelCommitted();
      }
    }
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final doc = ref.watch(debouncedDocumentProvider);
    if (doc == null) return const SizedBox.shrink();
    final readOnly = ref.watch(documentProvider.select((s) => s.readOnly));
    final chain = doc.chain;
    final st = ref.watch(retouchToolProvider);
    final zoom = ref.watch(zoomScaleProvider);
    // 修饰工具现在指着哪里（仿制：对齐之后；历史画笔：选了历史源）：预览区趁空闲把实时会话备好
    ref.watch(historyPanelProvider.select((s) => s.brushSource));
    // 污点修复没有可备的（不开会话，涂抹中只有笔迹）
    _arm(
      readOnly || widget.tool == RetouchToolKind.spotHeal
          ? null
          : retouchLiveIntent(ref.read, widget.tool, traceColor: _traceColor()),
    );
    final radiusScreen = st.brushOf(widget.tool).radius / zoom * widget.imageDisplaySize.width;
    // 取样点：只有仿制 / 修复有（切到污点修复、历史画笔时不显示）；对齐之后跟着光标走（不按下时
    // 也显示），否则停在取样处。涂抹中是「光标的 C 坐标 + 这一笔的偏移」（取样后的第一笔对齐偏移还没有写进状态），
    // 平滑时按笔尖的 C 坐标（有了偏移就一定有点）：都在 C 里加、再映回屏幕
    final cursor = _cursor;
    final cursorC = cursor == null ? null : _toC(chain, cursor);
    final stroke = _stroke;
    final strokeOffset = stroke != null ? _strokeOffset : null;
    final from = strokeOffset != null && stroke!.smoother != null ? stroke.last : cursorC;
    final srcMark = !widget.tool.needsSource
        ? null
        : strokeOffset != null
        ? (from == null ? null : Vec2(from.x + strokeOffset.x, from.y + strokeOffset.y))
        : st.sourceFor(cursorC);
    final srcScreen = srcMark == null ? null : _toScreen(chain, srcMark);
    // 光标、取样处的笔尖（透视、镜头校正下是真实的形状）：取样处与落笔处在 C 里一样大
    final brush = _stroke != null ? _strokeBrush! : st.brushOf(widget.tool);
    final rC = stroke != null && _strokeRadius != null
        ? _strokeRadius
        : cursorC == null
        ? null
        : _radiusC(chain, cursorC, brush, zoom);
    final tip = cursor == null ? null : _tipAt(chain, cursor, zoom);
    final srcTip = srcMark == null || rC == null ? null : BrushTip.of(chain, _view(chain), srcMark, rC, 1.0);

    final painter = CustomPaint(
      size: widget.imageDisplaySize,
      // 涂抹中的这一笔由预览区画（真实结果，或者笔迹）：这里只有光标和取样点
      painter: RetouchOverlayPainter(
        radius: radiusScreen,
        tip: tip,
        sourceTip: srcTip,
        cursor: _cursor,
        leash: tip == null ? null : brushLeashEnd(stroke, cursor, 1 / zoom),
        source: srcScreen,
        sampling: _samples(st),
        primary: Theme.of(context).colorScheme.primary,
        markScale: 1 / zoom,
      ),
    );
    // 只读时不接受输入；一笔还在画的时候先不换（等它结束，提交时只读会拒绝）
    if (readOnly && _stroke == null && !_sampleThis) {
      _resizing = false;
      return IgnorePointer(child: painter);
    }

    return MouseRegion(
      // 鼠标和笔的悬停都到这里；笔离开时没有 onExit（见 [PenCursorExpiry]）
      onHover: (e) {
        if (_resizing) return;
        _penCursor.seen(e.kind);
        setState(() => _cursor = e.localPosition);
      },
      onEnter: (_) => _mouseOut = false,
      onExit: (_) {
        _mouseOut = true;
        if (_stroke == null && !_resizing) setState(() => _cursor = null);
      },
      child: BrushResizeRegion(
        displayWidth: widget.imageDisplaySize.width,
        onStart: _resizeStart,
        onEnd: _resizeEnd,
        // 阶段 7a：点从落下那一刻起逐个事件攒，不等拖动阈值（落点就是笔画的第一个点）；归属由识别器定——手写笔落下
        // 即画，手指 / 鼠标过了阈值或点一下才认定，认定之前第二根手指落下就放弃（交给缩放），认定之后落下的手指不起作用。
        // 取样（没有源点、取样按钮、Alt）也走这里：点一下取在抬起处，拖动取在落点
        // 触控笔模式：手指不画、不取样，留给预览区平移、缩放；笔、鼠标照常
        child: StrokeInputRegion(
          penOnly: ref.watch(stylusModeProvider.select((s) => s.enabled)),
          onStart: (e) => _begin(chain, e),
          onPoint: _move,
          onConfirmed: _owned,
          onEnd: (e, {required tap}) => _end(chain, e, tap: tap),
          onGiveUp: _giveUp,
          // 被系统取消、在等是不是离开应用：这期间被卸载的话不提交
          onSuspended: () => _strokeConfirmed = false,
          child: painter,
        ),
      ),
    );
  }
}

/// 修饰工具 [tool] 现在画一笔会落在哪里（阶段 7c）：仿制、历史画笔（涂抹中逐帧出真实结果）、修复（不逐帧：
/// `LiveBrushIntent.lags`，先出笔迹，结果算完一次换一次）、污点修复（`LiveBrushIntent.traceOnly`：不开会话，涂抹中
/// 和源点搜到之前只有笔迹；提交的是没有源点的一笔）。为 null 的：仿制 / 修复还没有取样；取样之后的第一笔还没有
/// 落下（[first] 为 null，偏移要到落笔时才定：源 − 落点）；历史画笔没有选历史源。
///
/// 放法（`BrushStrokePlacement`，[local] 为 null）的 `apply` 把一笔包成修饰笔画追加到最后一个修饰层——取样偏移 /
/// 快照、没有修饰层时新建的那一层的 id 都在这里定好，所以涂抹中每帧的画面与提交的是同一份文档。[first]：这一笔的
/// 第一个点（C 坐标）
///
/// [traceColor]：真实结果出不来的帧里这一笔的笔迹的颜色（[retouchTraceColor]）
LiveBrushIntent? retouchLiveIntent(ProviderReader read, RetouchToolKind tool, {Vec2? first, Color? traceColor}) {
  final version = retouchToolById(tool.toolId)?.version;
  if (version == null) return null;
  final ToolData data;
  final Object key;
  HistoryBrushSource? snap;
  var reach = 0.0;
  switch (tool) {
    case RetouchToolKind.clone || RetouchToolKind.heal:
      final st = read(retouchToolProvider);
      final src = st.source;
      final o = st.alignedOffset ?? (src == null || first == null ? null : Vec2(src.x - first.x, src.y - first.y));
      if (o == null) return null;
      data = OffsetToolData(o);
      if (tool == RetouchToolKind.heal) {
        // 修复的膜要读笔画外面一圈：检查点备在各个目标读的那一块外扩「笔的半径 + 外圈」的范围上。笔的大小到第一个
        // 点才定（那里的局部尺度）：这里按画面中心的尺度估，向上取到 16 的整倍数（缩放、笔的大小变一点不用重备）
        final doc = read(documentProvider).doc;
        if (doc == null) return null;
        final chain = doc.chain;
        final at = first ?? Vec2(doc.source.width / 2, doc.source.height / 2);
        final scale = chain.similarityAt(at)?.scale ?? 1.0;
        final r = st.brushOf(tool).radius / read(zoomScaleProvider) * chain.outputSize.width / math.max(scale, 1e-9);
        reach = ((r + healHaloForRadius(r)) / 16).ceil() * 16.0;
      }
      key = ('retouch', tool.toolId, o.x, o.y, reach);
    case RetouchToolKind.history:
      snap = read(historyPanelProvider).brushSource;
      if (snap == null) return null;
      data = HistoryToolData(snapshotId: snap.snapshotId);
      key = ('retouch', tool.toolId, snap);
    case RetouchToolKind.spotHeal:
      // 源点松手之后才搜（`SpotHealResolver`）：提交的是没有源点的一笔，涂抹中、搜到之前画面上是它的笔迹
      data = SpotHealData.pending;
      key = ('retouch', tool.toolId);
  }
  final source = snap;
  final layerId = NodeId.generate(NodeId.retouchLayer);
  return LiveBrushIntent(
    BrushStrokePlacement(
      local: null,
      labelKeys: [tool.titleKey],
      key: key,
      apply: (d, stroke) {
        // 历史记录画笔：第一次用这个源时快照与这一笔一起写进文档
        final next = source?.writeInto(d) ?? d;
        return next.appendRetouchStroke(
          RetouchStroke(stroke: stroke, toolId: tool.toolId, toolVersion: version, data: data),
          newLayerId: layerId,
        );
      },
    ),
    traceColor: traceColor,
    // 修复：结果依赖整笔的边界，不逐帧——先出笔迹，结果算完一次换一次
    lags: tool == RetouchToolKind.heal,
    retouchReach: reach,
    traceOnly: tool == RetouchToolKind.spotHeal,
  );
}

/// 修饰工具的笔迹（预览区的 `LiveTraceLayer` 画的）的颜色：主题色 [primary]、25% 不透明度——原来这个 overlay
/// 自己画的范围示意用的那一种。不用蒙版提示的红色：红色在这个应用里的意思是蒙版
Color retouchTraceColor(Color primary) => primary.withValues(alpha: 0.25);

/// 修饰工具 overlay 的画面：光标、取样点（字段公开给测试看）。涂抹中的这一笔由预览区画（`LiveTraceLayer` 和实时会话）
class RetouchOverlayPainter extends CustomPainter {
  final double radius;

  /// 光标处、取样处的笔尖（[BrushTip]）；在定义域外时为 null，光标不画圈、取样处按 [radius] 画圆
  final BrushTip? tip;
  final BrushTip? sourceTip;
  final Offset? cursor;

  /// 平滑的笔尖落在光标后面时它的位置：从圈心连一条线过去（[brushLeashEnd]）；圈不画时线也不画
  final Offset? leash;
  final Offset? source;
  final bool sampling;
  final Color primary;

  /// 屏幕上 1 个逻辑像素在 overlay 本地坐标里有多长（= 1 / 缩放）。overlay 在 `InteractiveViewer` 里面：标记的线宽、
  /// 十字的臂长乘上它，在屏幕上才是固定的大小（原来是本地坐标里的固定值，放大 8 倍就是 8 倍）。[radius] 代表笔的
  /// 大小，不乘
  final double markScale;

  RetouchOverlayPainter({
    required this.radius,
    this.tip,
    this.sourceTip,
    required this.cursor,
    this.leash,
    required this.source,
    required this.sampling,
    required this.primary,
    this.markScale = 1,
  });

  @override
  void paint(Canvas canvas, Size size) => _paintCursor(canvas);

  void _paintCursor(Canvas canvas) {
    final k = markScale;
    final cur = cursor;
    if (cur != null) {
      if (sampling) {
        _crosshair(canvas, cur, primary);
      } else {
        final t = tip;
        if (t != null) {
          t.paint(canvas, markScale: k);
          final end = leash;
          if (end != null) drawBrushLeash(canvas, t.at, end, scale: k);
        }
      }
    }
    final s = source;
    if (s != null) {
      _crosshair(canvas, s, Colors.white);
      final edge = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1 * k
        ..color = Colors.white70;
      final st = sourceTip;
      final outer = st?.outer;
      if (outer != null) {
        canvas.drawPath(outer, edge);
      } else {
        canvas.drawCircle(s, st?.circle ?? radius, edge);
      }
    }
  }

  /// 十字：臂长 8、线宽 1.5 个屏幕像素（[markScale]）
  void _crosshair(Canvas canvas, Offset c, Color color) {
    final arm = 8 * markScale;
    final p = Paint()
      ..strokeWidth = 1.5 * markScale
      ..color = color;
    canvas.drawLine(c - Offset(arm, 0), c + Offset(arm, 0), p);
    canvas.drawLine(c - Offset(0, arm), c + Offset(0, arm), p);
  }

  @override
  bool shouldRepaint(RetouchOverlayPainter old) => true;
}
