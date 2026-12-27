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

/// What a press does: paint a stroke, sample, or select a painted stroke. Decided on pointer down
/// and kept until release.
enum _Press { stroke, sample, pick }

/// Overlay of the local adjustments: gradient handles, brush, and clicks for smart select and
/// subject.
///
/// All data is in canonical space: screen → display frame → output L0 ([ViewTransform]) → canonical
/// (`GeometryChain.toCanonical`). Handles are drawn back in output space, where gradients are
/// evaluated: straight lines and true ellipses on screen.
///
/// Draws only handles and the cursor:
/// - The mask hint is rendered by the viewport and drawn by `MaskHintLayer`. This only reports
///   which one to show (`ViewportRenderNotifier.showMask`).
/// - The picture while painting comes from the live session. This collects points and passes the
///   stroke so far to `ViewportRenderNotifier` (`liveStart`, `liveUpdate`, `liveCommit`,
///   `liveCancel`). When the hint is off and the local adjustment has no visible effect, the hint
///   is shown during the stroke.
///
/// [presetPlacement] is set for preset brushes (dodge, burn, sponge, history restore) and decides
/// where a stroke goes, creating a local adjustment when needed. When it returns null (history
/// restore without a source), no stroke starts.
class LocalMaskOverlay extends ConsumerStatefulWidget {
  final Size imageDisplaySize;

  /// Preset brush: where a stroke would go now. Null without a document or a usable history source.
  ///
  /// [read] is `ref.read` of the widget, or `ProviderContainer.read` when the overlay is unmounted
  /// during a stroke.
  final BrushStrokePlacement? Function(ProviderReader read)? presetPlacement;

  /// Preset brush: whether a local adjustment belongs to it. Only the masks of those are shown.
  final bool Function(LocalAdjustment l)? isPresetItem;

  /// Hit radius of gradient handles in logical pixels on screen, independent of the zoom: touch,
  /// and mouse or stylus.
  static const double kHandleHitTouch = 22, kHandleHitPointer = 10;

  /// How far from a painted stroke a click still hits it, in logical pixels on screen: touch, and
  /// mouse or stylus.
  static const double kStrokeHitTouch = 12, kStrokeHitPointer = 4;

  const LocalMaskOverlay({
    super.key = const ValueKey('localMaskOverlay'),
    required this.imageDisplaySize,
    this.presetPlacement,
    this.isPresetItem,
  });

  /// The local adjustment whose mask hint is shown: the selected one. Null when the hint is off, or
  /// when a preset brush is active and it is not one of its items.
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

  /// Points of the current stroke since pointer down, in canonical space.
  ///
  /// Also set while the stroke is still pending ([_strokeConfirmed] is false: a finger has not
  /// passed the drag threshold). Dropped when abandoned.
  StrokeInputSampler? _stroke;
  bool _strokeConfirmed = false;

  /// Geometry and photo at the start of the stroke, for the commit, also when the widget is
  /// unmounted during it.
  GeometryChain? _strokeChain;
  String? _strokePath;

  /// Placement of the stroke (from the viewport: that of the prepared session when it matches), its
  /// id, the brush settings and zoom at pointer down, and its radius in canonical pixels, set by
  /// the first point.
  ///
  /// All fixed at pointer down, so that the live strokes and the committed one differ only in their
  /// number of points.
  BrushStrokePlacement? _strokePlacement;
  NodeId? _strokeId;
  BrushSettings? _strokeBrush;
  double _strokeZoom = 1.0;
  double? _strokeRadius;

  /// Pressure mapping of the stroke: the options at pointer down for a stylus, none for touch and
  /// mouse.
  PressureMapping _strokePressure = PressureMapping.none;

  /// Renders the picture while painting (live session).
  late final ViewportRenderNotifier _viewport = ref.read(viewportRenderProvider.notifier);

  /// What was last reported as brush target (key of the placement, mask hint). Reported again only
  /// when it changes.
  Object? _armed;

