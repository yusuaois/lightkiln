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

/// Overlay of the retouch tools: takes samples and paints, and commits each stroke as a retouch
/// stroke in C coordinates. Draws only the cursor and the sample point.
///
/// Clone and heal sample aligned: the first stroke after sampling sets the offset between source
/// and target, and later strokes use it, with the sample point following the cursor. Sampling again
/// (Alt + click or the sample button) resets the offset.
///
/// The preview area shows the stroke while it is being painted. It receives every point
/// (`ViewportRenderNotifier.liveStart`, `liveUpdate`, `liveCommit`, `liveCancel`), as for local
/// brushes. Clone and history brush show the real result in every frame, heal updates it whenever a
/// computation is done, and spot heal shows only a trace, because its source is searched after
/// pointer up. At pointer up the last picture is promoted into the cache.
///
/// The first point that lies in the domain of the geometry decides where the stroke goes (tool,
/// offset or snapshot, id of a new layer, see [retouchLiveIntent]) and its size by the local scale
/// there. Frames and the commit use the same placement. With a pointer down outside the domain,
/// such as an empty corner after barrel correction, the stroke starts where it enters.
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
  /// The current stroke from pointer down on. The sampler collects its points in C coordinates for
  /// the commit and in display coordinates for the trace. Also set before it is confirmed as a
  /// stroke ([_strokeConfirmed]); dropped when abandoned.
  StrokeInputSampler? _stroke;
  bool _strokeConfirmed = false;

  /// Geometry and photo at the start of the stroke. The commit needs them, also when the widget is
  /// unmounted during the stroke.
  GeometryChain? _strokeChain;
  String? _strokePath;

  /// Placement of the stroke ([retouchLiveIntent]), given by the preview area at the first point.
  /// Null before a point lies in the domain and when read-only; nothing is committed then. Followed
  /// by the id of the stroke, the brush and zoom at pointer down, and the radius in C pixels fixed
  /// at the first point.
  BrushStrokePlacement? _strokePlacement;
  NodeId? _strokeId;
  RetouchBrush? _strokeBrush;
  double _strokeZoom = 1.0;
  double? _strokeRadius;

  /// Pressure mapping of the stroke: the pressure options at pointer down for a stylus (heal and
  /// spot heal use only size), none for finger and mouse.
  PressureMapping _strokePressure = PressureMapping.none;

  late final ViewportRenderNotifier _viewport = ref.read(viewportRenderProvider.notifier);

  /// Key of the placement last reported to the preview area as the current target of the tool, or
  /// null when there is nothing to paint.
  Object? _armed;

  final _cursorAt = ValueNotifier<Offset?>(null);
  Offset? get _cursor => _cursorAt.value;
  set _cursor(Offset? v) => _cursorAt.value = v;

  /// Hides a cursor that came from a stylus after a while without stylus events, because leaving
  /// the hover range sends none. Does not hide it while the stylus is down.
  late final PenCursorExpiry _penCursor = PenCursorExpiry(() {
    if (mounted && _stroke == null && !_sampleThis && _cursor != null) setState(() => _cursor = null);
  });
  bool _sampleThis = false;

  /// Whether an Alt + right-button drag is changing size and hardness. The cursor stays where the
  /// drag began.
  bool _resizing = false;

  /// Whether the mouse has left the visible part of the photo since pointer down, including parts
  /// clipped by the preview area.
  bool _mouseOut = false;

  /// Whether the cursor goes away with the finger that set it. It stays for clone and heal, where it
  /// shows how far away the source is.
  bool _fingerCursor = false;

  /// Pointer down position of this interaction. Dragging takes the sample there.
  Offset? _downPos;

  /// Pointer down position when there is no history source to paint from. The message appears here
  /// once the gesture is confirmed.
  Offset? _noSourceAt;

  /// Sample offset of the current stroke (source − target in C pixels): the aligned one, or sample
  /// point − first point for the first stroke after sampling.
  ///
  /// During the stroke the crosshair is the C position of the cursor (or the smoothed tip) plus
  /// this offset, mapped to the screen. With perspective or lens correction the offset on screen
  /// varies with the position, so a fixed screen offset would point to the wrong place.
  Vec2? _strokeOffset;

  /// Whether a stroke is being painted. The scheduler then holds back prefetching and keeps less
  /// work queued on the GPU.
  bool _stroking = false;
  late final RenderScheduler _scheduler = ref.read(renderSchedulerProvider);

  void _setStroking(bool v) {
    if (_stroking == v) return;
    _stroking = v;
    v ? _scheduler.interactionBegan() : _scheduler.interactionEnded();
  }

  /// Needed after unmounting, to commit a stroke that was still being painted
  /// ([_commitAfterUnmount]).
  late final ProviderContainer _container = ProviderScope.containerOf(context, listen: false);

  late final ActiveBrushTarget _brushTarget = ref.read(activeBrushProvider);

  @override
  void initState() {
    super.initState();
    _brushTarget.attach(this);
    _scheduler; // ref.read is not allowed in dispose, so read it here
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

  /// Commits a confirmed stroke when the widget is unmounted or the overlay switches to another
  /// tool during the stroke, for example when another finger taps a tool. Pointer up will not
  /// arrive, so the stroke ends here.
  ///
  /// Unconfirmed strokes and strokes without a placement are not committed, nor when the photo has
  /// changed. The widget tree is locked and providers cannot be modified now, so the commit runs a
  /// moment later through [ProviderContainer].
  ///
  /// With [disarm], when unmounted, puts the tool away and releases the live session that the
  /// preview area has prepared.
  void _commitAfterUnmount(RetouchToolKind tool, {bool disarm = false}) {
    final sampler = _stroke, confirmed = _strokeConfirmed;
    final placement = _strokePlacement;
    _stroke = null;
    _strokeConfirmed = false;
    _strokePlacement = null;
    if (placement == null && !disarm) return;
    // Build the stroke now, because the brush and zoom at pointer down may be replaced by the next
    // stroke.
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
        // Does nothing when another overlay has taken over.
        if (disarm) viewport.liveDisarm(this);
      } catch (e) {
        // The container is gone because the app is exiting, so there is nowhere to commit.
        debugPrint('[RetouchOverlay] stroke not committed after unmount: $e');
      }
    });
  }

  /// Reports the current target of the retouch tool to the preview area, which prepares a live
  /// session when idle. Called from build: reports only changes, and a moment later, because
  /// providers cannot be modified during build. Reports null between sampling and the first stroke,
  /// whose offset is not known yet; that stroke opens its session at pointer down.
  void _arm(LiveBrushIntent? intent) {
    final sig = intent?.placement.key;
    if (sig == _armed) return;
    _armed = sig;
    scheduleMicrotask(() {
      if (mounted) _viewport.liveArm(intent, owner: this);
    });
  }

  /// Returns the stroke for the points of the sampler: a view during the stroke, a copy for the
  /// commit. Size and hardness are those at pointer down. The radius goes from output width
  /// (divided by the zoom) to output pixels to C pixels by the local scale at the **first point**.
  Stroke _strokeOf(StrokeInputSampler sampler, StrokePoints points) {
    final brush = _strokeBrush!, chain = _strokeChain!;
    final radius = _strokeRadius ??= () {
      final rOut = brush.radius / _strokeZoom * chain.outputSize.width;
      final s = chain.similarityAt(sampler[0])?.scale ?? 1.0;
      return rOut / math.max(s, 1e-9);
    }();
    return Stroke(id: _strokeId!, radius: radius, hardness: brush.hardness, pressure: _strokePressure, points: points);
  }

  /// Passes the stroke so far to the preview area, as a view that it reads once per frame. Points
  /// in display coordinates and the brush diameter at pointer down draw the trace in frames without
  /// a real result.
  void _feedLive() {
    final sampler = _stroke;
    if (sampler == null || sampler.isEmpty || _strokePlacement == null) return;
    final width = 2 * _strokeBrush!.radius / _strokeZoom * widget.imageDisplaySize.width;
    _viewport.liveUpdate(_strokeOf(sampler, sampler.points), display: sampler.displayOffsets, displayWidth: width);
  }

  /// Commits a live stroke to the document with `apply` of [placement], as the frames did.
  static void _commitPlaced(ProviderReader read, RetouchToolKind tool, BrushStrokePlacement placement, Stroke stroke) {
    final docs = read(documentProvider.notifier);
    // The document refuses the commit because it became read-only: keep the aligned offset and the
    // sample point.
    if (!docs.canEdit) return;
    final tools = read(retouchToolProvider.notifier);
    // Aligned sampling: the first stroke after sampling sets the offset, which the placement
    // already uses.
    if (tool.needsSource) tools.offsetForStroke(stroke.points[0]);
    docs.apply((d) => placement.apply(d, stroke), labelKeys: placement.labelKeys);
    if (tool.needsSource) tools.strokeEnded(stroke.points[stroke.points.length - 1]);
  }

  @override
  void didUpdateWidget(RetouchOverlay old) {
    super.didUpdateWidget(old);
    // The overlay is reused for another tool: carry over neither the unfinished stroke nor the
    // sampling state.
    if (old.tool != widget.tool) {
      _commitAfterUnmount(old.tool);
      // What the previous tool reported no longer applies, so this build reports again.
      _armed = const Object();
      _strokeOffset = null;
      _sampleThis = false;
      _setStroking(false);
    }
  }

  /// Returns the color of the trace shown while the stroke has no real result.
  Color _traceColor() => retouchTraceColor(Theme.of(context).colorScheme.primary);

  ViewTransform _view(GeometryChain chain) => ViewTransform(
    outputSize: chain.sizeOf(GeoSpace.output),
    displaySize: widget.imageDisplaySize,
  );

  /// Returns the brush radius in C: that of the current stroke, fixed at its first point
  /// ([_strokeOf]), otherwise by the local scale at [at].
  double _radiusC(GeometryChain chain, Vec2 at, RetouchBrush brush, double zoom) {
    final r = _stroke != null ? _strokeRadius : null;
    return r ?? brush.radius / zoom * chain.outputSize.width / math.max(chain.similarityAt(at)?.scale ?? 1.0, 1e-9);
  }

  /// Returns the brush tip at [at] in display coordinates, for the current stroke if there is one.
  /// Null outside the domain.
  BrushTip? _tipAt(GeometryChain chain, Offset at, double zoom) {
    final c = _toC(chain, at);
    if (c == null) return null;
    final brush = _stroke != null ? _strokeBrush! : _brush;
    return BrushTip.of(chain, _view(chain), c, _radiusC(chain, c, brush, zoom), brush.hardness, display: at);
  }

  /// Whether the cursor is the sampling crosshair: sampling was requested or there is no sample
  /// yet.
  bool _samples(RetouchToolState st) => widget.tool.needsSource && (st.sampling || st.source == null);

  // ---- The current brush (ActiveBrush) ----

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
  String get sizeText => formatBrushSize(radius);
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

  /// Handles pointer down (onStart of StrokeInputRegion): takes a sample, or starts a stroke at
  /// this point and passes it to the preview area at once. A finger stays undecided until it moves
  /// beyond the drag threshold (see [_giveUp]).
  void _begin(GeometryChain chain, PointerDownEvent e) {
    final pos = e.localPosition;
    final st = ref.read(retouchToolProvider);
    ref.read(brushHudProvider.notifier).hide();
    _noSourceAt = null;
    _penCursor.seen(e.kind);
    _downPos = pos;
    _mouseOut = false;
    _fingerCursor = e.kind == PointerDeviceKind.touch && !widget.tool.needsSource;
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
    // The position has a preimage, so the stroke starts here. Otherwise wait for the first point
    // inside the domain ([_move]).
    if (sampler.isNotEmpty) _startLive();
    setState(() {});
  }

  /// Handles the first point of the stroke inside the domain of the geometry: decides its placement
  /// and starts the session or trace. Tried only at the first point. When read-only nothing starts
  /// and nothing is committed.
  void _startLive() {
    final sampler = _stroke!;
    final c = sampler.first;
    final intent = ref.read(documentProvider).readOnly
        ? null
        : retouchLiveIntent(ref.read, widget.tool, first: c, traceColor: _traceColor());
    _strokePlacement = intent == null ? null : _viewport.liveStart(intent);
    // Source of this stroke: this point plus the aligned offset, or the sample point, in which case
    // the stroke sets the offset.
    final src = widget.tool.needsSource ? ref.read(retouchToolProvider).sourceFor(c) : null;
    _strokeOffset = src == null ? null : Vec2(src.x - c.x, src.y - c.y);
    _feedLive();
  }

  /// Confirms the gesture as a stroke; a tap counts too. A missing history source is reported only
  /// now, not for a finger that turns into a pinch.
  void _owned() {
    _strokeConfirmed = true;
    final at = _noSourceAt;
    _noSourceAt = null;
    if (at != null) ref.read(brushHudProvider.notifier).noSource(at);
  }

  /// Adds a point per move event; the sampler drops points outside the domain. While sampling, only
  /// moves the cursor.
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

  /// Abandons the gesture without sampling or committing, and removes the live picture. Happens
  /// when a second finger goes down before confirmation, which leaves the gesture to zooming, or
  /// when the system cancels the pointer.
  void _giveUp() {
    _penCursor.touch();
    _sampleThis = false;
    _noSourceAt = null;
    final live = _strokePlacement != null;
    _stroke = null;
    _strokeConfirmed = false;
    _strokePlacement = null;
    _strokeOffset = null;
    if (_fingerCursor) _cursor = null;
    _setStroking(false);
    // Remove the live picture. Nothing has been cached.
    if (live) _viewport.liveCancel();
    if (mounted) setState(() {});
  }

  /// Handles pointer up of a confirmed gesture. A tap takes the sample at the pointer up position,
  /// a drag at the pointer down position.
  void _end(GeometryChain chain, PointerUpEvent e, {required bool tap}) {
    // After pointer up a stylus may leave the hover range without another event, so start the timer
    // now.
    _penCursor.touch();
    // Pointer up where the photo is not visible: do not leave the cursor there. The mouse has
    // already left, so there will be no onExit.
    final out = _fingerCursor || e.kind == PointerDeviceKind.mouse && _mouseOut;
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
      // The first point may still be in the sampler (unreliable pressure and no further event): add
      // it now as the first point of the stroke. A smoothed tip that lags behind also catches up
      // with the pointer.
      final first = sampler.isEmpty;
      if (sampler.finish(e.timeStamp)) first ? _startLive() : _feedLive();
    }
    final placement = _strokePlacement;
    _stroke = null;
    _strokeConfirmed = false;
    _strokePlacement = null;
    _strokeOffset = null;
    _setStroking(false);
    // Without a placement (no point inside the domain, or read-only) nothing is committed.
    if (placement != null) {
      // The photo has changed: this stroke belongs to the previous one.
      if (sampler == null || sampler.isEmpty || ref.read(documentProvider).path != _strokePath) {
        _viewport.liveCancel();
      } else {
        // Tell the preview area first: it caches the last picture under the keys of the committed
        // document and shows it. Then commit to the document. The render after the commit hits
        // everywhere and the picture does not move.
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
    // Current target of the tool (clone: after alignment, history brush: with a source), so that
    // the preview area prepares a live session when idle.
    ref.watch(historyPanelProvider.select((s) => s.brushSource));
    // Spot heal has no session, only a trace, so there is nothing to prepare.
    _arm(
      readOnly || widget.tool == RetouchToolKind.spotHeal
          ? null
          : retouchLiveIntent(ref.read, widget.tool, traceColor: _traceColor()),
    );
    final radiusScreen = st.brushOf(widget.tool).radius / zoom * widget.imageDisplaySize.width;
    // Sample point, only for clone and heal. Once aligned it follows the cursor, also without
    // pointer down; otherwise it stays where it was taken. During a stroke it is the C position of
    // the cursor (or the smoothed tip) plus the offset of the stroke, because the first stroke has
    // not stored its offset yet. Adds in C and maps back to the screen.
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
    // Brush tips at the cursor and at the sample point, with their true shape under perspective and
    // lens correction. Both have the same size in C.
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
      // The preview area draws the stroke itself, as a real result or a trace. This draws only the
      // cursor and the sample point.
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
    // Read-only accepts no input, but a running stroke finishes first; its commit is then refused.
    if (readOnly && _stroke == null && !_sampleThis) {
      _resizing = false;
      return IgnorePointer(child: painter);
    }

    return MouseRegion(
      // Receives hover events of mouse and stylus. A stylus that leaves sends no onExit (see
      // [PenCursorExpiry]).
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
        // Collects points event by event from pointer down, without waiting for the drag threshold,
        // so the pointer down position is the first point. The recognizer decides ownership: a
        // stylus paints at once; finger and mouse are confirmed by the threshold or a tap. A second
        // finger before confirmation abandons the stroke for zooming, one after it has no effect.
        // Sampling (no source, sample button, Alt) also goes through here. In stylus mode fingers
        // neither paint nor sample but pan and zoom the preview.
        child: StrokeInputRegion(
          penOnly: ref.watch(stylusModeProvider.select((s) => s.enabled)),
          onStart: (e) => _begin(chain, e),
          onPoint: _move,
          onConfirmed: _owned,
          onEnd: (e, {required tap}) => _end(chain, e, tap: tap),
          onGiveUp: _giveUp,
          // Cancelled by the system, perhaps because the app is being left: if unmounted meanwhile,
          // do not commit.
          onSuspended: () => _strokeConfirmed = false,
          child: painter,
        ),
      ),
    );
  }
}

