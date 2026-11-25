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
import 'retouch_tool_state.dart';

/// 修饰工具的 overlay（5c，从 `lib/brushes` 的各画笔 overlay 迁来）：取样、涂抹，一笔提交成文档里的
/// 一条修饰笔画（C 坐标，§3.1.4）。渲染由新管线完成（修饰层在 develop 之前、几何之前，§3.1.8）。
///
/// 仿制 / 修复按 PS 默认的「对齐」取样：取样后的第一笔定下源与目标的偏移，之后每一笔都按这个偏移
/// 取样，取样点跟着光标走；重新取样（Alt + 点击 / 「取样」按钮）后重新定偏移。
///
/// 涂抹中的示意：笔迹范围；仿制 / 修复另外从当前显示的输出图按偏移取内容（硬边近似，几何是相似变换
/// 时位置准确）。松手后等包含这一笔的画面出来再清掉——**每一笔各等各的**（[_waiting]）：快速连画几笔时，
/// 前面几笔的示意一直留到渲染结果把它们换掉，笔画按画的顺序出现（原来只留最后一笔的示意，前面的要等全部
/// 渲染完才再出现）。阶段 7 换成实时光栅化（「实时 = 最终」）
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

  /// 涂抹开始时源点相对落点的偏移（显示坐标，示意用）
  Offset? _previewOffset;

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
  }

  @override
  void dispose() {
    _setStroking(false);
    _commitAfterUnmount(widget.tool);
    _penCursor.dispose();
    _live.dispose();
    _clearWaiting();
    super.dispose();
  }

  /// 一笔画到一半（已经认定）控件被卸载、或者同一个 overlay 换了工具——手机上一根手指画着、另一根手指切了工具：
  /// 指针的抬起不会再来，这一笔画到这里为止，提交（与拖滑块途中被卸载同一条规则，§3.5.30 规则 3）。还没认定的不算。
  /// 这时控件树锁着、不能改 provider：延后一拍，经 [ProviderContainer] 提交。图已经换了就不提交。
  /// 污点修复的源点这里不写回（这一笔留着未选定，渲染时自己搜；写回的规则在 7c）
  void _commitAfterUnmount(RetouchToolKind tool) {
    final sampler = _stroke, chain = _strokeChain, confirmed = _strokeConfirmed;
    _stroke = null;
    _strokeConfirmed = false;
    if (sampler == null || !confirmed || sampler.isEmpty || chain == null) return;
    final path = _strokePath, container = _container, zoom = _zoomSeen;
    scheduleMicrotask(() {
      try {
        if (container.read(documentProvider).path != path) return;
        _commit(container.read, tool, chain, sampler, zoom);
      } catch (e) {
        // 容器已经销毁（整个应用在退出）：没有地方可以提交了
        debugPrint('[RetouchOverlay] stroke not committed after unmount: $e');
      }
    });
  }

  @override
  void didUpdateWidget(RetouchOverlay old) {
    super.didUpdateWidget(old);
    // 换了工具（同一个 overlay 复用）：上一支工具的笔迹示意、取样状态都不带过来
    if (old.tool != widget.tool) {
      _commitAfterUnmount(old.tool);
      _clearWaiting();
      _previewOffset = null;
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
    _cursor = pos;
    // 这一笔的源点：对齐之后是落点 + 对齐偏移，否则是取样点（第一笔由它定下对齐偏移）
    final src = c == null ? null : st.sourceFor(c);
    if (widget.tool.needsSource && src != null) {
      final s = _toScreen(chain, src);
      _previewOffset = s == null ? null : s - pos;
    } else {
      _previewOffset = null;
    }
    _live.clear();
    _setStroking(true);
    _updateLive();
    setState(() {});
  }

  /// 每个移动事件一个点（落在几何定义域外的点由采样器丢弃，§3.5.12）；取样时只是光标跟着走
  void _move(PointerMoveEvent e) {
    _cursor = e.localPosition;
    _penCursor.seen(e.kind);
    final sampler = _stroke;
    if (sampler != null && !_sampleThis) {
      sampler.add(e);
      _updateLive();
    }
    setState(() {});
  }

  /// 这一下不作数（认定之前第二根手指落下：交给外层缩放；指针被系统取消）：不取样、不提交，撤掉示意
  void _giveUp() {
    _penCursor.touch();
    _sampleThis = false;
    _stroke = null;
    _strokeConfirmed = false;
    _previewOffset = null;
    _setStroking(false);
    _live.clear();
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
    _stroke = null;
    _strokeConfirmed = false;
    _setStroking(false);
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
    final radiusScreen = st.brushOf(widget.tool).radius / zoom * widget.imageDisplaySize.width;
    final src = st.source;
    // 取样点：只有仿制 / 修复有（切到污点修复、历史画笔时不显示）；对齐之后跟着光标走（不按下时
    // 也显示），否则停在取样处
    final cursor = _cursor;
    final srcMark = widget.tool.needsSource
        ? st.sourceFor(cursor == null ? null : _toC(chain, cursor))
        : null;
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
        // 采样器的视图（不拷贝）
        stroke: _stroke?.displayOffsets,
        coverage: _live.image,
        coverageRect: _live.rect,
        radius: radiusScreen,
        cursor: _cursor,
        source: widget.tool.needsSource && _stroke != null && _previewOffset != null && _cursor != null
            ? _cursor! + _previewOffset!
            : srcScreen,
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
