import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/document/document.dart';
import '../core/geometry/geometry_chain.dart';
import '../core/geometry/vec.dart';
import '../core/geometry/view_transform.dart';
import '../core/registry/registry.dart';
import '../render/graph/v2/doc_executor.dart';
import '../render/raster/live_stroke_raster.dart';
import '../state/providers.dart';
import '../utils/single_pointer_gesture_detector.dart';
import 'retouch_tool_state.dart';

/// 修饰工具的 overlay（5c，从 `lib/brushes` 的各画笔 overlay 迁来）：取样、涂抹，一笔提交成文档里的
/// 一条修饰笔画（C 坐标，§3.1.4）。渲染由新管线完成（修饰层在 develop 之前、几何之前，§3.1.8）。
///
/// 仿制 / 修复按 PS 默认的「对齐」取样：取样后的第一笔定下源与目标的偏移，之后每一笔都按这个偏移
/// 取样，取样点跟着光标走；重新取样（Alt + 点击 / 「取样」按钮）后重新定偏移。
///
/// 涂抹中的示意：笔迹范围；仿制 / 修复另外从当前显示的输出图按偏移取内容（硬边近似，几何是相似变换
/// 时位置准确）。松手后等包含这一笔的那一帧出来再清掉。阶段 7 换成实时光栅化（「实时 = 最终」）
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
  List<Offset>? _screen;
  List<Vec2>? _canon;
  Offset? _cursor;
  bool _sampleThis = false;

  /// 这次交互的落点（拖动时在落点取样，S8 B1）
  Offset? _downPos;

  /// 涂抹开始时源点相对落点的偏移（显示坐标，示意用）
  Offset? _previewOffset;

  /// 已提交、还在等管线出图的笔画示意
  List<Offset>? _pending;
  EditDocument? _pendingDoc;

  /// 涂抹中这一笔的覆盖率（统一光栅化器，连续折线、与最终相同的笔尖衰减）
  late final LiveStrokeRaster _live = LiveStrokeRaster(
    onChanged: () {
      if (mounted) setState(() {});
    },
  );

  @override
  void dispose() {
    _live.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(RetouchOverlay old) {
    super.didUpdateWidget(old);
    // 换了工具（同一个 overlay 复用）：上一支工具的笔迹示意、取样状态都不带过来
    if (old.tool != widget.tool) {
      _screen = null;
      _canon = null;
      _pending = null;
      _pendingDoc = null;
      _previewOffset = null;
      _sampleThis = false;
      _live.clear();
    }
  }

  /// 显示坐标里的笔刷半径（相对输出宽度 ÷ 缩放）
  double _radiusScreen() =>
      ref.read(retouchToolProvider).brushOf(widget.tool).radius /
      ref.read(zoomScaleProvider) *
      widget.imageDisplaySize.width;

  void _updateLive() {
    final pts = _screen;
    final shaders = ref.read(shaderRegistryProvider).value;
    if (pts == null || pts.isEmpty || shaders == null) return;
    _live.update(
      shaders,
      pts,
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

  void _begin(GeometryChain chain, Offset pos) {
    final st = ref.read(retouchToolProvider);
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
    final c = _toC(chain, pos);
    _screen = [pos];
    _canon = [?c];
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
    _pending = null;
    _pendingDoc = null;
    _updateLive();
    setState(() {});
  }

  void _move(GeometryChain chain, Offset pos) {
    _cursor = pos;
    final s = _screen;
    if (s != null) {
      s.add(pos);
      final c = _toC(chain, pos);
      // 落在几何定义域外的点丢弃（§3.5.12）
      if (c != null) _canon!.add(c);
      _updateLive();
    }
    setState(() {});
  }

  void _end(GeometryChain chain, Offset? tapPos) {
    if (_sampleThis) {
      _sampleThis = false;
      final pos = tapPos ?? _downPos;
      if (pos == null) return;
      final c = _toC(chain, pos);
      if (c != null) ref.read(retouchToolProvider.notifier).setSource(c);
      setState(() {});
      return;
    }
    final pts = _canon;
    final screen = _screen;
    _canon = null;
    _screen = null;
    if (pts == null || pts.isEmpty) {
      _live.clear();
      setState(() {});
      return;
    }
    _commit(chain, pts);
    setState(() {
      _pending = screen;
      _pendingDoc = ref.read(documentProvider).doc;
    });
  }

  void _commit(GeometryChain chain, List<Vec2> pts) {
    final tool = widget.tool;
    final st = ref.read(retouchToolProvider);
    final brush = st.brushOf(tool);
    final z = ref.read(zoomScaleProvider);
    final rOut = brush.radius / z * chain.outputSize.width;
    final mid = pts[pts.length ~/ 2];
    final scale = chain.similarityAt(mid)?.scale ?? 1.0;
    final stroke = Stroke(
      id: NodeId.generate(NodeId.stroke),
      radius: rOut / math.max(scale, 1e-9),
      hardness: brush.hardness,
      points: StrokePoints.fromVecs(pts),
    );
    final first = pts.first;
    ToolData data;
    HistoryBrushSource? snap;
    switch (tool) {
      case RetouchToolKind.clone || RetouchToolKind.heal:
        // 对齐：取样后的第一笔定下偏移，之后每一笔都用它
        final o = ref.read(retouchToolProvider.notifier).offsetForStroke(first);
        if (o == null) return;
        data = OffsetToolData(o);
      case RetouchToolKind.spotHeal:
        data = SpotHealData.pending;
      case RetouchToolKind.history:
        snap = ref.read(historyPanelProvider).brushSource;
        if (snap == null) return;
        data = HistoryToolData(snapshotId: snap.snapshotId);
    }
    final rs = RetouchStroke(
      stroke: stroke,
      toolId: tool.toolId,
      toolVersion: retouchToolById(tool.toolId)!.version,
      data: data,
    );
    final docs = ref.read(documentProvider.notifier);
    docs.apply((d) {
      var next = d;
      // 历史画笔：第一次用这个源时把快照写进文档（§3.5.2；与这一笔是同一次编辑）
      if (snap != null && !d.snapshots.containsKey(snap.snapshotId)) {
        next = next.withSnapshot(snap.snapshotId, snap.snapshot);
      }
      return next.appendRetouchStroke(rs);
    }, labelKeys: [tool.titleKey]);
    if (tool.needsSource) ref.read(retouchToolProvider.notifier).strokeEnded(pts.last);
    if (tool == RetouchToolKind.spotHeal) _resolveSpotHeal(rs.id);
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
    final rendered = ref.watch(lastRenderedDocumentProvider);
    final preview = ref.watch(developOutputProvider);
    // 包含这一笔的那一帧出来了：清掉示意。放大之后盖在预览上面的超清 tile 还没换成当前内容时留着
    // （它们留到新的一批就绪才换），不然这一笔会消失一下再出现
    final hiRes = ref.watch(hiResRenderProvider);
    final tilesBehind = hiRes.tiles.isNotEmpty && !hiRes.complete;
    final pendingDoc = _pendingDoc;
    if (_pending != null &&
        rendered != null &&
        !tilesBehind &&
        (pendingDoc == null || rendered.revision >= pendingDoc.revision)) {
      _pending = null;
      _pendingDoc = null;
      _live.clear();
    }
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
        stroke: _screen ?? _pending,
        coverage: _live.image,
        coverageRect: _live.rect,
        radius: radiusScreen,
        cursor: _cursor,
        source: widget.tool.needsSource && _screen != null && _previewOffset != null && _cursor != null
            ? _cursor! + _previewOffset!
            : srcScreen,
        sampling: widget.tool.needsSource && (st.sampling || src == null),
        content: widget.tool.needsSource ? preview : null,
        contentOffset: _previewOffset,
        primary: Theme.of(context).colorScheme.primary,
      ),
    );
    if (readOnly) return IgnorePointer(child: painter);

    return MouseRegion(
      onHover: (e) => setState(() => _cursor = e.localPosition),
      onExit: (_) {
        if (_screen == null) setState(() => _cursor = null);
      },
      child: SinglePointerGestureDetector(
        behavior: HitTestBehavior.translucent,
        // 落点就是笔画起点（S8 B1：触摸落下后马上移动时 onTapDown 不触发）
        dragStartBehavior: DragStartBehavior.down,
        onPanStart: (d) => _begin(chain, d.localPosition),
        onPanUpdate: (d) => _sampleThis
            ? setState(() => _cursor = d.localPosition)
            : _move(chain, d.localPosition),
        onPanEnd: (_) => _end(chain, null),
        onPanCancel: () => _end(chain, null),
        // 点击：在 onTapUp 取样或点一下（慢按不会先取样再画一笔，S8 B1）
        onTapUp: (d) {
          _begin(chain, d.localPosition);
          _end(chain, d.localPosition);
        },
        child: painter,
      ),
    );
  }
}

