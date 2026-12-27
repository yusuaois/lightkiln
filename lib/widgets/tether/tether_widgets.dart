import 'dart:async';
import 'dart:math' as math;
import 'dart:ui';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/gestures.dart';
import '../../core/theme/app_colors.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/models/tethered_shot.dart';
import '../../core/theme/app_typography.dart';
import '../../state/providers.dart';
import '../app/format_label.dart';
import 'camera_shutter_button.dart';

// ---- Status bar at the top ----
class TetherStatusBar extends ConsumerWidget {
  final String watchPath;
  final int shotCount;
  final DateTime? lastShotAt;
  final VoidCallback onStop;

  /// Disconnected camera that is expected back.
  final String? waitingFor;

  /// Connected camera, set by the portrait layout, which shows model and shutter button only in
  /// this row.
  final CameraState? camera;

  final bool preserveParams;
  final ValueChanged<bool> onPreserveChanged;

  const TetherStatusBar({
    super.key,
    required this.watchPath,
    required this.shotCount,
    required this.lastShotAt,
    required this.onStop,
    this.waitingFor,
    this.camera,
    required this.preserveParams,
    required this.onPreserveChanged,
  });

  String get _count => shotCount == 1 ? tr('shotCountOne') : tr('shotCount', args: ['$shotCount']);

  String _ago(DateTime t) {
    final s = DateTime.now().difference(t).inSeconds;
    if (s < 5) return tr("justNow");
    if (s < 60) return tr("secondsAgo", args: [s.toString()]);
    final m = s ~/ 60;
    if (m < 60) return tr("minutesAgo", args: [m.toString()]);
    return tr("hoursAgo", args: [(m ~/ 60).toString()]);
  }

  String? get _waiting => waitingFor == null ? null : tr('cameraWaiting', args: [waitingFor!]);

  Color get _dotColor => waitingFor == null ? AppColors.success : AppColors.warning;