  final _cursorAt = ValueNotifier<Offset?>(null);
  Offset? get _cursorScreen => _cursorAt.value;
  set _cursorScreen(Offset? v) => _cursorAt.value = v;

  /// Hides a stylus cursor after a while without stylus events, because leaving the hover range
  /// sends none. Not during a stroke.
  late final PenCursorExpiry _penCursor = PenCursorExpiry(() {
    if (mounted && _stroke == null && _cursorScreen != null) setState(() => _cursorScreen = null);
  });

  /// Alt + right-button drag to change size and hardness: the cursor stays where the button was
  /// pressed, without the minus sign.
  bool _resizing = false;

  /// The mouse left the visible part of the photo since pointer down and has not returned.
  bool _mouseOut = false;

  /// Where a press without a history source started, for the notice once it counts as a stroke.
  Offset? _noSourceAt;
  bool _interactionWasWand = false;
  bool _interactionWasSubject = false;

  _Press _press = _Press.stroke;

  /// Pointer down of a press that selects a stroke.
  PointerDownEvent? _pickDown;

  /// Where a stroke was last selected (output pixels at L0). Another click there selects the one
  /// below.
  Vec2? _lastPick;

  /// Mask hint last reported to the viewport ([_reportMask]).
  NodeId? _reportedMask;
  bool _maskReported = false;

  /// The component of a dragged handle as drawn at the pointer, ahead of the throttled document.
  /// Kept after the drag until that document has the same component ([build]).
  MaskComponent? _dragShown;
  NodeId? _dragShownLocal;
  Timer? _dragShownExpiry;

  /// Hit radius for this press in local coordinates: size on screen ÷ zoom.
  double _hitRadiusFor(PointerDeviceKind? kind) =>
      (kind == PointerDeviceKind.touch ? LocalMaskOverlay.kHandleHitTouch : LocalMaskOverlay.kHandleHitPointer) /
      ref.read(zoomScaleProvider);

  /// A stroke is running, as reported to the scheduler, which then holds back prefetching and heavy
  /// renders.
  bool _stroking = false;
  late final RenderScheduler _scheduler = ref.read(renderSchedulerProvider);

  /// Whether this overlay has set the drag flag for a handle. Reset in dispose when unmounted
  /// during a drag, or the transaction would stay open ([IsUserDraggingSliderNotifier]).
  late final IsUserDraggingSliderNotifier _dragFlag = ref.read(
    isUserDraggingSliderProvider.notifier,
  );
  bool _holdingDragFlag = false;

  void _setStroking(bool v) {
    if (_stroking == v) return;
    _stroking = v;
    v ? _scheduler.interactionBegan() : _scheduler.interactionEnded();
  }

  /// Needed after unmounting, to commit an unfinished stroke ([_commitAfterUnmount]).
  late final ProviderContainer _container = ProviderScope.containerOf(context, listen: false);

  late final ActiveBrushTarget _brushTarget = ref.read(activeBrushProvider);

