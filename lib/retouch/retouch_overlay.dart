import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/document/document.dart';
import '../core/geometry/geometry_chain.dart';
import '../core/geometry/vec.dart';
import '../core/geometry/view_transform.dart';
import '../core/registry/registry.dart';
import '../input/pen_cursor_expiry.dart';
import '../input/stroke_gestures.dart';
import '../input/stroke_input_sampler.dart';
import '../render/graph/v2/doc_executor.dart';
import '../render/raster/live_stroke_raster.dart';
import '../state/providers.dart';
import 'retouch_runtime.dart' show healHaloForRadius;
import 'retouch_tool_state.dart';

/// 修饰工具的 overlay（5c，从 `lib/brushes` 的各画笔 overlay 迁来）：取样、涂抹，一笔提交成文档里的
/// 一条修饰笔画（C 坐标，§3.1.4）。渲染由新管线完成（修饰层在 develop 之前、几何之前，§3.1.8）。
///
/// 仿制 / 修复按 PS 默认的「对齐」取样：取样后的第一笔定下源与目标的偏移，之后每一笔都按这个偏移
/// 取样，取样点跟着光标走；重新取样（Alt + 点击 / 「取样」按钮）后重新定偏移。
///
/// **仿制、历史画笔**（阶段 7c）涂抹中的画面就是真实结果：这一笔从落下起逐点交给预览区的实时会话
/// （`ViewportRenderNotifier.liveStart` / `liveUpdate` / `liveCommit` / `liveCancel`，与局部画笔同一套），松手时
/// 它把最后的画面晋升进缓存，画面不动；真实结果出不来的帧里预览区画这一笔的笔迹。这里只画光标和取样点。
/// 这一笔放进文档的哪里（工具、取样偏移 / 快照、要新建的层的 id）落笔时就定（[retouchPlacement]），涂抹中每帧的
/// 画面和提交用同一个；笔的大小按第一个点处的局部尺度（原来按整笔中点处的：那要等画完才知道）。
///
/// **修复、污点修复**仍是示意：笔迹范围；修复另外从当前显示的输出图按偏移取内容（硬边近似，几何是相似变换
/// 时位置准确）。松手后等包含这一笔的画面出来再清掉——**每一笔各等各的**（[_waiting]）：快速连画几笔时，
/// 前面几笔的示意一直留到渲染结果把它们换掉，笔画按画的顺序出现（原来只留最后一笔的示意，前面的要等全部
/// 渲染完才再出现）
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

class _RetouchOverlayState extends ConsumerState<RetouchOverlay> {
  /// 正在画的一笔（阶段 7a）：从指针落下那一刻起，点由采样器攒着（C 坐标用来提交，显示坐标画示意）。
  /// 还没认定是一笔（[_strokeConfirmed] 为 false）时也在；放弃时整个丢掉
  StrokeInputSampler? _stroke;
  bool _strokeConfirmed = false;

  /// 这一笔开始时的几何、是哪张图：提交用（控件在一笔中途被卸载时也靠它们）
  GeometryChain? _strokeChain;
  String? _strokePath;

  /// 仿制、历史画笔：这一笔的放法（[retouchPlacement]，预览区落笔时给的那一个）——不为 null 时涂抹中的画面由预览区
  /// 的实时会话出，这里不画示意；这一笔的 id、落笔时的笔刷和缩放、按第一个点定下来的半径（C 像素）
  BrushStrokePlacement? _strokePlacement;
  NodeId? _strokeId;
  RetouchBrush? _strokeBrush;
  double _strokeZoom = 1.0;
  double? _strokeRadius;

  late final ViewportRenderNotifier _viewport = ref.read(viewportRenderProvider.notifier);

  /// 上一次报给预览区的「修饰工具现在指着哪里」（放法的 key；没有可画的地方时为 null）
  Object? _armed;

  /// 最近一次 build 看到的缩放（dispose 里不能 `ref.read`）
  double _zoomSeen = 1.0;

  Offset? _cursor;

