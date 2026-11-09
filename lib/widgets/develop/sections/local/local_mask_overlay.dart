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
import '../../../../render/graph/shader_registry.dart';
import '../../../../render/graph/v2/doc_executor.dart';
import '../../../../render/graph/v2/doc_graph.dart';
import '../../../../render/graph/v2/doc_lod.dart';
import '../../../../render/graph/v2/doc_purposes.dart';
import '../../../../services/local/segmentation_service.dart';
import '../../../../services/local/smart_region_service.dart';
import '../../../../state/providers.dart';
import '../../../../utils/single_pointer_gesture_detector.dart';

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
/// [commitPresetStroke] 不为 null 时是减淡 / 加深 / 海绵的预设画笔（§3.1.5 ③）：一笔交给它，
/// 选中的不是同一预设生成的局部调整时由它新建一个
class LocalMaskOverlay extends ConsumerStatefulWidget {
  final Size imageDisplaySize;

  /// 预设画笔：提交这一笔（必要时新建局部调整）
  final void Function(Stroke stroke)? commitPresetStroke;

  const LocalMaskOverlay({
    super.key = const ValueKey('localMaskOverlay'),
    required this.imageDisplaySize,
    this.commitPresetStroke,
  });

  @override
  ConsumerState<LocalMaskOverlay> createState() => _LocalMaskOverlayState();
}

class _LocalMaskOverlayState extends ConsumerState<LocalMaskOverlay> {
  _Handle _drag = _Handle.none;
  NodeId? _dragLocal;
  NodeId? _dragComponent;
  Offset _dragStartPos = Offset.zero;
  MaskComponent? _componentAtDragStart;

  /// 正在画的笔画：显示坐标（只用来画示意）和 C 坐标（提交）
  List<Offset>? _paintingScreen;
  List<Vec2>? _paintingC;
  Offset? _cursorScreen;
  bool _interactionWasBrush = false;
  bool _interactionWasWand = false;
  bool _interactionWasSubject = false;

  /// 选中局部调整的蒙版（DocPurpose.maskView，输出空间、预览 LOD）
  ui.Image? _maskViz;

  /// 最近一次请求渲染蒙版时的文档和局部调整（渲染不了时也记下，免得反复重试）
  EditDocument? _maskReqDoc;
  NodeId? _maskReqLocal;
  bool _maskRendering = false;

  /// 蒙版显示的执行器：跨次缓存修饰层和画笔覆盖率，画一笔、撤销后只补画变了的笔画
  DocRenderExecutor? _maskExecutor;
  ui.Image? _maskSource;

  static const double _hitRadius = 14;

  @override
  void dispose() {
    _maskViz?.dispose();
    _maskExecutor?.dispose();
    super.dispose();
  }