  @override
  void initState() {
    super.initState();
    _brushTarget.attach(this);
    _scheduler; // ref.read is not allowed in dispose, so read it here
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

  /// Commits an accepted stroke when the widget is unmounted during it, for example when a second
  /// finger switches the tool: its pointer up never comes.
  ///
  /// Not for a pending stroke or after a change of photo. Runs in a microtask through the
  /// [ProviderContainer], because providers must not change while the widget tree is locked.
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
        // The brush tool is gone: release the prepared session and hide the mask hint, unless
        // another overlay has taken over.
        viewport.liveDisarm(this);
        viewport.hideMask(this);
      } catch (e) {
        // The container is disposed (the app is exiting), so there is nowhere to commit.
        debugPrint('[LocalMaskOverlay] stroke not committed after unmount: $e');
      }
    });
  }

  /// A placement that creates a local adjustment, reused while document and key stay the same. The
  /// prepared mask hint is matched by the new id, so another id each time would never match.
  (EditDocument, BrushStrokePlacement)? _fresh;

  /// Where the brush points now: the placement of a stroke and the mask hint to update while
  /// painting. Null when nothing can be painted (no document, no selection, history restore without
  /// source).
  ///
  /// The hint is updated when it is on. When it is off, it is shown during the stroke only if the
  /// local adjustment has no visible effect (`DocGraphBuilder.localApplies`, the same test as in
  /// rendering). For a placement that creates one, the test uses the document that contains the
  /// stroke.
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

  /// The local adjustment [id] that placement [p] would create, found by putting a probe stroke
  /// into [doc], together with that document, the only one with the snapshot of a new history
  /// restore. `DocRenderExecutor.beginLive` finds its tap the same way.
  static (LocalAdjustment?, EditDocument) _probedLocal(BrushStrokePlacement p, EditDocument doc, NodeId id) {
    final probe = Stroke(id: const NodeId('s_overlay_probe'), radius: 1, points: StrokePoints.fromVecs(const [Vec2(0, 0)]));
    final after = p.apply(doc, probe);
    return (after.localById(id), after);
  }

  /// Reports the brush target to the viewport, which prepares the live session. Called from build:
  /// only on changes, and in a microtask, because providers must not change during build.
  void _arm(LiveBrushIntent? intent) {
    final sig = intent == null ? null : (intent.placement.key, intent.mask?.local);
    if (sig == _armed) return;
    _armed = sig;
    scheduleMicrotask(() {
      if (mounted) _viewport.liveArm(intent, owner: this);
    });
  }

  /// Builds the stroke for the document from [points] (a view of the sampler while painting, a copy
  /// for the commit). Points have time offsets and raw stylus pressure; size, hardness, flow and
  /// mapping are those at pointer down.
  Stroke _strokeOf(StrokeInputSampler sampler, StrokePoints points) {
    final brush = _strokeBrush!, chain = _strokeChain!;
    // Brush size relative to the output width (÷ zoom) → output pixels → canonical pixels, by the
    // local scale at the first point. The middle of the stroke would be known only at its end, and
    // the width would change while painting.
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
      // The "flow" of v1 is a limit per stroke, so it maps to the opacity.
      flow: 1.0,
      opacity: brush.flow,
      pressure: _strokePressure,
      points: points,
    );
  }

  /// Passes the stroke so far to the viewport, as a view without copying. It computes once per
  /// frame.
  void _feedLive() {
    final sampler = _stroke;
    if (sampler == null || sampler.isEmpty || _strokePlacement == null) return;
    // Points in display coordinates and the diameter there, for the trace: 2 × output radius (as in
    // [_strokeOf]) × display width of an output pixel.
    final width = 2 * _strokeBrush!.radius / _strokeZoom * widget.imageDisplaySize.width;
    _viewport.liveUpdate(_strokeOf(sampler, sampler.points), display: sampler.displayOffsets, displayWidth: width);
  }

  /// Reports the mask hint to show to the viewport. Called from build: only on changes, in a
  /// microtask.
  void _reportMask(NodeId? local) {
    if (_maskReported && local == _reportedMask) return;
    _maskReported = true;
    _reportedMask = local;
    scheduleMicrotask(() {
      if (mounted) _viewport.showMask(local, owner: this);
    });
  }

  // ---- Active brush ----

  /// Whether this page has a brush: always with a preset brush; on the local adjustments page when
  /// the selected one has a brush component, or no component at all, since a stroke then creates
  /// one.
  bool _hasBrush(LocalAdjustment? selected) =>
      widget.presetPlacement != null ||
      selected != null && (selected.components.isEmpty || selected.components.any((c) => c is BrushComponent));

  /// Whether the tool is a brush and not smart select or subject, which exist only on the local
  /// adjustments page.
  bool _paints(BrushSettings brush) => widget.presetPlacement != null || brush.mode == BrushMode.paint;

  /// Whether a component of the selected local adjustment is being sampled. There is no brush then,
  /// and handles cannot be dragged.
  bool _sampling(ProviderReader read) {
    if (widget.presetPlacement != null) return false;
    final t = read(componentSampleProvider);
    return t != null && t.local == read(selectedLocalIdProvider) && !read(documentProvider).readOnly;
  }

  /// Whether "Select stroke" is on: a click selects a painted stroke, and there is no brush.
  bool _picking(ProviderReader read) => read(strokeSelectionProvider).picking != null;

  /// Whether this press selects a painted stroke: "Select stroke" is on, or Ctrl (⌘) is held with
  /// mouse or stylus. Not together with Alt (AltGr).
  bool _picks(PointerDownEvent e) {
    if (_picking(ref.read)) return true;
    if (e.kind != PointerDeviceKind.mouse && !StrokeInputSampler.isPen(e)) return false;
    final keys = HardwareKeyboard.instance;
    return (keys.isControlPressed || keys.isMetaPressed) && !ref.read(altHeldProvider.notifier).pressed;
  }

  /// Whether a stroke started now erases: chosen in the panel or by holding Alt. Fixed at pointer
  /// down.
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

  // ---- Coordinates ----

  ViewTransform _view(GeometryChain chain) => ViewTransform(
    outputSize: chain.sizeOf(GeoSpace.output),
    displaySize: widget.imageDisplaySize,
  );

  /// The brush tip at the cursor. Its canonical radius comes from the local scale there, or from
  /// the current stroke while painting ([_strokeOf]). Null outside the domain of the geometry,
  /// where nothing is drawn.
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

  /// Display → normalized output coordinates, for the seeds of SAM and smart select.
  Offset _toOutputNorm(GeometryChain chain, Offset display) {
    final o = _view(chain).displayToOutput(display);
    final out = chain.outputSize;
    return Offset(o.x / out.width, o.y / out.height);
  }

  /// A radial gradient in output space: center, half axes in display pixels and angle.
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

  // ---- Interaction ----

  /// Starts a press on a handle or a click for smart select or subject. Called by both onTapDown
  /// and onPanStart, since onTapDown never comes when a finger moves right away. Not used by the
  /// brush ([_strokeStart]).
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
            // Half axis on screen → canonical: the length is divided by the local scale, the angle
            // goes through the inverse of Q.
            final lenC = v.displayToOutput(Offset(len, 0)).x / math.max(sim.scale, 1e-9);
            final axisAngle = math.atan2(d.dy, d.dx);
            if (_drag == _Handle.radialRight) {
              next = start.copyWith(rx: lenC, rotation: sim.unmapAngle(axisAngle));
            } else {
              // The lower handle is at the angle of the long axis + 90°, as drawn.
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
    // Draw the handle at the pointer at once. The document still goes through the throttle.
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
    // Keep the handle at the pointer until the throttled document catches up ([build]), or for a
    // while when it never does (read-only, commit refused).
    if (_dragShown != null) {
      _dragShownExpiry?.cancel();
      _dragShownExpiry = Timer(const Duration(milliseconds: 300), () {
        if (mounted && _drag == _Handle.none) setState(() => _dragShown = null);
      });
    }
  }

  // ---- Strokes (callbacks of StrokeInputRegion) ----

  /// Pointer down: starts collecting points at the touch point and shows the stroke at once. It is
  /// pending until a finger passes the drag threshold ([_strokeGiveUp]). Does nothing where nothing
  /// can be painted.
  void _strokeStart(GeometryChain chain, PointerDownEvent e) {
    ref.read(brushHudProvider.notifier).hide();
    _press = _sampling(ref.read)
        ? _Press.sample
        : _picks(e)
        ? _Press.pick
        : _Press.stroke;
    if (_press != _Press.stroke) {
      // Invalidate a reading that has not returned yet.
      if (_press == _Press.sample) ref.read(componentSampleProvider.notifier).pressed();
      _pickDown = e;
      _noSourceAt = null;
      _mouseOut = false;
      _penCursor.seen(e.kind);
      setState(() => _cursorScreen = e.localPosition);
      return;
    }
    // Decides now where the stroke goes; the viewport renders the live picture from it.
    final intent = _intent(ref.read);
    // Only a history restore without source has no placement here.
    _noSourceAt = intent == null ? e.localPosition : null;
    if (intent == null) return;
    final brush = ref.read(brushSettingsProvider), erase = _erases(brush);
    // Do not start erasing where nothing can be erased: a new item, or a brush without strokes.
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

  /// The press counts as a stroke, also a tap. Only now report a missing history source, since a
  /// finger down may become a pinch. Painting a new stroke clears the stroke selection.
  void _strokeOwned() {
    if (_press != _Press.stroke) return;
    _strokeConfirmed = true;
    if (_stroke != null) ref.read(strokeSelectionProvider.notifier).deselect();
    final at = _noSourceAt;
    _noSourceAt = null;
    if (at != null) ref.read(brushHudProvider.notifier).noSource(at);
  }

  /// Adds a point for every move event. The sampler drops those outside the domain of the geometry.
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

  /// Drops the stroke (a second finger before it was accepted, or a cancel by the system): the
  /// picture goes back to before, nothing is committed.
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

  EdgeRefine? _refineOf(BrushSettings brush) => brush.autoMask ? EdgeRefine(tolerance: brush.tolerance) : null;

  /// Ends a press that samples or selects a stroke, and decides whether the cursor stays, as after
  /// a stroke. Returns false for a release added when the app loses focus, which does not count.
  bool _pressEnd(PointerUpEvent e) {
    _press = _Press.stroke;
    final stays = e.kind == PointerDeviceKind.mouse && !_mouseOut && _onPicture(e.localPosition);
    setState(() => _cursorScreen = stays ? e.localPosition : null);
    final life = WidgetsBinding.instance.lifecycleState;
    return life == null || life == AppLifecycleState.resumed;
  }

  /// Samples at the point of release. Not outside the photo, where sampling stays on.
  void _sampleEnd(GeometryChain chain, PointerUpEvent e) {
    if (!_pressEnd(e) || !_onPicture(e.localPosition)) return;
    final o = _view(chain).displayToOutput(e.localPosition);
    ref.read(componentSampleProvider.notifier).take(Offset(o.x, o.y));
  }

  /// A release within [kTouchSlop] of the press is a click: selects the stroke at the point of the
  /// press, or clears the selection when there is none. Longer drags do nothing.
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
    // The sampler may still hold back the first point (unreliable pressure and no further event) or
    // have a smoothed tip behind the pointer: catch up now.
    if (_stroke?.finish(e.timeStamp) ?? false) _feedLive();
    _setStroking(false);
    final sampler = _stroke, placement = _strokePlacement;
    _stroke = null;
    _strokePlacement = null;
    _strokeConfirmed = false;
    // A resting mouse sends no events: keep the ring where the button was released. Not where the
    // photo is not visible: the mouse has already left, and no onExit follows.
    final stays = e.kind == PointerDeviceKind.mouse && !_mouseOut && _onPicture(e.localPosition);
    _cursorScreen = stays ? e.localPosition : null;
    setState(() {});
    if (sampler == null) return;
    if (sampler.isEmpty || placement == null || ref.read(documentProvider).path != _strokePath) {
      // Nothing to commit (all points outside the domain, nowhere to paint), or the stroke belongs
      // to the previous photo.
      _viewport.liveCancel();
      return;
    }
    final stroke = _strokeOf(sampler, sampler.toStrokePoints());
    // First tell the viewport, which caches the last live picture under the keys of the committed
    // document, then commit. Rendering then only hits the cache, and the picture does not change.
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
      // Report "model not available" only when that is the reason.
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
    final presetMode = widget.presetPlacement != null;
    // Preset brushes have no gradient handles: none are drawn, and none can be grabbed when the
    // overlay is no canvas, on a photo that cannot be edited.
    final locals = presetMode ? const <LocalAdjustment>[] : doc.locals;
    final selectedId = ref.watch(selectedLocalIdProvider);
    final selected = selectedId == null ? null : doc.localById(selectedId);
    final brush = ref.watch(brushSettingsProvider);
    final zoomScale = ref.watch(zoomScaleProvider);
    // The minus sign of the cursor follows Alt ([_erases]).
    ref.watch(altHeldProvider);
    final maskVisible = ref.watch(maskOverlayVisibleProvider);
    // The placement depends on the selected component and, for a new history restore, on the
    // source. The prepared session must follow.
    ref.watch(selectedComponentIdProvider);
    ref.watch(historyPanelProvider.select((s) => s.brushSource));
    // While sampling or selecting strokes there is no brush. A handle being dragged finishes first.
    final sampleTarget = presetMode ? null : ref.watch(componentSampleProvider);
    final sampling = !readOnly && sampleTarget != null && sampleTarget.local == selectedId;
    final picking = ref.watch(strokeSelectionProvider.select((s) => s.picking != null));
    final clickMode = (sampling || picking) && !_holdingDragFlag;
    // When the item gets a brush during a handle drag, switch to the canvas only afterwards, or the
    // drag would never end.
    final isBrush = !readOnly && !_holdingDragFlag && _hasBrush(selected);
    final isWand = !presetMode && isBrush && brush.mode == BrushMode.wand;
    final isSubject = !presetMode && isBrush && brush.mode == BrushMode.subject;
    final busy = brush.wandBusy || brush.samBusy;
    // Stylus mode: fingers neither paint nor touch handles, and pan and zoom the preview instead.
    // Stylus and mouse work as usual.
    final stylusMode = ref.watch(stylusModeProvider.select((s) => s.enabled));
    // With a brush the whole overlay is a canvas, and stays one until a running stroke ends.
    final strokeMode = (isBrush && !isWand && !isSubject && !sampling && !picking) || _stroke != null;
    // The canvas is gone during a press: no more callbacks come, so remove the cross left there
    // too.
    if (!strokeMode && !clickMode && _press != _Press.stroke) {
      _press = _Press.stroke;
      _cursorScreen = null;
    }

    // Report whose mask hint to show. During a stroke the viewport decides itself from the
    // placement.
    _reportMask(
      LocalMaskOverlay.maskLocalToShow(selected: selected, visible: maskVisible, isPresetItem: widget.isPresetItem),
    );
    // Report where the brush points, so that a session is prepared. Not during a stroke, whose
    // placement is fixed.
    if (_stroke == null) _arm(strokeMode ? _intent(ref.read) : null);

    // While dragging a handle, its component at the pointer replaces the one in the document until
    // the throttled document catches up.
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
    // Cursor and input region stay during a stroke, even when the selection has no brush any more
    // (undone meanwhile).
    final painting = isBrush || _stroke != null;
    // The cross for sampling or selecting strokes appears only after a running stroke.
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
        // A point that excludes the subject: the center of the cross is red.
        negativePoint: !clickCursor && isSubject && brush.samNegative,
        erases: _stroke != null ? _strokeBrush!.erase : !_resizing && _erases(brush),
        markScale: 1 / zoomScale,
      ),
    );

    Widget content = strokeMode || clickMode
        // Brush: collects points with every event from pointer down, without waiting for the drag
        // threshold. The recognizer decides who gets the gesture: a stylus paints at once; touch
        // and mouse are accepted after the threshold or a tap. A second finger before that gives
        // the stroke up for a pinch, later ones have no effect.
        ? StrokeInputRegion(
            penOnly: stylusMode,
            onStart: (e) => _strokeStart(chain, e),
            onPoint: _strokePoint,
            onConfirmed: _strokeOwned,
            onEnd: (e, {required tap}) => _commitBrushStroke(chain, e),
            onGiveUp: _strokeGiveUp,
            // Cancelled by the system and waiting to see whether the app is being left: do not
            // commit if unmounted meanwhile.
            onSuspended: () => _strokeConfirmed = false,
            child: paint,
          )
        // Handles, clicks and selection use the normal gestures.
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

    // Always wrap it, so that [content] keeps its place in the tree and a running stroke is not
    // interrupted.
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
      // Hover of mouse and stylus. A stylus leaves without onExit ([PenCursorExpiry]).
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

