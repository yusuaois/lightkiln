import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_typography.dart';
import '../../state/providers.dart';
import 'app_icon.dart';
import 'file_name_text.dart';

/// Draws the title bar of the desktop window where the app does that, see [WindowFrameState.isCustom]. For
/// [MaterialApp.builder].
///
/// The bar is part of the page, which puts its buttons there with a [TitleBar] or a `PageBar`. To other pages it is a
/// padding at the top, like the status bar of a phone. Narrow windows and the fullscreen preview have a thin strip above
/// the page instead. The window buttons are on top of everything, so they also work while a dialog is open.
class WindowFrame extends ConsumerWidget {
  const WindowFrame({super.key, required this.child});

  final Widget child;

  /// For [MaterialApp.navigatorObservers].
  static NavigatorObserver get observer => _menus;
  static final _menus = _Menus();

  @override
  Widget build(BuildContext context, WidgetRef ref) =>
      ref.watch(windowFrameProvider.select((frame) => frame.isCustom)) ? _Frame(child: child) : child;
}

/// Whether the develop page uses its vertical layout.
///
/// Below 600 the horizontal layout leaves the photo less than 100 px. Tall windows (foldables) need more width before it
/// beats the vertical layout.
bool isNarrowWindow(BuildContext context) {
  // Not of the page, which is lower with a strip above it.
  final size = _Scope.maybeOf(context)?.window ?? MediaQuery.sizeOf(context);
  return size.width < (size.width > size.height ? 600 : 720);
}

class _Frame extends ConsumerStatefulWidget {
  const _Frame({required this.child});

  final Widget child;

  @override
  ConsumerState<_Frame> createState() => _FrameState();
}

class _FrameState extends ConsumerState<_Frame> {
  static const _stripHeight = 30.0, _lowStripHeight = 22.0; // The second when maximized, as in Windows

