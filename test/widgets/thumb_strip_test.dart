// 缩略图条上的格式：只标不是 RAW 的；和旗标、多选的勾、星级不叠在一起；多选时压暗了也看得清
import 'dart:ui' as ui;

import 'package:e4pix/core/models/tethered_shot.dart';
import 'package:e4pix/core/theme/app_theme.dart';
import 'package:e4pix/widgets/app/format_label.dart';
import 'package:e4pix/widgets/tether/tether_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/roboto.dart';

const _names = ['a.arw', 'b.jpg', 'c.JPEG', 'd.png', 'e.tif', 'f.webp', 'g.DNG', 'h.bmp'];
const _labels = {'b.jpg': 'JPG', 'c.JPEG': 'JPG', 'd.png': 'PNG', 'e.tif': 'TIFF', 'f.webp': 'WebP', 'h.bmp': 'BMP'};

void main() {
  /// 每张都有五颗星和旗标，图是纯白的
  Future<void> strip(WidgetTester tester, Axis axis, {bool multiSelect = false, double textScale = 1}) async {
    final vertical = axis == Axis.vertical;
    tester.view.physicalSize = (vertical ? const Size(96, 560) : const Size(980, 92)) * tester.view.devicePixelRatio;
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    late ui.Image white;
    await tester.runAsync(() async {
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawPaint(Paint()..color = Colors.white);
      white = await recorder.endRecording().toImage(110, 70);
    });
    addTearDown(white.dispose);
    final shots = [
      for (final name in _names)
        TetheredShot(
          path: '/p/$name',
          filename: name,
          detectedAt: DateTime(2026),
          thumbnail: white,
          rating: 5,
          flag: ShotFlag.pick,
        ),
    ];
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: appTheme(customColorScheme(0xFF888888)),
          home: Material(
            child: RepaintBoundary(
              child: TetherThumbStrip(
                shots: shots,
                activeShot: shots.first,
                onSelect: (_) {},
                multiSelectMode: multiSelect,
                axis: axis,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));
  }

  /// 每个标签写着什么、在哪里
  Map<String, Rect> labels(WidgetTester tester) => {
    for (final e in find.byType(FormatLabel).evaluate())
      if (tester.getRect(find.byWidget(e.widget)) case final rect when !rect.isEmpty)
        (e.widget as FormatLabel).path.substring('/p/'.length): rect,
  };

  Finder inside(String name, Finder what) =>
      find.descendant(of: find.byWidgetPredicate((w) => w is FormatLabel && w.path == '/p/$name'), matching: what);

  for (final axis in Axis.values) {
    testWidgets('$axis：不是 RAW 的写着格式，RAW 上没有', (tester) async {
      await strip(tester, axis);
      expect(labels(tester).keys.toSet(), _labels.keys.toSet());
      for (final MapEntry(key: name, value: text) in _labels.entries) {
        expect(inside(name, find.text(text)), findsOneWidget, reason: name);
      }
      expect(find.text('RAW'), findsNothing);
    });

    for (final scale in [1.0, 2.0]) {
      testWidgets('$axis：和旗标、多选的勾、星级不叠在一起，系统字号 $scale 倍', (tester) async {
        if (!await loadRoboto(tester)) return;
        await strip(tester, axis, multiSelect: true, textScale: scale);
        final others = [
          for (final f in [
            find.byIcon(Icons.flag),
            find.byIcon(Icons.star),
            find.byWidgetPredicate(
              (w) => w is Container && w.decoration is BoxDecoration && w.constraints?.maxWidth == 18,
            ),
          ])
            for (var i = 0; i < f.evaluate().length; i++) tester.getRect(f.at(i)),
        ];
        expect(others, hasLength(_names.length * 7));
        for (final MapEntry(key: name, value: rect) in labels(tester).entries) {
          expect(rect.width, greaterThan(20), reason: name);
          expect(others.where(rect.overlaps), isEmpty, reason: name);
        }
      });
    }
  }

  testWidgets('多选时没选中的图压暗，格式的字不暗', (tester) async {
    if (!await loadRoboto(tester)) return;
    // 字的亮度、图的亮度
    Future<(int, int)> brightness() async {
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.ancestor(of: find.byType(TetherThumbStrip), matching: find.byType(RepaintBoundary)).first,
      );
      final rect = labels(tester)['e.tif']!;
      final pixels = await tester.runAsync(() async {
        final image = await boundary.toImage();
        final bytes = await image.toByteData();
        final width = image.width;
        image.dispose();
        return (bytes!, width);
      });
      final (bytes, width) = pixels!;
      int at(double x, double y) => bytes.getUint8((y.floor() * width + x.floor()) * 4);
      var text = 0;
      for (var y = rect.top + 1; y < rect.bottom - 1; y++) {
        for (var x = rect.left + 1; x < rect.right - 1; x++) {
          text = at(x, y) > text ? at(x, y) : text;
        }
      }
      return (text, at(rect.center.dx, rect.bottom + 8));
    }

    await strip(tester, Axis.horizontal);
    final (text, photo) = await brightness();
    await strip(tester, Axis.horizontal, multiSelect: true);
    final (dimText, dimPhoto) = await brightness();
    expect(photo, 255);
    expect(dimPhoto, closeTo(255 * 0.65, 2));
    expect(text, greaterThan(200));
    expect(dimText, closeTo(text, 8));
  });
}