/// Draws a crosshair for clicks: white lines with black edges, arms of [kCrosshairArm], and a [dot]
/// in the center.
///
/// [scale] is the length of one logical screen pixel in canvas coordinates: 1 / zoom when drawn
/// below the zoom, to keep its size on screen.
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

/// Below this radius on screen (logical pixels) the ring of the brush cursor gets four ticks
/// ([drawBrushRingTicks]). The smallest brushes are only a pixel or two on screen, hidden by the
/// tip or finger.
const double kBrushRingTickBelow = 4;

/// Distance of the ticks from the ring and their length, in logical pixels on screen.
const double kBrushRingTickGap = 3, kBrushRingTickLength = 5;

/// Draws four ticks around a very small cursor ring, white lines with black edges, to show where
/// the cursor is.
///
/// The ring itself keeps the real size of the brush ([radius], in canvas coordinates). The ticks
/// start [kBrushRingTickGap] outside it and do not touch it, so they do not look like the size.
/// [scale] is the same as in [drawPointCrosshair].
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

/// Half length of the minus sign on the cursor of an erasing stroke, in logical pixels on screen.
/// Below a ring radius of [kBrushMinusInside] it does not fit and goes outside, at the bottom
/// right.
const double kBrushMinusArm = 4, kBrushMinusInside = 8;