/// Returns where a stroke of the retouch tool [tool] would go now, or null when it cannot paint:
/// clone or heal without a sample, the first stroke after sampling before its first point ([first]
/// is null and the offset not known), or a history brush without a source.
///
/// Clone and history brush show real results in every frame. Heal lags (`LiveBrushIntent.lags`): a
/// trace first, then each result when it is done. Spot heal has only a trace
/// (`LiveBrushIntent.traceOnly`) until its source is found, and commits a stroke without one.
///
/// `apply` of the placement (`BrushStrokePlacement` with a null [local]) wraps the stroke as a
/// retouch stroke and appends it to the last retouch layer. The offset, snapshot and id of a new
/// layer are fixed here, so frames and the commit give the same document. [first] is the first
/// point in C coordinates and [traceColor] the color of the trace ([retouchTraceColor]).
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
        // The membrane of heal reads a ring around the stroke, so checkpoints cover what the
        // targets read, expanded by the brush radius and that ring. The size is known only at the
        // first point, by the local scale there. Estimate it by the scale at the center of the
        // picture, rounded up to a multiple of 16 so that small changes of zoom or size need no new
        // preparation.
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
      // The source is searched after pointer up (`SpotHealResolver`): the committed stroke has
      // none, and the screen shows its trace until then.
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
        // History brush: the first use of a source writes its snapshot into the document together
        // with the stroke.
        final next = source?.writeInto(d) ?? d;
        return next.appendRetouchStroke(
          RetouchStroke(stroke: stroke, toolId: tool.toolId, toolVersion: version, data: data),
          newLayerId: layerId,
        );
      },
    ),
    traceColor: traceColor,
    // Heal depends on the boundary of the whole stroke and is not computed per frame: a trace
    // first, then each result when it is done.
    lags: tool == RetouchToolKind.heal,
    retouchReach: reach,
    traceOnly: tool == RetouchToolKind.spotHeal,
  );
}

