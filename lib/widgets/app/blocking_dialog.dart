import 'dart:async';

import 'package:flutter/material.dart';

/// Shows a dialog that neither the back key nor a tap outside closes, and returns the function that
/// closes it.
///
/// That removes only this dialog, not pages above it, and may be called repeatedly.
VoidCallback showBlockingDialog(BuildContext context, WidgetBuilder builder) {
  final navigator = Navigator.of(context, rootNavigator: true);
  final route = DialogRoute<void>(
    context: context,
    barrierDismissible: false,
    themes: InheritedTheme.capture(from: context, to: navigator.context),
    builder: (context) => PopScope(canPop: false, child: builder(context)),
  );
  unawaited(navigator.push(route));
  return () {
    if (route.isCurrent) {
      navigator.pop();
    } else if (route.isActive) {
      navigator.removeRoute(route);
    }
  };
}