  /// Flashes when the camera shutter is pressed.
  Color get _titleColor => camera?.shutterFlash ?? false ? AppColors.success : AppColors.text;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(tickerProvider);
    final size = MediaQuery.sizeOf(context);
    // The variant with the folder path needs width, in proportion to the system font size.
    final compact = size.shortestSide < 600 || size.width < MediaQuery.textScalerOf(context).scale(560);
    return compact ? _buildPhone(context) : _buildDesktop(context);
  }

  Widget _buildPhone(BuildContext context) {
    final camera = this.camera;
    // The text about waiting for the camera already contains the model.
    final title = camera == null ? tr('settingsTether') : (_waiting == null ? camera.modelName : null);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: const BoxDecoration(color: Colors.transparent),
      child: Row(
        children: [
          _PulsingDot(color: _dotColor),
          const SizedBox(width: 8),
          Expanded(
            child: Text.rich(
              TextSpan(
                children: [
                  if (title != null) ...[
                    TextSpan(
                      text: title,
                      style: TextStyle(color: _titleColor, fontWeight: FontWeight.w600),
                    ),
                    const WidgetSpan(child: SizedBox(width: 8)),
                  ],
                  TextSpan(
                    text:
                        _waiting ??
                        '$_count'
                            '${lastShotAt == null ? '' : ' · ${_ago(lastShotAt!)}'}',
                  ),
                ],
              ),
              style: AppTypography.label.copyWith(
                color: AppColors.text2,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (camera != null) const CameraShutterButton(size: 40, iconSize: 18),
          IconButton(
            iconSize: 18,
            padding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
            tooltip: preserveParams ? tr("preserveMode") : tr("isolateMode"),
            onPressed: () => onPreserveChanged(!preserveParams),
            icon: Icon(
              preserveParams ? Icons.link_rounded : Icons.link_off_rounded,
              color: preserveParams
                  ? AppColors.text
                  : AppColors.warning.withValues(alpha: 0.85),
            ),
          ),
          IconButton(
            iconSize: 18,
            padding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
            tooltip: tr("stopCameraTether"),
            onPressed: onStop,
            icon: const Icon(
              Icons.stop_circle_outlined,
              color: AppColors.error,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDesktop(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
      decoration: const BoxDecoration(color: Colors.transparent),
      child: Row(
        children: [
          _PulsingDot(color: _dotColor),
          const SizedBox(width: 10),
          Text(
            tr('settingsTether'),
            style: AppTypography.label.copyWith(
              color: _titleColor,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              _waiting ?? watchPath,
              style: AppTypography.label.copyWith(
                color: AppColors.text2,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: 12),
          Text(
            '$_count'
            '${lastShotAt == null ? '' : ' · ${_ago(lastShotAt!)}'}',
            style: AppTypography.label.copyWith(
              color: AppColors.text2,
            ),
          ),
          const SizedBox(width: 14),

          if (camera != null) const CameraShutterButton(size: 40, iconSize: 18),
          _PreserveToggle(
            preserved: preserveParams,
            onChanged: onPreserveChanged,
          ),
          const SizedBox(width: 6),

          TextButton.icon(
            onPressed: onStop,
            icon: const Icon(Icons.stop_circle_outlined, size: 14),
            label: Text(tr("stop"), style: AppTypography.label),
            style: TextButton.styleFrom(
              foregroundColor: AppColors.error,
              visualDensity: VisualDensity.compact,
            ),
          ),
        ],
      ),
    );
  }
}

class _PreserveToggle extends StatelessWidget {
  final bool preserved;
  final ValueChanged<bool> onChanged;
  const _PreserveToggle({required this.preserved, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    final color = preserved
        ? AppColors.text
        : AppColors.warning.withValues(alpha: 0.85);
    return Tooltip(
      message: preserved
          ? tr("preserveModeDescription")
          : tr("isolateModeDescription"),
      child: TextButton.icon(
        onPressed: () => onChanged(!preserved),
        icon: Icon(
          preserved ? Icons.link_rounded : Icons.link_off_rounded,
          size: 14,
          color: color,
        ),
        label: Text(
          preserved ? tr("preserveMode") : tr("isolateMode"),
          style: AppTypography.label.copyWith(color: color),
        ),
        style: TextButton.styleFrom(
          visualDensity: VisualDensity.compact,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        ),
      ),
    );
  }
}

class _PulsingDot extends StatefulWidget {
  final Color color;
  const _PulsingDot({required this.color});
  @override
  State<_PulsingDot> createState() => _PulsingDotState();
}

class _PulsingDotState extends State<_PulsingDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 1),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: AnimatedBuilder(
        animation: _c,
        builder: (_, _) => Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(
            color: widget.color.withValues(alpha: 0.4 + 0.6 * _c.value),
            shape: BoxShape.circle,
            boxShadow: [
              BoxShadow(
                color: widget.color.withValues(alpha: 0.4 * _c.value),
                blurRadius: 6,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ---- Thumbnail strip at the bottom ----
class TetherThumbStrip extends StatefulWidget {
  final List<TetheredShot> shots;
  final TetheredShot? activeShot;
  final ValueChanged<TetheredShot> onSelect;
  final bool multiSelectMode;
  final List<TetheredShot> selectedShots;
  final Axis axis;

  const TetherThumbStrip({
    super.key,
    required this.shots,
    required this.activeShot,
    required this.onSelect,
    this.multiSelectMode = false,
    this.selectedShots = const [],
    this.axis = Axis.horizontal,
  });

  @override
  State<TetherThumbStrip> createState() => _TetherThumbStripState();
}

class _TetherThumbStripState extends State<TetherThumbStrip> {
  final ScrollController _scrollController = ScrollController();

  /// Fingers and mouse buttons down on the strip.
  int _pointers = 0;

  /// Runs for a moment after a wheel event.
  Timer? _wheel;

  @override
  void initState() {
    super.initState();
    _reveal(animate: false);
  }

  @override
  void didUpdateWidget(TetherThumbStrip old) {
    super.didUpdateWidget(old);
    if (widget.activeShot?.path != old.activeShot?.path) _reveal();
  }

  @override
  void dispose() {
    _wheel?.cancel();
    _scrollController.dispose();
    super.dispose();
  }

  // Size of a thumbnail with its margins.
  double get _extent => widget.axis == Axis.vertical ? 62 : 118;

  EdgeInsets get _padding => const EdgeInsets.symmetric(horizontal: 12, vertical: 8);

  /// Maps between position in the strip and index of the photo. The horizontal strip is in reverse
  /// order.
  int _slot(int i) => widget.axis == Axis.vertical ? i : widget.shots.length - 1 - i;

  /// Scrolls the current photo to the middle when it is not completely visible. Does nothing while
  /// the strip is pressed or gliding, or just after a wheel event.
  void _reveal({bool animate = true}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients || _pointers > 0 || (_wheel?.isActive ?? false)) return;
      final position = _scrollController.position;
      final i = widget.shots.indexWhere((s) => s.path == widget.activeShot?.path);
      if (i < 0 || position.userScrollDirection != ScrollDirection.idle) return;
      final start = _slot(i) * _extent + (widget.axis == Axis.vertical ? _padding.top : _padding.left);
      final view = position.viewportDimension;
      if (start >= position.pixels && start + _extent <= position.pixels + view) return;
      final to = (start + (_extent - view) / 2).clamp(position.minScrollExtent, position.maxScrollExtent);
      if (animate) {
        position.animateTo(to, duration: const Duration(milliseconds: 200), curve: Curves.easeOut);
      } else {
        position.jumpTo(to);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final vertical = widget.axis == Axis.vertical;
    if (widget.shots.isEmpty) {
      if (vertical) return const SizedBox.shrink();
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        alignment: Alignment.center,
        child: Text(
          tr('filterNoMatch'),
          style: AppTypography.label.copyWith(color: AppColors.text3),
          textAlign: TextAlign.center,
        ),
      );
    }

    return Container(
      width: vertical ? 96 : null,
      height: vertical ? null : 92,
      decoration: const BoxDecoration(color: AppColors.inset),
      child: ScrollConfiguration(
        behavior: ScrollConfiguration.of(context).copyWith(
          dragDevices: {
            PointerDeviceKind.mouse,
            PointerDeviceKind.touch,
            PointerDeviceKind.trackpad,
          },
        ),
        child: Listener(
          onPointerDown: (_) => _pointers++,
          onPointerUp: (_) => _pointers--,
          onPointerCancel: (_) => _pointers--,
          onPointerSignal: (pointerSignal) {
            if (pointerSignal is PointerScrollEvent) {
              _wheel?.cancel();
              _wheel = Timer(const Duration(seconds: 1), () {});
              final offset = pointerSignal.scrollDelta.dy;
              final target = _scrollController.offset + offset;
              _scrollController.jumpTo(
                target.clamp(0.0, _scrollController.position.maxScrollExtent),
              );
            }
          },
          child: ListView.builder(
            controller: _scrollController,
            scrollDirection: widget.axis,
            reverse: !vertical,
            padding: _padding,
            itemExtent: _extent,
            itemCount: widget.shots.length,
            itemBuilder: (ctx, i) => _buildItem(i, vertical),
          ),
        ),
      ),
    );
  }

  Widget _buildItem(int i, bool vertical) {
    final shot = widget.shots[_slot(i)];
    return Tooltip(
      message: shot.filename,
      // Not while the mouse only passes over the strip.
      waitDuration: const Duration(milliseconds: 500),
      child: _buildThumb(shot, vertical),
    );
  }

  Widget _buildThumb(TetheredShot shot, bool vertical) {
    final isActive = shot == widget.activeShot;
    final isPicked = widget.selectedShots.contains(shot);

    return Padding(
      padding: vertical
          ? const EdgeInsets.symmetric(vertical: 4)
          : const EdgeInsets.symmetric(horizontal: 4),
      child: GestureDetector(
        onTap: () => widget.onSelect(shot),
        child: Stack(
          children: [
            AnimatedContainer(
              duration: const Duration(milliseconds: 120),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(4),
                border: Border.all(
                  color: isPicked
                      ? Theme.of(context).colorScheme.primary
                      : (isActive && !widget.multiSelectMode
                            ? Theme.of(context).colorScheme.primary
                            : Colors.transparent),
                  width: 2,
                ),
              ),
              padding: const EdgeInsets.all(2),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(2),
                child: SizedBox(
                  width: vertical ? 76 : 110,
                  height: vertical ? 54 : 70,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      if (shot.thumbnail != null)
                        RawImage(image: shot.thumbnail, fit: BoxFit.cover)
                      else
                        Container(
                          color: AppColors.hairline,
                          alignment: Alignment.center,
                          child: shot.error != null
                              ? Icon(
                                  Icons.broken_image_outlined,
                                  size: 18,
                                  color: AppColors.error.withValues(
                                    alpha: 0.6,
                                  ),
                                )
                              : const SizedBox(
                                  width: 14,
                                  height: 14,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 1.5,
                                  ),
                                ),
                        ),
                      if (widget.multiSelectMode && !isPicked)
                        Container(color: Colors.black.withValues(alpha: 0.35)),
                      Positioned(left: 3, top: 3, child: FormatLabel(shot.path)),
                      if (shot.rating > 0)
                        Positioned(
                          left: 3,
                          bottom: 3,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: List.generate(
                              math.min(shot.rating, 5),
                              (_) => const Icon(
                                Icons.star,
                                size: 9,
                                color: AppColors.warning,
                              ),
                            ),
                          ),
                        ),
                      if (shot.flag != ShotFlag.none)
                        Positioned(
                          top: 3,
                          right: 3,
                          child: Icon(
                            shot.flag == ShotFlag.pick
                                ? Icons.flag
                                : Icons.flag_outlined,
                            size: 12,
                            color: shot.flag == ShotFlag.pick
                                ? AppColors.success
                                : AppColors.error,
                          ),
                        ),
                      if (widget.multiSelectMode && isActive)
                        Positioned(
                          left: 4,
                          bottom: 4,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.6),
                              borderRadius: BorderRadius.circular(2),
                            ),
                            child: Text(
                              tr('thumbCurrent'),
                              // Thumbnails do not grow with the system font size.
                              textScaler: TextScaler.noScaling,
                              style: AppTypography.caption.copyWith(
                                color: AppColors.text,
                                letterSpacing: 0.5,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
            if (widget.multiSelectMode)
              Positioned(
                top: 4,
                right: 4,
                child: Container(
                  width: 18,
                  height: 18,
                  decoration: BoxDecoration(
                    color: isPicked
                        ? Theme.of(context).colorScheme.primary
                        : Colors.black.withValues(alpha: 0.55),
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: isPicked
                          ? AppColors.text
                          : AppColors.text2,
                      width: 1.5,
                    ),
                  ),
                  child: isPicked
                      ? Icon(
                          Icons.check,
                          size: 11,
                          color: Theme.of(context).colorScheme.onPrimary,
                        )
                      : null,
                ),
              ),
          ],
        ),
      ),
    );
  }
}