/// Returns the trace color of the retouch tools, drawn by `LiveTraceLayer`: the theme color
/// [primary] at 25% opacity. Not the red of the mask overlay, which means a mask in this app.
Color retouchTraceColor(Color primary) => primary.withValues(alpha: 0.25);

/// Paints the retouch overlay: cursor and sample point. The preview area draws the stroke itself
/// (`LiveTraceLayer` and the live session). Fields are public for tests.
class RetouchOverlayPainter extends CustomPainter {
  final double radius;

  /// Brush tips ([BrushTip]) at the cursor and at the sample point. Null outside the domain: the
  /// cursor then draws nothing, and the sample point a circle of [radius].
  final BrushTip? tip;
  final BrushTip? sourceTip;
  final Offset? cursor;

  /// Position of the smoothed tip when it lags behind the cursor: a line runs to it from the center
  /// of the cursor ([brushLeashEnd]). Not drawn without a cursor.
  final Offset? leash;
  final Offset? source;
  final bool sampling;
  final Color primary;

  /// Length of one logical screen pixel in local coordinates, 1 / zoom. The overlay lies inside
  /// `InteractiveViewer`, so line widths and crosshair arms are multiplied by it to keep their size
  /// on screen. [radius] is the size of the brush and is not.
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

  /// Draws a crosshair with arms of 8 and lines of 1.5 screen pixels ([markScale]).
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
