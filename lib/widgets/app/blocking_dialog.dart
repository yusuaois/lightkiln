import 'dart:async';

import 'package:flutter/material.dart';

/// 盖上一个返回键、点旁边都关不掉的对话框，回收起它的函数。
///
/// 收起的只是它自己这一层：上面还开着别的页面时不动别的，它已经不在了时什么都不做。可以调多次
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