  /// 光标是笔的事件带来的时，一阵子没有新的笔事件就收起来（笔离开感应范围没有事件；笔还按着时不收）
  late final PenCursorExpiry _penCursor = PenCursorExpiry(() {
    if (mounted && _stroke == null && !_sampleThis && _cursor != null) setState(() => _cursor = null);
  });
  bool _sampleThis = false;

  /// 这次交互的落点（拖动时在落点取样，S8 B1）
  Offset? _downPos;

  /// 涂抹开始时源点相对落点的偏移（显示坐标）：只有旧的内容示意还在用。取样点的十字不按它画（见 [_strokeOffset]）
  Offset? _previewOffset;

  /// 正在画的这一笔的取样偏移（源 − 目标，C 像素）：对齐之后的那一个；取样后的第一笔是「取样点 − 落点」。涂抹中
  /// 取样点的十字画在「光标的 C 坐标 + 它」映回屏幕的位置——偏移是存在 C 里的，有透视 / 镜头校正时屏幕上的
  /// 偏移随位置变，按落笔时的屏幕偏移画的话十字指的不是真正取样的地方，松手时会跳一下
  Vec2? _strokeOffset;

  /// 已提交、还在等管线出图的笔画示意（按画的顺序）
  final _waiting = <_WaitingStroke>[];

  /// 涂抹中这一笔的覆盖率（统一光栅化器，连续折线、与最终相同的笔尖衰减）。一笔提交之后它跟着那一笔的示意
  /// 留在 [_waiting] 里（最后几个点的光栅化可能还没回来），下一笔用新的
  late LiveStrokeRaster _live = _newLive();

  LiveStrokeRaster _newLive() => LiveStrokeRaster(
    onChanged: () {
      if (mounted) setState(() {});
    },
  );

  /// 正在画一笔（告诉调度器：预加载让路、重的渲染积在 GPU 上的工作更少）
  bool _stroking = false;
  late final RenderScheduler _scheduler = ref.read(renderSchedulerProvider);

  void _setStroking(bool v) {
    if (_stroking == v) return;
    _stroking = v;
    v ? _scheduler.interactionBegan() : _scheduler.interactionEnded();
  }

  void _clearWaiting() {
    for (final w in _waiting) {
      w.live.dispose();
    }
    _waiting.clear();
  }

  /// 控件卸载之后还要用的：画到一半被卸载时把这一笔提交进去（[_commitAfterUnmount]）
  late final ProviderContainer _container = ProviderScope.containerOf(context, listen: false);

  @override
  void initState() {
    super.initState();
    _scheduler; // dispose 里不能再 ref.read：先取好
    _container;
    _viewport;
  }

  @override
  void dispose() {
    _setStroking(false);
    _commitAfterUnmount(widget.tool, disarm: true);
    _penCursor.dispose();
    _live.dispose();
    _clearWaiting();
    super.dispose();
  }