/// 修饰工具 overlay 的画面：笔迹示意、光标、取样点（字段公开给测试看）
class RetouchOverlayPainter extends CustomPainter {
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

  RetouchOverlayPainter({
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
  });

  @override
  void paint(Canvas canvas, Size size) {
    final pts = stroke;
    if (pts != null && pts.isNotEmpty) {
      final bounds = Offset.zero & size;
      canvas.saveLayer(bounds, Paint());
      // 先画这一笔的覆盖率（与最终相同的连续折线和笔尖衰减），再用 srcIn 把内容画进去
      final cov = coverage, covRect = coverageRect;
      if (cov != null && covRect != null) {
        canvas.drawImageRect(
          cov,
          Rect.fromLTWH(0, 0, cov.width.toDouble(), cov.height.toDouble()),
          covRect,
          Paint()..filterQuality = FilterQuality.low,
        );
      } else {
        canvas.drawPath(LiveStrokeRaster.fallbackPath(pts), LiveStrokeRaster.fallbackPaint(radius));
      }
      final img = content, off = contentOffset;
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
    final ring = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2
      ..color = Colors.white;
    final cur = cursor;
    if (cur != null) {
      if (sampling) {
        _crosshair(canvas, cur, primary);
      } else {
        canvas.drawCircle(cur, radius, ring);
        canvas.drawCircle(cur, radius, ring..color = Colors.black54..strokeWidth = 0.6);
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
          ..strokeWidth = 1
          ..color = Colors.white70,
      );
    }
  }

  void _crosshair(Canvas canvas, Offset c, Color color) {
    final p = Paint()
      ..strokeWidth = 1.5
      ..color = color;
    canvas.drawLine(c - const Offset(8, 0), c + const Offset(8, 0), p);
    canvas.drawLine(c - const Offset(0, 8), c + const Offset(0, 8), p);
  }

  @override
  bool shouldRepaint(RetouchOverlayPainter old) => true;
}