/// Draws the minus sign for erasing, a white line with black edges. [scale] is the same as in
/// [drawPointCrosshair].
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

/// Paints the gradient handles and the cursor of the local adjustments overlay. Fields are public
/// for tests.
class LocalMaskOverlayPainter extends CustomPainter {
  final GeometryChain chain;
  final ViewTransform view;
  final List<LocalAdjustment> locals;
  final NodeId? selectedId;
  final Color primary;
  final double paintRadius;

  /// Brush tip at the cursor, with its real shape under perspective and lens correction and an
  /// inner ring for the hardness. Null outside the domain of the geometry: nothing is drawn.
  final BrushTip? tip;
  final Offset? cursor;

  /// Where the smoothed tip is when it lags behind the cursor ([brushLeashEnd]): a line connects
  /// the center of the ring to it. Not drawn without a ring.
  final Offset? leash;

  /// A ring with the size of the brush, or a crosshair for smart select and subject.
  final LocalCursorStyle cursorStyle;

  /// Draws the center of the crosshair red, for a point that excludes the subject.
  final bool negativePoint;

  /// Adds a minus sign to the ring: the current stroke erases, or the next one would.
  final bool erases;

  /// Length of one logical screen pixel in local coordinates of the overlay: 1 / zoom.
  ///
  /// The overlay is inside the `InteractiveViewer`, so line widths, crosshair arms and handles are
  /// multiplied by it to keep their size on screen. [paintRadius] is the size of the brush and is
  /// not. Hit radii of handles are elsewhere ([LocalMaskOverlay.kHandleHitTouch],
  /// [LocalMaskOverlay.kHandleHitPointer]).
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
            // Ellipse in output space: compute points in display coordinates instead of rotating
            // the canvas.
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
          // A ring too small to see keeps its real size and gets ticks around it.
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