  final _dragAreas = <_WindowDragAreaState>{};
  final _buttons = GlobalKey();
  late final AppLifecycleListener _lifecycle;
  bool _isActive = true;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onStateChange: (state) => setState(() => _isActive = state == AppLifecycleState.resumed),
    );
    ref.read(windowFrameProvider.notifier).attach();
    WidgetsBinding.instance.addPostFrameCallback(_sendAreas);
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  /// Runs after every frame, because the areas move with their pages.
  void _sendAreas(Duration _) {
    if (!mounted) return;
    // Before the rest, so that it goes on after an error.
    WidgetsBinding.instance.addPostFrameCallback(_sendAreas);
    final ratio = MediaQuery.devicePixelRatioOf(context);
    Rect inWindow(BuildContext context) {
      final box = context.findRenderObject()! as RenderBox;
      final Rect(:left, :top, :right, :bottom) = box.localToGlobal(Offset.zero) & box.size;
      return Rect.fromLTRB(left * ratio, top * ratio, right * ratio, bottom * ratio);
    }

    final buttons = inWindow(_buttons.currentContext!);
    final areas = [
      for (final area in _dragAreas)
        if (!area.isCovered) inWindow(area.context),
    ];
    ref
        .read(windowFrameProvider.notifier)
        .setAreas(
          buttons,
          WindowFrame._menus.isOpen
              ? const []
              : areas.isEmpty
              ? [Rect.fromLTRB(0, 0, buttons.left, buttons.bottom)]
              : areas,
        );
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final isFullscreen = ref.watch(fullscreenPreviewProvider);
    final hasStrip = isFullscreen || isNarrowWindow(context);
    final isLow = isFullscreen && ref.watch(windowFrameProvider.select((frame) => frame.isMaximized));
    final height = !hasStrip
        ? TitleBar.height
        : isLow
        ? _lowStripHeight
        : _stripHeight;
    return _Scope(
      window: media.size,
      isInPage: !hasStrip,
      isActive: _isActive,
      dragAreas: _dragAreas,
      child: Stack(
        children: [
          Positioned.fill(
            top: hasStrip ? height : 0,
            child: MediaQuery(
              data: hasStrip
                  ? media.copyWith(size: Size(media.size.width, (media.size.height - height).clamp(0, double.infinity)))
                  : media.copyWith(
                      padding: media.padding.copyWith(top: height),
                      viewPadding: media.viewPadding.copyWith(top: height),
                    ),
              child: widget.child,
            ),
          ),
          // For the tooltips.
          Positioned.fill(
            child: Overlay.wrap(
              child: Stack(
                children: [
                  if (hasStrip)
                    Positioned(
                      left: 0,
                      right: 0,
                      height: height,
                      child: _Strip(isFullscreen: isFullscreen),
                    ),
                  Positioned(
                    top: 0,
                    right: 0,
                    height: height,
                    child: _WindowButtons(key: _buttons),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Tells the pages about the title bar.
class _Scope extends InheritedWidget {
  const _Scope({
    required this.window,
    required this.isInPage,
    required this.isActive,
    required this.dragAreas,
    required super.child,
  });

  final Size window;
  final bool isInPage, isActive;
  final Set<_WindowDragAreaState> dragAreas;

  static _Scope? maybeOf(BuildContext context) => context.dependOnInheritedWidgetOfExactType();

  @override
  bool updateShouldNotify(_Scope old) =>
      window != old.window || isInPage != old.isInPage || isActive != old.isActive || dragAreas != old.dragAreas;
}

/// Knows whether a menu is open. A click on the title bar then has to close it, not to drag the window.
class _Menus extends NavigatorObserver {
  Route<dynamic>? _last;

  bool get isOpen => _last?.isActive ?? false;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    // Dialogs and sheets dim the page, menus do not.
    if (route is PopupRoute && route.barrierColor == null) _last = route;
  }
}

/// A page whose top is in the title bar of the window, if [isInPage]: the app icon, then [child] up to the window
/// buttons.
class TitleBar extends StatelessWidget {
  const TitleBar({super.key, required this.child, required this.body});

  final Widget child, body;

  static const height = AppSpacing.hitTouch;

  /// Width of the window buttons, which pages keep free.
  static const buttonsWidth = 3 * _WindowButtons.width;

  static bool isInPage(BuildContext context) => _Scope.maybeOf(context)?.isInPage ?? false;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      SizedBox(
        height: height,
        child: Row(
          children: [
            const WindowDragArea(
              child: Padding(
                padding: EdgeInsets.only(left: 14, right: 10),
                child: Center(child: AppIcon(size: 20)),
              ),
            ),
            Expanded(child: child),
            const SizedBox(width: buttonsWidth),
          ],
        ),
      ),
      Expanded(
        child: MediaQuery.removePadding(context: context, removeTop: true, child: body),
      ),
    ],
  );
}

/// A part of the title bar that drags the window. Nothing in [child] can be clicked.
class WindowDragArea extends StatefulWidget {
  const WindowDragArea({super.key, required this.child});

  final Widget child;

  @override
  State<WindowDragArea> createState() => _WindowDragAreaState();
}

class _WindowDragAreaState extends State<WindowDragArea> {
  Set<_WindowDragAreaState>? _areas;

  /// Whether another page is above the one of this area.
  bool isCovered = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    isCovered = !TickerMode.valuesOf(context).enabled;
    _areas = _Scope.maybeOf(context)?.dragAreas?..add(this);
  }

  @override
  void dispose() {
    _areas?.remove(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// The name of a file or of the app in the middle of the window, or as near as the free space allows. For an area that
/// ends at the window buttons.
class WindowTitle extends StatelessWidget {
  const WindowTitle(this.name, {super.key, required this.color});

  final String name;
  final Color color;

  @override
  Widget build(BuildContext context) => CustomSingleChildLayout(
    delegate: _InWindow(MediaQuery.sizeOf(context).width),
    child: FileNameText(name, style: AppTypography.label.copyWith(color: _dimmed(context, color, AppColors.text3))),
  );
}

class _InWindow extends SingleChildLayoutDelegate {
  const _InWindow(this.window);

  final double window;

  static const _margin = AppSpacing.lg;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      constraints.loosen().deflate(const EdgeInsets.symmetric(horizontal: _margin));

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final middle = size.width + TitleBar.buttonsWidth - window / 2;
    final last = size.width - _margin - childSize.width;
    return Offset(
      last > _margin ? (middle - childSize.width / 2).clamp(_margin, last) : _margin,
      (size.height - childSize.height) / 2,
    );
  }

  @override
  bool shouldRelayout(_InWindow old) => window != old.window;
}

/// Returns [inactive] while the window is in the background.
Color _dimmed(BuildContext context, Color active, Color inactive) =>
    _Scope.maybeOf(context)?.isActive ?? true ? active : inactive;

/// The title bar above a page: the icon and the name of the app, in the fullscreen preview also the photo.
class _Strip extends ConsumerWidget {
  const _Strip({required this.isFullscreen});

  final bool isFullscreen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final photo = isFullscreen ? ref.watch(activeFilePathProvider) : null;
    return Material(
      color: isFullscreen ? AppColors.pureBlack : AppColors.surround,
      child: Padding(
        padding: const EdgeInsets.only(right: TitleBar.buttonsWidth),
        // Larger text does not fit into the height.
        child: MediaQuery.withClampedTextScaling(
          maxScaleFactor: 1.25,
          child: LayoutBuilder(
            builder: (context, box) => Row(
              children: [
                if (box.maxWidth > 180) ...[
                  const SizedBox(width: AppSpacing.md),
                  const AppIcon(size: 16),
                  const SizedBox(width: AppSpacing.sm),
                  Text(
                    'Lightkiln',
                    style: AppTypography.label.copyWith(color: _dimmed(context, AppColors.text2, AppColors.text3)),
                  ),
                ],
                Expanded(
                  child: photo == null ? const SizedBox() : WindowTitle(p.basename(photo), color: AppColors.text),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Minimize, maximize and close.
class _WindowButtons extends ConsumerWidget {
  const _WindowButtons({super.key});

  static const width = 46.0;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final WindowFrameState(:isMaximized, :maximizeButton) = ref.watch(windowFrameProvider);
    final window = ref.read(windowFrameProvider.notifier);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _WindowButton(_Glyph.minimize, tr('windowMinimize'), window.minimize),
        _WindowButton(
          isMaximized ? _Glyph.restore : _Glyph.maximize,
          tr(isMaximized ? 'windowRestore' : 'windowMaximize'),
          window.toggleMaximize,
          state: maximizeButton,
        ),
        _WindowButton(_Glyph.close, tr('close'), window.close),
      ],
    );
  }
}

class _WindowButton extends StatefulWidget {
  const _WindowButton(this.glyph, this.tooltip, this.onPressed, {this.state = WindowButtonState.idle});

  final _Glyph glyph;
  final String tooltip;
  final VoidCallback onPressed;

  /// Set while the system has the mouse.
  final WindowButtonState state;

  @override
  State<_WindowButton> createState() => _WindowButtonState();
}

class _WindowButtonState extends State<_WindowButton> {
  bool _isHovered = false, _isPressed = false;

  @override
  Widget build(BuildContext context) {
    final isPressed = _isPressed || widget.state == WindowButtonState.pressed;
    final isHovered = _isHovered || widget.state == WindowButtonState.hovered;
    final isClose = widget.glyph == _Glyph.close;
    final ratio = MediaQuery.devicePixelRatioOf(context);
    return Tooltip(
      message: widget.tooltip,
      child: MouseRegion(
        onEnter: (_) => setState(() => _isHovered = true),
        onExit: (_) => setState(() => _isHovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (_) => setState(() => _isPressed = true),
          onTapUp: (_) => setState(() => _isPressed = false),
          onTapCancel: () => setState(() => _isPressed = false),
          onTap: widget.onPressed,
          child: CustomPaint(
            // Whole pixels, for sharp lines.
            size: Size((_WindowButtons.width * ratio).floorToDouble() / ratio, double.infinity),
            painter: _GlyphPainter(
              widget.glyph,
              color: isClose && (isHovered || isPressed)
                  ? AppColors.textPrimary
                  : _dimmed(context, AppColors.text2, isHovered ? AppColors.text2 : AppColors.textOff),
              background: isClose
                  ? AppColors.windowClose.withValues(alpha: isPressed ? 0.8 : (isHovered ? 1 : 0))
                  : isPressed
                  ? AppColors.subtleBorder
                  : isHovered
                  ? AppColors.hairline
                  : Colors.transparent,
              ratio: ratio,
            ),
          ),
        ),
      ),
    );
  }
}

enum _Glyph { minimize, maximize, restore, close }

class _GlyphPainter extends CustomPainter {
  const _GlyphPainter(this.glyph, {required this.color, required this.background, required this.ratio});

  final _Glyph glyph;
  final Color color, background;
  final double ratio;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = background);

    // In pixels of the screen, so that the lines are sharp at any scale.
    final line = ratio.floorToDouble().clamp(1.0, double.infinity);
    final edge = (10 * ratio).roundToDouble();
    final left = ((size.width * ratio - edge) / 2).floorToDouble();
    final top = ((size.height * ratio - edge) / 2).floorToDouble();
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = line;
    final box = (Offset.zero & Size.square(edge)).deflate(line / 2);
    final radius = Radius.circular(1.5 * ratio);
    canvas
      ..save()
      ..scale(1 / ratio)
      ..translate(left, top);
    switch (glyph) {
      case _Glyph.minimize:
        final y = (edge / 2).floorToDouble() + line / 2;
        canvas.drawLine(Offset(0, y), Offset(edge, y), paint);
      case _Glyph.maximize:
        canvas.drawRRect(RRect.fromRectAndRadius(box, radius), paint);
      case _Glyph.restore:
        // A window in front, and the top right corner of the one behind it.
        final shift = (2 * ratio).roundToDouble();
        final front = Rect.fromLTRB(box.left, box.top + shift, box.right - shift, box.bottom);
        canvas
          ..drawRRect(RRect.fromRectAndRadius(front, radius), paint)
          ..drawPath(
            Path()
              ..moveTo(box.left + shift, box.top)
              ..lineTo(box.right - radius.x, box.top)
              ..arcToPoint(Offset(box.right, box.top + radius.y), radius: radius)
              ..lineTo(box.right, box.bottom - shift),
            paint,
          );
      case _Glyph.close:
        canvas
          ..drawLine(Offset.zero, Offset(edge, edge), paint)
          ..drawLine(Offset(edge, 0), Offset(0, edge), paint);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_GlyphPainter old) =>
      glyph != old.glyph || color != old.color || background != old.background || ratio != old.ratio;
}
