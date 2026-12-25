// 多选几张做 HDR 合成：存好的加进列表；做不了时说明原因，不留文件
import 'dart:io';

import 'package:e4pix/core/geometry/source_info.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import '../helpers/develop_harness.dart';

void main() {
  /// 真的读写文件、解码在真的时钟里走，画面在假时钟里动：轮流来，到 [done]
  Future<void> until(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 300 && !done(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(done(), isTrue);
  }

  /// 选中 [paths] 点「HDR 融合」，等到提示 [notice] 出来。[probe]：不解码就知道的尺寸
  Future<void> merge(
    WidgetTester tester,
    DevelopHarness h,
    List<String> paths,
    String notice, {
    SourceInfo? Function(String path)? probe,
  }) async {
    final selection = h.c.read(exportSelectionNotifierProvider.notifier);
    selection.toggleMode();
    selection.selectAll(paths);
    await h.settle();
    // 开着的那张按替身的尺寸记过：忘掉
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (path) async => probe?.call(path);
    await tester.tap(find.byIcon(Icons.hdr_on));
    await tester.pump();
    final shown = find.widgetWithText(SnackBar, notice);
    await until(tester, () => shown.evaluate().isNotEmpty);
    await h.settle();
    expect(find.byType(AlertDialog), findsNothing);
  }

  Set<String> listed(DevelopHarness h) => {for (final s in h.c.read(shotsNotifierProvider)) p.basename(s.path)};

  testWidgets('合成好的加进列表', (tester) async {
    final h = await DevelopHarness.pump(tester);
    final dir = p.dirname(h.a);
    final paths = [p.join(dir, 'x.png'), p.join(dir, 'y.png')];
    await tester.runAsync(() async {
      for (final (i, path) in paths.indexed) {
        final image = img.Image(width: 48, height: 32)..clear(img.ColorRgb8(60 + i * 90, 80, 90));
        File(path).writeAsBytesSync(img.encodePng(image));
      }
      await h.c.read(shotsNotifierProvider.notifier).addFiles(paths);
    });
    await merge(tester, h, paths, 'hdrMergeComplete');
    expect(File(p.join(dir, 'x_HDR.png')).existsSync(), isTrue);
    await until(tester, () => listed(h).contains('x_HDR.png'));
    await h.finish();
  });

  testWidgets('尺寸不一样、解不了：说明原因，列表不变', (tester) async {
    final h = await DevelopHarness.pump(tester);
    for (final (bSize, notice) in [
      (const SourceInfo(40, 60), 'hdrMergeSizeMismatch'),
      (const SourceInfo(60, 40), 'hdrMergeFailed'),
    ]) {
      await merge(tester, h, [h.a, h.b], notice, probe: (path) => path == h.a ? const SourceInfo(60, 40) : bSize);
      expect(listed(h), {'a.jpg', 'b.jpg'});
      h.c.read(exportSelectionNotifierProvider.notifier).toggleMode();
      await tester.pump(const Duration(seconds: 5));
      await h.settle();
    }
    expect([for (final e in Directory(p.dirname(h.a)).listSync()) p.basename(e.path)]..sort(), ['a.jpg', 'b.jpg']);
    await h.finish();
  });
}
