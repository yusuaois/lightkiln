// 智能选区 / 主体用十字准星（5c 手测 B8：切到智能选区和主体时光标仍是画笔的圆圈，不好点准）。
// 画笔模式是笔刷大小的圆圈；智能选区、主体是十字准星（黑边白线、中心圆点，主体的排除点是红点）。
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/sections/local/local_mask_overlay.dart';

import 'helpers/temp_dir.dart';

const _size = Size(400, 300);
const _grid = SourceInfo(800, 600);
const _localId = NodeId('l_brush');

void main() {
  late ProviderContainer c;
  late Directory dir;

  /// 测试的最后（还在假时钟区里）删掉临时目录（[deleteTempDirIn]）
  void testWithDir(String description, WidgetTesterCallback body) => testWidgets(description, (tester) async {
    await body(tester);
    await deleteTempDirIn(tester, dir);
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('e4pix_point_cursor_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith(
          (ref) => ref.watch(activeShotPathProvider) == null ? null : _grid,
        ),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    addTearDown(() {
      SourceProbe.debugOverride = null;
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });
  });

  testWithDir('画笔是圆圈，智能选区 / 主体是十字准星', (tester) async {
    await tester.runAsync(() async {
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
    });
    c.read(documentProvider.notifier).applyLoaded(
      EditDocument(
        source: _grid,
        locals: [
          LocalAdjustment(
            id: _localId,
            components: const [BrushComponent(id: NodeId('c_brush'))],
            effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
          ),
        ],
      ),
    );
    c.read(selectedLocalIdProvider.notifier).set(_localId);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(width: 400, height: 300, child: LocalMaskOverlay(imageDisplaySize: _size)),
            ),
          ),
        ),
      ),
    );
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(100, 100));
    addTearDown(mouse.removePointer);

    LocalMaskOverlayPainter painter() =>
        tester
                .widget<CustomPaint>(
                  find.descendant(of: find.byType(LocalMaskOverlay), matching: find.byType(CustomPaint)),
                )
                .painter!
            as LocalMaskOverlayPainter;

    Future<void> hover(Offset at) async {
      await mouse.moveTo(at);
      await tester.pump();
    }

    final n = c.read(brushSettingsProvider.notifier);
    await hover(const Offset(120, 110));
    expect(painter().cursor, const Offset(120, 110));
    expect(painter().cursorStyle, LocalCursorStyle.brushRing);

    n.setMode(BrushMode.wand);
    await hover(const Offset(130, 110));
    expect(painter().cursorStyle, LocalCursorStyle.crosshair);
    expect(painter().negativePoint, isFalse);

    n.setMode(BrushMode.subject);
    await hover(const Offset(140, 110));
    expect(painter().cursorStyle, LocalCursorStyle.crosshair);
    n.setSamNegative(true);
    await hover(const Offset(150, 110));
    expect(painter().negativePoint, isTrue);
  });

  test('十字准星的样子：横竖两条线、中心圆点，对角方向是空的', () async {
    const at = Offset(20.5, 20.5); // 线落在像素中心
    final rec = ui.PictureRecorder();
    drawPointCrosshair(Canvas(rec), at, const Color(0xFFFF0000));
    final img = await rec.endRecording().toImage(40, 40);
    final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
    final px = bd!.buffer.asUint8List();
    Uint8List at4(int x, int y) => px.sublist((y * 40 + x) * 4, (y * 40 + x) * 4 + 4);
    // 臂上（离中心 8 px）：白线
    for (final q in [at4(28, 20), at4(12, 20), at4(20, 28), at4(20, 12)]) {
      expect(q[3], greaterThan(200));
      expect(q[0], greaterThan(200));
      expect(q[1], greaterThan(200));
    }
    // 中心：红点
    expect(at4(20, 20)[0], greaterThan(200));
    expect(at4(20, 20)[1], lessThan(60));
    // 对角：空
    expect(at4(26, 26)[3], 0);
    // 臂长 11 px 以外：空
    expect(at4(20 + kCrosshairArm.toInt() + 3, 20)[3], 0);
    img.dispose();
  });
}
