import 'package:flutter/material.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_typography.dart';

/// A handle at the right edge that shows while the photos move. Dragging it goes through all of them, with a [label] of
/// where the page is.
class ScrollHandle extends StatefulWidget {
  const ScrollHandle({super.key, required this.controller, required this.moving, required this.label});

  final ScrollController controller;

  /// Whether the photos move, or did a moment ago.
  final ValueNotifier<bool> moving;

  /// The label for the current position. Called in each frame of a drag.
  final String Function() label;

  @override
  State<ScrollHandle> createState() => _ScrollHandleState();
}

class _ScrollHandleState extends State<ScrollHandle> {
  static const _height = 52.0;

  bool _dragged = false;

  void _drag(double delta) {
    final position = widget.controller.position;
    final track = context.size!.height - _height;
    position.jumpTo((position.pixels + delta / track * position.maxScrollExtent).clamp(0, position.maxScrollExtent));
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.controller, widget.moving]),
    builder: (context, _) {
      final position = widget.controller.positions.singleOrNull;
      if (position == null || !position.hasContentDimensions) return const SizedBox();
      // A short page needs no handle.
      final shown = (widget.moving.value || _dragged) && position.maxScrollExtent > 3 * position.viewportDimension;
      return IgnorePointer(
        ignoring: !shown,
        child: AnimatedOpacity(
          opacity: shown ? 1 : 0,
          duration: const Duration(milliseconds: 200),
          child: Align(
            alignment: Alignment(1, 2 * (position.pixels / position.maxScrollExtent).clamp(0, 1) - 1),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_dragged) _bubble(),
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onVerticalDragStart: (_) => setState(() => _dragged = true),
                  onVerticalDragUpdate: (details) => _drag(details.delta.dy),
                  onVerticalDragEnd: (_) => setState(() => _dragged = false),
                  onVerticalDragCancel: () => setState(() => _dragged = false),
                  child: Padding(padding: const EdgeInsets.only(left: 10, right: 6), child: _handle()),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );

  Widget _handle() => Container(
    width: 36,
    height: _height,
    decoration: BoxDecoration(
      color: AppColors.raised,
      borderRadius: BorderRadius.circular(18),
      border: Border.all(color: AppColors.faintBorder),
    ),
    child: const Icon(Icons.unfold_more, size: 20, color: AppColors.text2),
  );

  Widget _bubble() => Container(
    padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg, vertical: AppSpacing.sm),
    decoration: BoxDecoration(color: AppColors.raised, borderRadius: BorderRadius.circular(18)),
    child: Text(widget.label(), style: AppTypography.title),
  );
}
