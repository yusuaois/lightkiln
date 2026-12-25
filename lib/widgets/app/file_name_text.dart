import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

/// 一行文件名，放不下时省略中间（[shortenFileName]）；省略了的，悬停或长按看全名
class FileNameText extends StatelessWidget {
  final String name;
  final TextStyle style;
  const FileNameText(this.name, {super.key, required this.style});

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      // 量的时候和 Text 画的时候用同一套：字号、粗体、挑字体用的地区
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

/// [name] 省略中间，直到 [fits]。扩展名和它前面的 4 个字留着：连拍的照片只差在末尾那几位。
/// 还放不下就从这 4 个字里减；连扩展名都放不下时是空的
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
  // 前面留放得下的最多的字，至少省掉一个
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
