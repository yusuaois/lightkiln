import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/icon_style_state.dart';

/// The icon of the app, in the style that the user has chosen or in [style].
class AppIcon extends ConsumerWidget {
  const AppIcon({super.key, required this.size, this.style});

  final double size;
  final IconStyle? style;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final IconStyle style = this.style ?? ref.watch(iconStyleProvider);
    return Image.asset(size < 32 ? style.smallAsset : style.asset, width: size, height: size);
  }
}
