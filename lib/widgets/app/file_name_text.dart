import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

/// A file name in one line, shortened in the middle when it does not fit ([shortenFileName]). Hover
/// or long press then shows the full name.
class FileNameText extends StatelessWidget {
  final String name;
  final TextStyle style;
  const FileNameText(this.name, {super.key, required this.style});

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      // Measure with the same settings as Text draws: size, bold text and the locale for font
      // selection.
      final painter = TextPainter(
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
        locale: Localizations.maybeLocaleOf(context),
        maxLines: 1,
      );
      var measured = DefaultTextStyle.of(context).style.merge(style);
      if (MediaQuery.boldTextOf(context)) measured = measured.copyWith(fontWeight: FontWeight.bold);
      final shown = shortenFileName(name, (s) {
        painter
          ..text = TextSpan(text: s, style: measured)
          ..layout();
        return painter.width <= box.maxWidth;
      });
      painter.dispose();
      final full = shown == name;
      final text = Text(shown, semanticsLabel: full ? null : name, maxLines: 1, softWrap: false, style: style);
      return full ? text : Tooltip(message: name, excludeFromSemantics: true, child: text);
    },
  );
}

/// Shortens [name] in the middle until it [fits].
///
/// Keeps the extension and the 4 characters before it, where burst photos differ. Gives up those
/// characters next, and returns an empty string when not even the extension fits.
String shortenFileName(String name, bool Function(String) fits) {
  if (fits(name)) return name;
  final ext = p.extension(name);
  final stem = name.substring(0, name.length - ext.length).characters;
  String cut(int head, int tail) => '${stem.take(head)}…${stem.takeLast(tail)}$ext';

  var tail = math.max(0, math.min(4, stem.length - 1));
  while (!fits(cut(0, tail))) {
    if (tail == 0) return '';
    tail--;
  }
  // Keep as much of the start as fits, but drop at least one character.
  var head = 0, most = math.max(0, stem.length - tail - 1);
  while (head < most) {
    final mid = (head + most + 1) ~/ 2;
    if (fits(cut(mid, tail))) {
      head = mid;
    } else {
      most = mid - 1;
    }
  }
  return cut(head, tail);
}
