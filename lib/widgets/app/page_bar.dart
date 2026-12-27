import 'package:flutter/material.dart';

import '../../core/theme/app_spacing.dart';
import 'window_frame.dart';

/// The bar at the top of a page, with a back button. In the title bar of the window, if that is part of the page.
class PageBar extends StatelessWidget implements PreferredSizeWidget {
  const PageBar({super.key, required this.title, this.actions = const []});

  final String title;
  final List<Widget> actions;

  @override
  Size get preferredSize => const Size.fromHeight(kToolbarHeight);

  @override
  Widget build(BuildContext context) {
    final text = Text(title);
    if (!TitleBar.isInPage(context)) return AppBar(title: text, actions: actions);
    // Without the box it would also fill the padding that stands for the title bar.
    return SizedBox(
      height: TitleBar.height,
      child: AppBar(
        primary: false,
        toolbarHeight: TitleBar.height,
        leadingWidth: TitleBar.height,
        titleSpacing: AppSpacing.xs,
        title: WindowDragArea(
          child: SizedBox(
            width: double.infinity,
            height: TitleBar.height,
            child: Align(alignment: Alignment.centerLeft, child: text),
          ),
        ),
        actions: [
          ...actions,
          const SizedBox(width: TitleBar.buttonsWidth),
        ],
      ),
    );
  }
}