  DocRenderExecutor _maskExecutorFor(ShaderRegistry shaders, ui.Image source) {
    var e = _maskExecutor;
    if (e == null || !identical(e.shaders, shaders)) {
      e?.dispose();
      e = _maskExecutor = DocRenderExecutor(shaders, cacheAcrossRenders: true);
    } else if (!identical(_maskSource, source)) {
      e.clearCache();
    }
    _maskSource = source;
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

  /// 一次按下的交互从这里开始（onTapDown 和 onPanStart 都调用，位置都是落点；S8 B1：
  /// 触摸落下后马上移动时 onTapDown 不触发，onPanStart 不能依赖它）
  void _beginInteraction(
    GeometryChain chain,
    Offset pos, {
    required List<LocalAdjustment> locals,
    required NodeId? selectedId,
    required bool isBrush,
    required bool isWand,
    required bool isSubject,
  }) {
    _interactionWasWand = isWand;
    _interactionWasSubject = isSubject;
    _interactionWasBrush = isBrush && !isWand && !isSubject;
    _drag = _Handle.none;
    _dragLocal = null;
    if (isWand || isSubject) {
      setState(() => _cursorScreen = pos);
      return;
    }
    if (_interactionWasBrush) {
      _cursorScreen = pos;
      _paintingScreen = [pos];
      final c = _toC(chain, pos);
      _paintingC = [?c];
      setState(() {});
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
    if (_drag != _Handle.none) {
      ref.read(isUserDraggingSliderProvider.notifier).set(false);
    }
    _drag = _Handle.none;
    _dragLocal = null;
    _componentAtDragStart = null;
  }

  void _commitBrushStroke(GeometryChain chain) {
    final pts = _paintingC;
    _paintingC = null;
    _paintingScreen = null;
    _cursorScreen = null;
    setState(() {});
    if (pts == null || pts.isEmpty) return;
    final preset = widget.commitPresetStroke;
    final id = ref.read(selectedLocalIdProvider);
    if (preset == null && id == null) return;
    final brush = ref.read(brushSettingsProvider);
    final z = ref.read(zoomScaleProvider);
    // 画笔大小相对输出宽度（÷ 缩放，屏幕上大小不变）→ 输出像素 → C 像素（笔画中点处的局部尺度）
    final rOut = brush.radius / z * chain.outputSize.width;
    final mid = pts[pts.length ~/ 2];
    final s = chain.similarityAt(mid)?.scale ?? 1.0;
    final stroke = Stroke(
      id: NodeId.generate(NodeId.stroke),
      mode: brush.erase ? StrokeMode.erase : StrokeMode.paint,
      radius: rOut / math.max(s, 1e-9),
      hardness: brush.hardness,
      // v1 的「流量」是每笔的上限（PS 的不透明度），与迁移相同（§3.5.11）
      flow: 1.0,
      opacity: brush.flow,
      points: StrokePoints.fromVecs(pts),
    );
    if (preset != null) {
      preset(stroke);
      return;
    }
    LocalAdjustmentActions(ref).addStroke(
      id!,
      stroke,
      refine: brush.autoMask
          ? EdgeRefine(tolerance: brush.tolerance, edgeStrength: brush.edgeStrength)
          : null,
    );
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
    try {
      final shaders = ref.read(shaderRegistryProvider).value;
      if (shaders == null) return;
      final image = ref.read(imageNotifierProvider).value;
      if (image == null) return;
      // 没有可显示的蒙版（占位、组件全关）：清掉上一次的提示，不留旧的形状
      if (!DocGraphBuilder.build(doc, maskLocal: localId).maskEnd.containsKey(localId)) {
        final old = _maskViz;
        if (old != null && mounted) {
          setState(() => _maskViz = null);
          old.dispose();
        }
        return;
      }
      final r = await _maskExecutorFor(shaders, image.uiImage).render(
        DocRenderRequest(
          document: doc,
          purpose: DocPurpose.maskView,
          maskLocal: localId,
          source: CanonicalSource(image.uiImage, doc.source),
          outputLod: wholeImageLod(doc, DocPurpose.maskView, 1024),
        ),
      );
      if (!mounted) {
        r.dispose();
        return;
      }
      final old = _maskViz;
      setState(() => _maskViz = r.image);
      old?.dispose();
    } catch (e) {
      debugPrint('[LocalMaskOverlay] mask view failed: $e');
    } finally {
      _maskRendering = false;
      // 渲染期间文档又变了：用最新的再来一次（只在与这次请求不同时）
      if (mounted) {
        final latest = ref.read(debouncedDocumentProvider);
        final sel = ref.read(selectedLocalIdProvider);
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
    final presetMode = widget.commitPresetStroke != null;
    final selectedHasBrush = selected != null &&
        (selected.components.any((c) => c is BrushComponent) ||
            selected.components.isEmpty);
    final isBrush = !readOnly && (presetMode || selectedHasBrush);
    final isWand = !presetMode && isBrush && brush.mode == BrushMode.wand;
    final isSubject = !presetMode && isBrush && brush.mode == BrushMode.subject;
    final busy = brush.wandBusy || brush.samBusy;

    _ensureMaskViz(doc, selectedId);

    void begin(Offset pos) => _beginInteraction(
      chain,
      pos,
      locals: locals,
      selectedId: selectedId,
      isBrush: isBrush,
      isWand: isWand,
      isSubject: isSubject,
    );

    final radiusScreen = brush.radius / zoomScale * widget.imageDisplaySize.width;

    Widget content = SinglePointerGestureDetector(
      behavior: HitTestBehavior.translucent,
      dragStartBehavior: DragStartBehavior.down,
      onTapDown: (d) => begin(d.localPosition),
      onPanStart: (d) {
        begin(d.localPosition);
        if (_drag != _Handle.none) {
          ref.read(isUserDraggingSliderProvider.notifier).set(true);
        }
      },
      onPanUpdate: (d) {
        if (_interactionWasWand || _interactionWasSubject) {
          setState(() => _cursorScreen = d.localPosition);
          return;
        }
        if (_interactionWasBrush) {
          if (_paintingScreen == null) return;
          _cursorScreen = d.localPosition;
          _paintingScreen!.add(d.localPosition);
          final c = _toC(chain, d.localPosition);
          // 落在几何定义域外的点丢弃（§3.5.12）
          if (c != null) _paintingC!.add(c);
          setState(() {});
          return;
        }
        if (_drag == _Handle.none) return;
        _applyDrag(chain, d.localPosition);
      },
      onPanEnd: (_) {
        if (_interactionWasWand || _interactionWasSubject) return;
        if (_interactionWasBrush) {
          _commitBrushStroke(chain);
          return;
        }
        _endDrag();
      },
      onPanCancel: () {
        if (_interactionWasWand || _interactionWasSubject) return;
        if (_interactionWasBrush) {
          _commitBrushStroke(chain);
          return;
        }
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
        if (_interactionWasBrush) {
          _commitBrushStroke(chain);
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
      child: CustomPaint(
        size: widget.imageDisplaySize,
        painter: _LocalPainter(
          chain: chain,
          view: _view(chain),
          locals: locals,
          selectedId: selectedId,
          primary: Theme.of(context).colorScheme.primary,
          maskViz: _maskViz,
          painting: _paintingScreen == null ? null : List.of(_paintingScreen!),
          paintRadius: radiusScreen,
          erase: brush.erase,
          cursor: isBrush || isWand || isSubject ? _cursorScreen : null,
          showBrushCursor: isBrush && !isWand && !isSubject,
        ),
      ),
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
      onHover: (e) => setState(() => _cursorScreen = e.localPosition),
      onExit: (_) {
        if (_paintingScreen == null) setState(() => _cursorScreen = null);
      },
      child: content,
    );
  }
}

class _LocalPainter extends CustomPainter {
  final GeometryChain chain;
  final ViewTransform view;
  final List<LocalAdjustment> locals;
  final NodeId? selectedId;
  final Color primary;
  final ui.Image? maskViz;
  final List<Offset>? painting;
  final double paintRadius;
  final bool erase;
  final Offset? cursor;
  final bool showBrushCursor;

  _LocalPainter({
    required this.chain,
    required this.view,
    required this.locals,
    required this.selectedId,
    required this.primary,
    required this.maskViz,
    required this.painting,
    required this.paintRadius,
    required this.erase,
    required this.cursor,
    required this.showBrushCursor,
  });

  Offset? _screen(Vec2 c) {
    final o = chain.toOutput(c);
    return o == null ? null : view.outputToDisplay(o);
  }

  @override
  void paint(Canvas canvas, Size size) {
    // 选中局部调整的蒙版：红色半透明（渲染图的 maskView，覆盖整个输出）
    final viz = maskViz;
    if (viz != null) {
      canvas.drawImageRect(
        viz,
        Rect.fromLTWH(0, 0, viz.width.toDouble(), viz.height.toDouble()),
        Offset.zero & size,
        Paint()
          ..filterQuality = FilterQuality.low
          ..colorFilter = const ColorFilter.matrix([
            0, 0, 0, 0, 230, //
            0, 0, 0, 0, 40,
            0, 0, 0, 0, 40,
            0.35, 0, 0, 0, 0,
          ]),
      );
    }

    for (final l in locals) {
      if (l.isPlaceholder) continue;
      final selected = l.id == selectedId;
      final stroke = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = selected ? 2.0 : 1.0
        ..color = selected ? primary : Colors.white54;
      final fill = Paint()..color = selected ? primary : Colors.white38;
      final r = selected ? 7.0 : 5.0;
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

    // 正在画的笔画：示意（松手后由渲染图给出真实结果；阶段 7 换成实时光栅化）
    final pts = painting;
    if (pts != null && pts.isNotEmpty) {
      final p = Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = 2 * paintRadius
        ..color = (erase ? Colors.white : primary).withValues(alpha: 0.35);
      if (pts.length == 1) {
        canvas.drawCircle(pts.first, paintRadius, p..style = PaintingStyle.fill);
      } else {
        final path = Path()..moveTo(pts.first.dx, pts.first.dy);
        for (final q in pts.skip(1)) {
          path.lineTo(q.dx, q.dy);
        }
        canvas.drawPath(path, p);
      }
    }

    final cur = cursor;
    if (cur != null) {
      final ring = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2
        ..color = Colors.white;
      if (showBrushCursor) {
        canvas.drawCircle(cur, paintRadius, ring);
        canvas.drawCircle(cur, paintRadius, ring..color = Colors.black54..strokeWidth = 0.6);
      } else {
        canvas.drawCircle(cur, 6, ring);
      }
    }
  }

  @override
  bool shouldRepaint(_LocalPainter old) => true;
}