  /// 一笔画到一半（已经认定）控件被卸载、或者同一个 overlay 换了工具——手机上一根手指画着、另一根手指切了工具：
  /// 指针的抬起不会再来，这一笔画到这里为止，提交（与拖滑块途中被卸载同一条规则，§3.5.30 规则 3）。还没认定的不算。
  /// 这时控件树锁着、不能改 provider：延后一拍，经 [ProviderContainer] 提交。图已经换了就不提交。
  /// 污点修复的源点这里不写回（这一笔留着未选定，渲染时自己搜；写回的规则在 7c）
  ///
  /// [disarm]：控件卸载了（不是换工具）：修饰工具收起来，预览区备好的实时会话放掉
  void _commitAfterUnmount(RetouchToolKind tool, {bool disarm = false}) {
    final sampler = _stroke, chain = _strokeChain, confirmed = _strokeConfirmed;
    final placement = _strokePlacement;
    _stroke = null;
    _strokeConfirmed = false;
    _strokePlacement = null;
    final commit = sampler != null && confirmed && sampler.length > 0 && chain != null;
    if (!commit && placement == null && !disarm) return;
    // 走实时会话的一笔：现在就把提交用的那一笔做好（之后落笔时的笔刷、缩放可能被下一笔换掉）
    final stroke = commit && placement != null ? _strokeOf(sampler, sampler.toStrokePoints()) : null;
    final path = _strokePath, container = _container, zoom = _zoomSeen, viewport = _viewport;
    scheduleMicrotask(() {
      try {
        final same = container.read(documentProvider).path == path;
        if (placement != null) {
          if (stroke != null && same) {
            final before = container.read(documentProvider).doc;
            viewport.liveCommit(stroke);
            _commitPlaced(container.read, tool, placement, stroke);
            if (identical(container.read(documentProvider).doc, before)) viewport.liveCancelCommitted();
          } else {
            viewport.liveCancel();
          }
        } else if (commit && same) {
          _commit(container.read, tool, chain, sampler, zoom);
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
    return Stroke(id: _strokeId!, radius: radius, hardness: brush.hardness, points: points);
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
    final tools = read(retouchToolProvider.notifier);
    // 对齐：取样后的第一笔定下偏移（放法里用的就是它）
    if (tool.needsSource) tools.offsetForStroke(stroke.points[0]);
    read(documentProvider.notifier).apply((d) => placement.apply(d, stroke), labelKeys: placement.labelKeys);
    if (tool.needsSource) tools.strokeEnded(stroke.points[stroke.points.length - 1]);
  }

  @override
  void didUpdateWidget(RetouchOverlay old) {
    super.didUpdateWidget(old);
    // 换了工具（同一个 overlay 复用）：上一支工具的笔迹示意、取样状态都不带过来
    if (old.tool != widget.tool) {
      _commitAfterUnmount(old.tool);
      // 上一支工具报的不作数了：这一次 build 按新的工具重新报
      _armed = const Object();
      _clearWaiting();
      _previewOffset = null;
      _strokeOffset = null;
      _sampleThis = false;
      _live.clear();
      _setStroking(false);
    }
  }

  /// 显示坐标里的笔刷半径（相对输出宽度 ÷ 缩放）
  double _radiusScreen() =>
      ref.read(retouchToolProvider).brushOf(widget.tool).radius /
      ref.read(zoomScaleProvider) *
      widget.imageDisplaySize.width;

  void _updateLive() {
    final sampler = _stroke;
    final shaders = ref.read(shaderRegistryProvider).value;
    if (sampler == null || sampler.isEmpty || shaders == null) return;
    _live.update(
      shaders,
      // 采样器的视图：不拷贝点列
      sampler.displayPoints,
      pointBounds: sampler.displayBounds,
      radius: _radiusScreen(),
      hardness: ref.read(retouchToolProvider).brushOf(widget.tool).hardness,
      pixelsPerUnit: ref.read(zoomScaleProvider) * MediaQuery.devicePixelRatioOf(context),
    );
  }

  /// 走实时会话的一笔没有真实结果时的笔迹的颜色
  Color _traceColor() => retouchTraceColor(Theme.of(context).colorScheme.primary);

  ViewTransform _view(GeometryChain chain) => ViewTransform(
    outputSize: chain.sizeOf(GeoSpace.output),
    displaySize: widget.imageDisplaySize,
  );

  Vec2? _toC(GeometryChain chain, Offset d) =>
      chain.toCanonical(_view(chain).displayToOutput(d));

  Offset? _toScreen(GeometryChain chain, Vec2 c) {
    final o = chain.toOutput(c);
    return o == null ? null : _view(chain).outputToDisplay(o);
  }

  bool get _altPressed =>
      HardwareKeyboard.instance.isAltPressed ||
      HardwareKeyboard.instance.logicalKeysPressed.contains(LogicalKeyboardKey.altLeft);

  /// 指针落下（StrokeInputRegion 的 onStart）：取样，或者一笔从落点开始攒点、马上显示。手指的路程没过拖动阈值
  /// 之前是「待定」（见 [_giveUp]）
  void _begin(GeometryChain chain, PointerDownEvent e) {
    final pos = e.localPosition;
    final st = ref.read(retouchToolProvider);
    _penCursor.seen(e.kind);
    _downPos = pos;
    _sampleThis = widget.tool.needsSource && (st.sampling || _altPressed || st.source == null);
    if (_sampleThis) {
      setState(() => _cursor = pos);
      return;
    }
    if (widget.tool == RetouchToolKind.history &&
        ref.read(historyPanelProvider).brushSource == null) {
      return; // 没有历史源：面板上有提示
    }
    final sampler = StrokeInputSampler(toCanonical: (d) => _toC(chain, d))..add(e);
    _stroke = sampler;
    _strokeConfirmed = false;
    _strokeChain = chain;
    _strokePath = ref.read(documentProvider).path;
    final c = sampler.isEmpty ? null : sampler.first;
    _strokeId = NodeId.generate(NodeId.stroke);
    _strokeBrush = st.brushOf(widget.tool);
    _strokeZoom = ref.read(zoomScaleProvider);
    _strokeRadius = null;
    // 仿制、历史画笔：这一笔会落在哪里现在就定，预览区按它出涂抹中的真实结果。落点在几何的定义域之外（没有第一个
    // 点）、只读时不走这条路
    final intent = c == null || ref.read(documentProvider).readOnly
        ? null
        : retouchLiveIntent(ref.read, widget.tool, first: c, traceColor: _traceColor());
    _strokePlacement = intent == null ? null : _viewport.liveStart(intent);
    _cursor = pos;
    // 这一笔的源点：对齐之后是落点 + 对齐偏移，否则是取样点（第一笔由它定下对齐偏移）
    final src = c == null ? null : st.sourceFor(c);
    if (widget.tool.needsSource && c != null && src != null) {
      final s = _toScreen(chain, src);
      _previewOffset = s == null ? null : s - pos;
      _strokeOffset = Vec2(src.x - c.x, src.y - c.y);
    } else {
      _previewOffset = null;
      _strokeOffset = null;
    }
    _live.clear();
    _setStroking(true);
    _strokePlacement != null ? _feedLive() : _updateLive();
    setState(() {});
  }

  /// 每个移动事件一个点（落在几何定义域外的点由采样器丢弃，§3.5.12）；取样时只是光标跟着走
  void _move(PointerMoveEvent e) {
    _cursor = e.localPosition;
    _penCursor.seen(e.kind);
    final sampler = _stroke;
    if (sampler != null && !_sampleThis) {
      sampler.add(e);
      _strokePlacement != null ? _feedLive() : _updateLive();
    }
    setState(() {});
  }

  /// 这一下不作数（认定之前第二根手指落下：交给外层缩放；指针被系统取消）：不取样、不提交，撤掉示意
  void _giveUp() {
    _penCursor.touch();
    _sampleThis = false;
    final live = _strokePlacement != null;
    _stroke = null;
    _strokeConfirmed = false;
    _strokePlacement = null;
    _previewOffset = null;
    _strokeOffset = null;
    _setStroking(false);
    _live.clear();
    // 涂抹中的实时画面撤掉，缓存里什么都没有放
    if (live) _viewport.liveCancel();
    if (mounted) setState(() {});
  }

  /// 抬起（已经认定）。取样：点一下取在抬起的位置 [tapPos]，拖动取在落点（S8 B1）
  void _end(GeometryChain chain, Offset? tapPos) {
    // 笔抬起之后可能再没有事件（直接离开了感应范围）：从这一刻起计时
    _penCursor.touch();
    if (_sampleThis) {
      _sampleThis = false;
      final pos = tapPos ?? _downPos;
      if (pos == null) return;
      final c = _toC(chain, pos);
      if (c != null) ref.read(retouchToolProvider.notifier).setSource(c);
      setState(() {});
      return;
    }
    final sampler = _stroke;
    final strokeChain = _strokeChain;
    final placement = _strokePlacement;
    _stroke = null;
    _strokeConfirmed = false;
    _strokePlacement = null;
    _strokeOffset = null;
    _setStroking(false);
    if (placement != null) {
      // 仿制、历史画笔：先告诉预览区这一笔定了（它把涂抹中最后的画面按提交后的文档的键放进缓存、换进画面），
      // 再提交进文档：提交后的渲染全部命中，画面不动
      _previewOffset = null;
      if (sampler == null || sampler.isEmpty) {
        _viewport.liveCancel();
      } else {
        final stroke = _strokeOf(sampler, sampler.toStrokePoints());
        final before = ref.read(documentProvider).doc;
        _viewport.liveCommit(stroke);
        _commitPlaced(ref.read, widget.tool, placement, stroke);
        if (identical(ref.read(documentProvider).doc, before)) _viewport.liveCancelCommitted();
      }
      setState(() {});
      return;
    }
    if (sampler == null || sampler.isEmpty || strokeChain == null) {
      _live.clear();
      setState(() {});
      return;
    }
    final screen = sampler.displayOffsets;
    final before = ref.read(documentProvider).doc;
    final committed = _commit(ref.read, widget.tool, strokeChain, sampler, ref.read(zoomScaleProvider));
    if (committed != null && widget.tool == RetouchToolKind.spotHeal) _resolveSpotHeal(committed);
    final after = ref.read(documentProvider).doc;
    if (after == null || identical(after, before)) {
      // 没有提交成（没有源、没有历史快照）：没有要等的画面
      _live.clear();
      setState(() {});
      return;
    }
    setState(() {
      // 这一笔的示意连同它的覆盖率留着，等包含它的画面出来；下一笔用新的光栅化器
      _waiting.add(
        _WaitingStroke(
          points: screen,
          live: _live,
          radius: _radiusScreen(),
          contentOffset: _previewOffset,
          doc: after,
        ),
      );
      _live = _newLive();
    });
  }

  /// 把采样器里的这一笔提交成文档里的一条修饰笔画；返回它的 id（没有提交成——没有源、没有历史快照——时为 null）。
  /// 点带着事件的时间差和（手写笔的）原始压力；压力映射是 none（7f 才有选项），同样的点渲染出来与原来逐位相同。
  ///
  /// [read] 是控件的 `ref.read`，或者控件卸载之后的 `ProviderContainer.read`（[_commitAfterUnmount]）：
  /// 这个函数不碰控件自己的状态
  static NodeId? _commit(
    ProviderReader read,
    RetouchToolKind tool,
    GeometryChain chain,
    StrokeInputSampler sampler,
    double zoom,
  ) {
    final st = read(retouchToolProvider);
    final brush = st.brushOf(tool);
    final rOut = brush.radius / zoom * chain.outputSize.width;
    final mid = sampler[sampler.length ~/ 2];
    final scale = chain.similarityAt(mid)?.scale ?? 1.0;
    final stroke = Stroke(
      id: NodeId.generate(NodeId.stroke),
      radius: rOut / math.max(scale, 1e-9),
      hardness: brush.hardness,
      points: sampler.toStrokePoints(),
    );
    final first = sampler.first;
    ToolData data;
    HistoryBrushSource? snap;
    switch (tool) {
      case RetouchToolKind.clone || RetouchToolKind.heal:
        // 对齐：取样后的第一笔定下偏移，之后每一笔都用它
        final o = read(retouchToolProvider.notifier).offsetForStroke(first);
        if (o == null) return null;
        data = OffsetToolData(o);
      case RetouchToolKind.spotHeal:
        data = SpotHealData.pending;
      case RetouchToolKind.history:
        snap = read(historyPanelProvider).brushSource;
        if (snap == null) return null;
        data = HistoryToolData(snapshotId: snap.snapshotId);
    }
    final rs = RetouchStroke(
      stroke: stroke,
      toolId: tool.toolId,
      toolVersion: retouchToolById(tool.toolId)!.version,
      data: data,
    );
    final docs = read(documentProvider.notifier);
    final before = read(documentProvider).doc;
    docs.apply((d) {
      var next = d;
      // 历史画笔：第一次用这个源时把快照写进文档（§3.5.2；与这一笔是同一次编辑）
      if (snap != null && !d.snapshots.containsKey(snap.snapshotId)) {
        next = next.withSnapshot(snap.snapshotId, snap.snapshot);
      }
      return next.appendRetouchStroke(rs);
    }, labelKeys: [tool.titleKey]);
    if (tool.needsSource) read(retouchToolProvider.notifier).strokeEnded(sampler.last);
    // 只读、没有文档时 apply 什么都不做
    return identical(read(documentProvider).doc, before) ? null : rs.id;
  }

  /// 污点修复：提交后在这一笔下面的内容上选定源点，写回同一条历史（§3.1.8 resolveOnCommit，
  /// §3.5.12「5c 提交时写回」）。以后渲染不再搜索，结果与去马赛克质量无关
  Future<void> _resolveSpotHeal(NodeId strokeId) async {
    final doc = ref.read(documentProvider).doc;
    final shaders = ref.read(shaderRegistryProvider).value;
    final image = ref.read(imageNotifierProvider).value;
    if (doc == null || shaders == null || image == null) return;
    try {
      final resolved = await DocRenderExecutor(shaders).resolvePendingSpotHeals(
        doc,
        CanonicalSource(image.uiImage, doc.source),
      );
      RetouchStroke? found;
      for (final s in resolved.retouchStrokes) {
        if (s.id == strokeId) found = s;
      }
      final f = found;
      if (f == null || !mounted) return;
      ref.read(documentProvider.notifier).amend(
        (d) => d.replaceRetouchStroke(strokeId, f),
      );
    } catch (e) {
      debugPrint('[RetouchOverlay] spot heal resolve failed: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final doc = ref.watch(debouncedDocumentProvider);
    if (doc == null) return const SizedBox.shrink();
    final readOnly = ref.watch(documentProvider.select((s) => s.readOnly));
    final chain = doc.chain;
    final st = ref.watch(retouchToolProvider);
    final zoom = ref.watch(zoomScaleProvider);
    final preview = ref.watch(developOutputProvider);
    // 包含某一笔的画面出来了：清掉它的示意。「画面」是真正看得见的那一层（`ViewportRenderState.shownDoc`）：
    // 放大之后是盖在上面的 tile（旧的留到新的一批就绪才换，这期间示意留着，不然这一笔会消失一下再出现）
    final shown = ref.watch(viewportRenderProvider.select((s) => s.shownDoc));
    if (shown != null && _waiting.isNotEmpty) {
      _waiting.removeWhere((w) {
        if (shown.revision < w.doc.revision) return false;
        w.live.dispose();
        return true;
      });
    }
    _zoomSeen = zoom;
    // 修饰工具现在指着哪里（仿制：对齐之后；历史画笔：选了历史源）：预览区趁空闲把实时会话备好
    ref.watch(historyPanelProvider.select((s) => s.brushSource?.snapshotId));
    _arm(readOnly ? null : retouchLiveIntent(ref.read, widget.tool, traceColor: _traceColor()));
    final radiusScreen = st.brushOf(widget.tool).radius / zoom * widget.imageDisplaySize.width;
    final src = st.source;
    // 取样点：只有仿制 / 修复有（切到污点修复、历史画笔时不显示）；对齐之后跟着光标走（不按下时
    // 也显示），否则停在取样处。涂抹中是「光标的 C 坐标 + 这一笔的偏移」（取样后的第一笔对齐偏移还没有写进状态）：
    // 都在 C 里加、再映回屏幕
    final cursor = _cursor;
    final cursorC = cursor == null ? null : _toC(chain, cursor);
    final strokeOffset = _stroke != null ? _strokeOffset : null;
    final srcMark = !widget.tool.needsSource
        ? null
        : strokeOffset != null
        ? (cursorC == null ? null : Vec2(cursorC.x + strokeOffset.x, cursorC.y + strokeOffset.y))
        : st.sourceFor(cursorC);
    final srcScreen = srcMark == null ? null : _toScreen(chain, srcMark);

    final painter = CustomPaint(
      size: widget.imageDisplaySize,
      painter: RetouchOverlayPainter(
        waiting: [
          for (final w in _waiting)
            RetouchStrokeHint(
              points: w.points,
              coverage: w.live.image,
              coverageRect: w.live.rect,
              radius: w.radius,
              contentOffset: w.contentOffset,
            ),
        ],
        // 采样器的视图（不拷贝）。走实时会话的一笔不画示意：画面上是真实结果（或者预览区画的笔迹）
        stroke: _strokePlacement != null ? null : _stroke?.displayOffsets,
        coverage: _live.image,
        coverageRect: _live.rect,
        radius: radiusScreen,
        cursor: _cursor,
        source: srcScreen,
        sampling: widget.tool.needsSource && (st.sampling || src == null),
        content: widget.tool.needsSource ? preview : null,
        contentOffset: _previewOffset,
        primary: Theme.of(context).colorScheme.primary,
        markScale: 1 / zoom,
      ),
    );
    // 只读时不接受输入；一笔还在画的时候先不换（等它结束，提交时只读会拒绝）
    if (readOnly && _stroke == null && !_sampleThis) return IgnorePointer(child: painter);

    return MouseRegion(
      // 鼠标和笔的悬停都到这里；笔离开时没有 onExit（见 [PenCursorExpiry]）
      onHover: (e) {
        _penCursor.seen(e.kind);
        setState(() => _cursor = e.localPosition);
      },
      onExit: (_) {
        if (_stroke == null) setState(() => _cursor = null);
      },
      // 阶段 7a：点从落下那一刻起逐个事件攒，不等拖动阈值（落点就是笔画的第一个点）；归属由识别器定——手写笔落下
      // 即画，手指 / 鼠标过了阈值或点一下才认定，认定之前第二根手指落下就放弃（交给缩放），认定之后落下的手指不起作用。
      // 取样（没有源点、取样按钮、Alt）也走这里：点一下取在抬起处，拖动取在落点
      child: StrokeInputRegion(
        onStart: (e) => _begin(chain, e),
        onPoint: _move,
        onConfirmed: () => _strokeConfirmed = true,
        onEnd: (e, {required tap}) => _end(chain, tap ? e.localPosition : null),
        onGiveUp: _giveUp,
        child: painter,
      ),
    );
  }
}

/// 修饰工具 [tool] 现在画一笔会落在哪里（阶段 7c）：只有涂抹中出真实结果的工具有——仿制、历史画笔（逐帧）、修复
/// （不逐帧：`LiveBrushIntent.lags`，先出笔迹，结果算完一次换一次）；污点修复为 null（源点松手之后才搜）。也是
/// null 的：仿制 / 修复还没有取样；取样之后的第一笔还没有落下（[first] 为 null，偏移要到落笔时才定：源 − 落点）；
/// 历史画笔没有选历史源。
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
      key = ('retouch', tool.toolId, snap.snapshotId);
    case RetouchToolKind.spotHeal:
      return null;
  }
  final source = snap;
  final layerId = NodeId.generate(NodeId.retouchLayer);
  return LiveBrushIntent(
    BrushStrokePlacement(
      local: null,
      labelKeys: [tool.titleKey],
      key: key,
      apply: (d, stroke) {
        var next = d;
        // 历史画笔：第一次用这个源时把快照写进文档（§3.5.2；与这一笔是同一次编辑）
        if (source != null && !d.snapshots.containsKey(source.snapshotId)) {
          next = next.withSnapshot(source.snapshotId, source.snapshot);
        }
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
  );
}

/// 修饰工具的笔迹（预览区的 `LiveTraceLayer` 画的）的颜色：主题色 [primary]、25% 不透明度——这个 overlay 的范围
/// 示意一直用的那一种（[RetouchOverlayPainter] 没有内容可填时）。不用蒙版提示的红色：红色在这个应用里的意思是蒙版
Color retouchTraceColor(Color primary) => primary.withValues(alpha: 0.25);

/// 已经提交、还在等画面的一笔（`_RetouchOverlayState._waiting`）
class _WaitingStroke {
  final List<Offset> points;
  final LiveStrokeRaster live;
  final double radius;
  final Offset? contentOffset;

  /// 提交这一笔之后的文档：画面显示的文档不比它旧时，这一笔已经在画面里了
  final EditDocument doc;

  _WaitingStroke({
    required this.points,
    required this.live,
    required this.radius,
    required this.contentOffset,
    required this.doc,
  });
}

/// 一笔的示意（显示坐标）
class RetouchStrokeHint {
  final List<Offset> points;
  final ui.Image? coverage;
  final Rect? coverageRect;
  final double radius;
  final Offset? contentOffset;

  const RetouchStrokeHint({
    required this.points,
    this.coverage,
    this.coverageRect,
    required this.radius,
    this.contentOffset,
  });
}

/// 修饰工具 overlay 的画面：笔迹示意、光标、取样点（字段公开给测试看）
class RetouchOverlayPainter extends CustomPainter {
  /// 已经提交、还在等画面的笔画（按画的顺序）
  final List<RetouchStrokeHint> waiting;

  /// 正在画的这一笔
  final List<Offset>? stroke;

  /// 这一笔的覆盖率（[LiveStrokeRaster]），覆盖 [coverageRect]；还没画好时用硬边折线代替
  final ui.Image? coverage;
  final Rect? coverageRect;
  final double radius;
  final Offset? cursor;
  final Offset? source;
  final bool sampling;
  final ui.Image? content;
  final Offset? contentOffset;
  final Color primary;

  /// 屏幕上 1 个逻辑像素在 overlay 本地坐标里有多长（= 1 / 缩放）。overlay 在 `InteractiveViewer` 里面：标记的线宽、
  /// 十字的臂长乘上它，在屏幕上才是固定的大小（原来是本地坐标里的固定值，放大 8 倍就是 8 倍）。[radius] 代表笔的
  /// 大小，不乘
  final double markScale;

  RetouchOverlayPainter({
    this.waiting = const [],
    required this.stroke,
    this.coverage,
    this.coverageRect,
    required this.radius,
    required this.cursor,
    required this.source,
    required this.sampling,
    required this.content,
    required this.contentOffset,
    required this.primary,
    this.markScale = 1,
  });

  @override
  void paint(Canvas canvas, Size size) {
    for (final w in waiting) {
      _paintStroke(canvas, size, w);
    }
    final pts = stroke;
    if (pts != null && pts.isNotEmpty) {
      _paintStroke(
        canvas,
        size,
        RetouchStrokeHint(
          points: pts,
          coverage: coverage,
          coverageRect: coverageRect,
          radius: radius,
          contentOffset: contentOffset,
        ),
      );
    }
    _paintCursor(canvas);
  }

  /// 一笔的示意：它的覆盖率里填上内容（仿制 / 修复：显示中的输出图按偏移取）或者主题色
  void _paintStroke(Canvas canvas, Size size, RetouchStrokeHint h) {
    final pts = h.points;
    if (pts.isEmpty) return;
    {
      final bounds = Offset.zero & size;
      canvas.saveLayer(bounds, Paint());
      // 先画这一笔的覆盖率（与最终相同的连续折线和笔尖衰减），再用 srcIn 把内容画进去
      final cov = h.coverage, covRect = h.coverageRect;
      if (cov != null && covRect != null) {
        canvas.drawImageRect(
          cov,
          Rect.fromLTWH(0, 0, cov.width.toDouble(), cov.height.toDouble()),
          covRect,
          Paint()..filterQuality = FilterQuality.low,
        );
      } else {
        canvas.drawPath(LiveStrokeRaster.fallbackPath(pts), LiveStrokeRaster.fallbackPaint(h.radius));
      }
      final img = content, off = h.contentOffset;
      if (img != null && off != null) {
        // 仿制 / 修复的内容示意：显示中的输出图按偏移取（输出图覆盖整个显示框）
        canvas.drawImageRect(
          img,
          Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()),
          bounds.shift(-off),
          Paint()
            ..filterQuality = FilterQuality.low
            ..blendMode = BlendMode.srcIn,
        );
      } else {
        canvas.drawRect(
          bounds,
          Paint()
            ..color = primary.withValues(alpha: 0.25)
            ..blendMode = BlendMode.srcIn,
        );
      }
      canvas.restore();
    }
  }

  void _paintCursor(Canvas canvas) {
    final k = markScale;
    final ring = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2 * k
      ..color = Colors.white;
    final cur = cursor;
    if (cur != null) {
      if (sampling) {
        _crosshair(canvas, cur, primary);
      } else {
        canvas.drawCircle(cur, radius, ring);
        canvas.drawCircle(cur, radius, ring..color = Colors.black54..strokeWidth = 0.6 * k);
      }
    }
    final s = source;
    if (s != null) {
      _crosshair(canvas, s, Colors.white);
      canvas.drawCircle(
        s,
        radius,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1 * k
          ..color = Colors.white70,
      );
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
