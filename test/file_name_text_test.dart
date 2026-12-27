// A file name that does not fit drops its middle and keeps the extension with a few characters
// before it. It never overflows or splits a character.
import 'dart:math' as math;

import 'package:lightkiln/core/theme/app_theme.dart';
import 'package:lightkiln/core/theme/app_typography.dart';
import 'package:lightkiln/widgets/app/file_name_text.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/roboto.dart';

void main() {
  /// Room for [n] characters.
  String cut(String name, int n) => shortenFileName(name, (s) => s.characters.length <= n);

  test('a name that fits is unchanged; otherwise the middle goes first, then the characters before the extension, then everything', () {
    expect(cut('DSC04512.ARW', 12), 'DSC04512.ARW');
    expect(cut('DSC04512.ARW', 11), 'DS…4512.ARW');
    expect(cut('DSC04512.ARW', 9), '…4512.ARW');
    expect(cut('DSC04512.ARW', 8), '…512.ARW');
    expect(cut('DSC04512.ARW', 5), '….ARW');
    expect(cut('DSC04512.ARW', 4), '');
    expect(cut('IMG_20261225_160312.jpg', 16), 'IMG_202…0312.jpg');
    expect(cut('DSC04512 海边的日落.jpg', 14), 'DSC04…边的日落.jpg');
  });

  test('very short names and names without an extension', () {
    expect(cut('a.jpeg', 5), '');
    expect(cut('ab.jpg', 5), '….jpg');
    expect(cut('IMG1.jpeg', 8), '…G1.jpeg');
    expect(cut('没有扩展名的名字', 7), '没有…名的名字');
  });

  test('a character made of several code points is not split', () {
    const family = '👨‍👩‍👧‍👦', flag = '🇫🇷', accent = 'e\u0301';
    final name = '$family$flag$accent$family$flag$accent$family$flag$accent.png';
    final whole = name.characters.toSet();
    for (var n = 0; n <= name.characters.length; n++) {
      expect(cut(name, n).characters.toSet().difference({...whole, '…'}), isEmpty, reason: '$n');
    }
  });

  test('any name at any width: never overflows, both ends are original, and the start keeps as much as fits', () {
    final rng = math.Random(1);
    const letters = 'aB3_海日👨‍👩‍👧‍👦 -';
    final alphabet = letters.characters.toList();
    for (var i = 0; i < 2000; i++) {
      final stem = [for (var k = rng.nextInt(20); k >= 0; k--) alphabet[rng.nextInt(alphabet.length)]].join();
      final name = '$stem${['.jpg', '.ARW', '.tiff', ''][rng.nextInt(4)]}';
      final n = rng.nextInt(26);
      final shown = cut(name, n);
      final reason = '"$name" $n: "$shown"';
      expect(shown.characters.length, lessThanOrEqualTo(n), reason: reason);
      if (name.characters.length <= n) {
        expect(shown, name);
      } else if (shown.isNotEmpty) {
        final [head, tail] = shown.split('…');
        expect(name, startsWith(head), reason: reason);
        expect(name, endsWith(tail), reason: reason);
        expect(shown.characters.length, n, reason: reason);
      }
    }
  });

  group('drawing', () {
    /// Shows [name] in a box [width] wide and returns the text drawn. [scale] and [bold] are the
    /// system font settings.
    Future<String> show(WidgetTester tester, String name, double width, {double scale = 1, bool bold = false}) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(customColorScheme(0xFF888888)),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale), boldText: bold),
            child: child!,
          ),
          home: Material(
            child: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(width: width, child: FileNameText(name, style: AppTypography.caption)),
            ),
          ),
        ),
      );
      return tester.widget<Text>(find.byType(Text)).data!;
    }

    for (final (scale, bold) in [(1.0, false), (1.3, false), (2.0, false), (1.0, true)]) {
      testWidgets('system font size $scale${bold ? ', bold' : ''}: measured as drawn, no overflow', (tester) async {
        if (!await loadRoboto(tester)) return;
        const name = 'IMG_20261225_160312.jpg';
        final lengths = <int>[];
        for (var width = 300.0; width >= 0; width -= 7) {
          final shown = await show(tester, name, width, scale: scale, bold: bold);
          final p = tester.renderObject<RenderParagraph>(find.byType(RichText));
          expect(p.textSize.width, lessThanOrEqualTo(width), reason: '$width: $shown');
          expect(shown, anyOf(endsWith('.jpg'), isEmpty), reason: '$width');
          lengths.add(shown.length);
        }
        expect(lengths.first, name.length);
        expect(lengths.last, 0);
        expect(lengths, [...lengths]..sort((a, b) => b - a), reason: 'the narrower, the less is kept');
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('hovering or long-pressing a shortened name shows it in full, and a name that fits has no tooltip', (tester) async {
      const name = 'IMG_20261225_160312.jpg';
      await show(tester, name, 1000);
      expect(find.byType(Tooltip), findsNothing);
      expect(await show(tester, name, 120), isNot(name));
      expect(find.text(name), findsNothing);

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(400, 400));
      await mouse.moveTo(tester.getCenter(find.byType(FileNameText)));
      await tester.pumpAndSettle();
      expect(find.text(name), findsOneWidget);
      await mouse.moveTo(const Offset(400, 400));
      await tester.pumpAndSettle();
      expect(find.text(name), findsNothing);
      await mouse.removePointer();

      await tester.longPress(find.byType(FileNameText));
      await tester.pump();
      expect(find.text(name), findsOneWidget);
      await tester.pumpAndSettle(const Duration(seconds: 2));
    });
  });
}
