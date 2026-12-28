import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show PointMode;

import 'package:easy_localization/easy_localization.dart' hide TextDirection;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_typography.dart';
import '../../services/permission/notification_permission_service.dart';
import '../../services/permission/storage_permission_service.dart';
import '../../state/providers.dart';
import '../app/app_icon.dart';
import 'tour_steps.dart';

/// Shows the tour over [child], the develop page, while [tourSeenProvider] is false: when the app opens for the first
/// time, and again from the settings.
class TourStarter extends ConsumerStatefulWidget {
  const TourStarter({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<TourStarter> createState() => _TourStarterState();
}

class _TourStarterState extends ConsumerState<TourStarter> {
  @override
  void initState() {
    super.initState();
    ref.listenManual(tourSeenProvider, fireImmediately: true, (_, seen) {
      if (!seen) WidgetsBinding.instance.addPostFrameCallback((_) => mounted ? showTour(context) : null);
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Shows a welcome card, on Android with the permissions, and then [tourSteps] one after the other over the develop
/// page below [context].
///
/// Most buttons exist only with a photo, so without one a sample is open meanwhile. If it cannot be opened, the tour
/// shows the buttons that are there.
Future<void> showTour(BuildContext context) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final sample = container.read(shotsNotifierProvider).isEmpty ? _openSample(container) : null;
  // Not a dialog route, which takes only half of a folded screen.
  final route = PageRouteBuilder<void>(
    opaque: false,
    barrierDismissible: true, // With Esc. The tour itself covers the barrier.
    transitionsBuilder: (_, animation, _, tour) => FadeTransition(opacity: animation, child: tour),
    pageBuilder: (_, _, _) => _Tour(page: context as Element, sample: sample),
  );
  unawaited(Navigator.of(context).push(route));
  await route.completed; // It has faded out.
  await container.read(tourSeenProvider.notifier).set(true);
  final path = await sample;
  if (path != null) container.read(shotsNotifierProvider.notifier).remove(path);
}

/// Returns the path of the sample, or null when it cannot be opened.
Future<String?> _openSample(ProviderContainer container) async {
  try {
    final folder = await (await getTemporaryDirectory()).createTemp('tour');
    final file = File(p.join(folder.path, 'sample.jpg'));
    await file.writeAsBytes((await rootBundle.load('assets/tour/sample.jpg')).buffer.asUint8List());
    await container.read(shotsNotifierProvider.notifier).addFiles([file.path], anyMode: true);
    return file.path;
  } catch (e) {
    debugPrint('[Tour] No sample: $e');
    return null;
  }
}

class _Tour extends ConsumerStatefulWidget {
  const _Tour({required this.page, required this.sample});

  /// The page with the buttons.
  final Element page;

  /// The path of the sample when it is open, or null when it cannot be opened. No future with a photo of the user.
  final Future<String?>? sample;

  @override
  ConsumerState<_Tour> createState() => _TourState();
}

class _TourState extends ConsumerState<_Tour> {
  /// Index in [tourSteps], or -1 for the welcome card.
  int _at = -1;

  /// Areas of the buttons on the screen, by index in [tourSteps].
  Map<int, Rect> _areas = const {};

  /// Whether the steps wait for the sample.
  late bool _opensSample = widget.sample != null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback(_follow);
    widget.sample?.then((path) {
      if (path == null && mounted) setState(() => _opensSample = false);
    });
  }

  /// Looks for the buttons after every frame: they move when a photo opens, the window changes or the phone is turned.
  void _follow(Duration _) {
    if (!mounted) return;
    final areas = _find();
    if (!mapEquals(areas, _areas)) setState(() => _areas = areas);
    WidgetsBinding.instance.addPostFrameCallback(_follow);
  }

  Map<int, Rect> _find() {
    final page = widget.page.findRenderObject()! as RenderBox;
    Rect area(Element element) {
      final box = element.findRenderObject()! as RenderBox;
      return MatrixUtils.transformRect(box.getTransformTo(page), Offset.zero & box.size);
    }

    final areas = <int, Rect>{};
    void visit(Element element) {
      if (element.widget case Icon(:final icon?)) {
        final i = tourSteps.indexWhere((step) => step.icon == icon);
        if (i >= 0 && !areas.containsKey(i)) {
          // Not scrolled away or covered.
          final hit = BoxHitTestResult();
          page.hitTest(hit, position: area(element).center);
          if (hit.path.any((entry) => entry.target == element.renderObject)) {
            var button = element;
            element.visitAncestorElements((e) {
              final found = tourSteps[i].wholeRow ? e.widget is Scrollable : e.widget is InkResponse;
              if (found) button = e;
              return !found;
            });
            areas[i] = area(button).inflate(AppSpacing.xs);
          }
        }
      }
      element.visitChildren(visit);
    }

    widget.page.visitChildren(visit);
    return areas;
  }

  @override
  Widget build(BuildContext context) {
    final steps = _areas.keys.toList()..sort();
    final waits = _at < 0 || _opensSample && ref.watch(imageNotifierProvider).value == null;
    final now = waits ? null : steps.where((i) => i >= _at).firstOrNull ?? steps.lastOrNull;
    final isLast = now == steps.lastOrNull;
    void end() => Navigator.of(context).pop();
    return TourSpotlight(
      area: _areas[now],
      padding: MediaQuery.paddingOf(context),
      child: now == null
          ? _Card(
              icon: const AppIcon(size: 48),
              name: tr('tourWelcome'),
              text: tr(cameraTetheringSupported ? 'tourWelcomeText' : 'tourWelcomeTextNoCamera'),
              body: defaultTargetPlatform == TargetPlatform.android ? const _Permissions() : null,
              onSkip: end,
              next: tr('tourStart'),
              onNext: () => setState(() => _at = 0),
            )
          : _Card(
              name: tr(tourSteps[now].name),
              text: tr(tourSteps[now].textHere),
              count: '${steps.indexOf(now) + 1} / ${steps.length}',
              onSkip: isLast ? null : end,
              next: tr(isLast ? 'done' : 'tourNext'),
              onNext: isLast ? end : () => setState(() => _at = now + 1),
            ),
    );
  }
}

class _Card extends StatelessWidget {
  const _Card({
    this.icon,
    required this.name,
    required this.text,
    this.body,
    this.count = '',
    required this.onSkip,
    required this.next,
    required this.onNext,
  });

  final Widget? icon, body;
  final String name, text, count, next;
  final VoidCallback? onSkip, onNext;

  @override
  Widget build(BuildContext context) => Material(
    color: AppColors.surface,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(AppRadii.sheet),
      side: BorderSide(color: AppColors.lightBorder),
    ),
    child: Padding(
      padding: const EdgeInsets.all(AppSpacing.lg),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Flexible(
            child: SingleChildScrollView(
              child: Column(
                children: [
                  Row(
                    children: [
                      if (icon case final icon?) ...[icon, const SizedBox(width: AppSpacing.md)],
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(name, style: AppTypography.headline),
                            const SizedBox(height: AppSpacing.xs),
                            Text(text, style: AppTypography.body.copyWith(color: AppColors.text2)),
                          ],
                        ),
                      ),
                    ],
                  ),
                  if (body case final body?) ...[const SizedBox(height: AppSpacing.md), body],
                ],
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          Row(
            children: [
              Text(count, style: AppTypography.label.copyWith(color: AppColors.text3)),
              Expanded(
                child: OverflowBar(
                  alignment: MainAxisAlignment.end,
                  overflowAlignment: OverflowBarAlignment.end,
                  spacing: AppSpacing.sm,
                  children: [
                    if (onSkip != null) TextButton(onPressed: onSkip, child: Text(tr('tourSkip'))),
                    FilledButton(autofocus: true, onPressed: onNext, child: Text(next)),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    ),
  );
}

class _Permissions extends StatefulWidget {
  const _Permissions();

  @override
  State<_Permissions> createState() => _PermissionsState();
}

class _PermissionsState extends State<_Permissions> {
  bool _files = false, _notifications = false;

  late final AppLifecycleListener _listener;

  @override
  void initState() {
    super.initState();
    // The user answers in a dialog or in the settings of the system.
    _listener = AppLifecycleListener(onResume: _check);
    _check();
  }

  @override
  void dispose() {
    _listener.dispose();
    super.dispose();
  }

  Future<void> _check() async {
    final files = await StoragePermissionService.isAllFilesAccessGranted();
    final notifications = await NotificationPermissionService.isGranted();
    if (!mounted) return;
    setState(() {
      _files = files;
      _notifications = notifications;
    });
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      _row(
        Icons.folder_outlined,
        'tourFiles',
        'tourFilesText',
        _files ? null : StoragePermissionService.requestAllFilesAccess,
      ),
      _row(
        Icons.notifications_outlined,
        'tourNotifications',
        'tourNotificationsText',
        _notifications ? null : NotificationPermissionService.request,
      ),
    ],
  );

  /// [ask] is null when granted.
  Widget _row(IconData icon, String name, String text, VoidCallback? ask) => Padding(
    padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
    child: Row(
      children: [
        Icon(icon, size: 20, color: AppColors.text2),
        const SizedBox(width: AppSpacing.md),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(tr(name), style: AppTypography.title),
              Text(tr(text), style: AppTypography.label.copyWith(color: AppColors.text3)),
            ],
          ),
        ),
        const SizedBox(width: AppSpacing.sm),
        ask == null
            ? const Padding(
                padding: EdgeInsets.all(AppSpacing.md),
                child: Icon(Icons.check, size: 20, color: AppColors.text2),
              )
            : OutlinedButton(onPressed: ask, child: Text(tr('tourAllow'))),
      ],
    ),
  );
}

/// Dims all but [area], circles it, and places [child] beside it with an arrow between them. Without an area the child
/// is in the center.
class TourSpotlight extends SingleChildRenderObjectWidget {
  const TourSpotlight({super.key, required this.area, required this.padding, required super.child});

  final Rect? area;
  final EdgeInsets padding;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderTourSpotlight(area, padding);

  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) => (renderObject as _RenderTourSpotlight)
    ..area = area
    ..padding = padding
    ..markNeedsLayout();
}

class _RenderTourSpotlight extends RenderShiftedBox {
  _RenderTourSpotlight(this.area, this.padding) : super(null);

  /// Between the circle and the card, for the arrow.
  static const _gap = 44.0;

  /// Gray, so that the dark page below stands out in the circle.
  static const _dim = Color(0xB3303030);

  Rect? area;
  EdgeInsets padding;

  Offset get _at => (child!.parentData! as BoxParentData).offset;

  @override
  void performLayout() {
    size = constraints.biggest;
    final free = (padding + const EdgeInsets.all(AppSpacing.lg)).deflateRect(Offset.zero & size);
    child!.layout(BoxConstraints(maxWidth: math.min(320, free.width), maxHeight: free.height), parentUsesSize: true);
    (child!.parentData! as BoxParentData).offset = _place(child!.size, free);
  }

  /// On the side toward the middle of the screen, or on the first one with room, if need be without the arrow.
  Offset _place(Size card, Rect free) {
    Offset inside(Offset at) => Offset(
      at.dx.clamp(free.left, math.max(free.left, free.right - card.width)),
      at.dy.clamp(free.top, math.max(free.top, free.bottom - card.height)),
    );
    final area = this.area;
    if (area == null) return inside(free.center - card.center(Offset.zero));
    final Offset(dx: x, dy: y) = area.center - card.center(Offset.zero);
    List<Offset> sides(double gap) {
      final below = Offset(x, area.bottom + gap), above = Offset(x, area.top - gap - card.height);
      final left = Offset(area.left - gap - card.width, y), right = Offset(area.right + gap, y);
      final upright = area.center.dy < size.height / 2 ? [below, above] : [above, below];
      final level = area.center.dx < size.width / 2 ? [right, left] : [left, right];
      return area.height > area.width * 1.5 ? [...level, ...upright] : [...upright, ...level];
    }

    for (final gap in [_gap, AppSpacing.xs]) {
      for (final at in sides(gap).map(inside)) {
        if (!(at & card).overlaps(area.inflate(gap - 1))) return at;
      }
    }
    return inside(sides(0).first);
  }

  @override
  bool hitTestSelf(Offset position) => true;

  @override
  void paint(PaintingContext context, Offset offset) {
    final canvas = context.canvas
      ..save()
      ..translate(offset.dx, offset.dy);
    final area = this.area;
    final hole = area == null ? null : RRect.fromRectAndRadius(area, Radius.circular(area.shortestSide / 2));
    final dim = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(Offset.zero & size);
    if (hole != null) dim.addRRect(hole);
    canvas.drawPath(dim, Paint()..color = _dim);
    if (hole != null) {
      final line = Paint()
        ..color = AppColors.text
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round;
      canvas.drawRRect(hole, line);
      _arrow(canvas, _at & child!.size, hole.outerRect, line);
    }
    canvas.restore();
    super.paint(context, offset);
  }

  /// Draws an arrow from [card] straight to [area], if there is room between them.
  void _arrow(Canvas canvas, Rect card, Rect area, Paint line) {
    final way = {
      const Offset(0, -1): card.top - area.bottom,
      const Offset(0, 1): area.top - card.bottom,
      const Offset(-1, 0): card.left - area.right,
      const Offset(1, 0): area.left - card.right,
    }.entries.where((e) => e.value > _gap - 1).firstOrNull?.key;
    if (way == null) return;
    final inner = card.deflate(AppRadii.sheet);
    final along = Offset(area.center.dx.clamp(inner.left, inner.right), area.center.dy.clamp(inner.top, inner.bottom));
    Offset edge(Rect r, double sign) => Offset(
      way.dx == 0 ? along.dx : r.center.dx + sign * way.dx * r.width / 2,
      way.dy == 0 ? along.dy : r.center.dy + sign * way.dy * r.height / 2,
    );
    final from = edge(card, 1) + way * 6, tip = edge(area, -1) - way * 6;
    final side = Offset(way.dy, way.dx) * 6, back = tip - way * 8;
    canvas
      ..drawLine(from, tip, line)
      ..drawPoints(PointMode.polygon, [back + side, tip, back - side], line);
  }
}
