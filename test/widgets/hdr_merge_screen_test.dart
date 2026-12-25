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
import '../helpers/hdr_scenes.dart';

void main() {
  /// 真的读写文件、解码在真的时钟里走，画面在假时钟里动：轮流来，到 [done]
  Future<void> until(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 300 && !done(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(done(), isTrue);
  }

  /// 选中 [paths] 点「HDR 融合」，等到提示 [notice] 出来；null 是没有提示，对话框收起就算完。[answer]：中间会问要不要
  /// 继续，点写着它的那个按钮。[probe]：不解码就知道的尺寸
  Future<void> merge(
    WidgetTester tester,
    DevelopHarness h,
    List<String> paths,
    String? notice, {
    String? answer,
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
    if (answer != null) {
      await until(tester, () => find.text('hdrMergeUnaligned').evaluate().isNotEmpty);
      await tester.tap(find.text(answer));
    }
    if (notice != null) await until(tester, () => find.widgetWithText(SnackBar, notice).evaluate().isNotEmpty);
    await h.settle();
    expect(find.byType(AlertDialog), findsNothing);
  }

  Set<String> listed(DevelopHarness h) => {for (final s in h.c.read(shotsNotifierProvider)) p.basename(s.path)};

  testWidgets('合成好的加进列表；有对不上的先问，不继续就什么都不留', (tester) async {
    const w = 160, h0 = 120;
    final h = await DevelopHarness.pump(tester);
    final dir = p.dirname(h.a);
    // 另一个地方拍的
    final stranger = texture(w, h0, toScene: translation(5000, 9000), gain: 0.45);
    for (final (name, second, answer) in [
      ('x', texture(w, h0, gain: 0.45), null),
      ('y', stranger, 'cancel'),
      ('z', stranger, 'hdrMergeAnyway'),
    ]) {
      final paths = [p.join(dir, '$name.png'), p.join(dir, '${name}2.png')];
      await tester.runAsync(() async {
        for (final (i, gray) in [texture(w, h0), second].indexed) {
          final image = img.Image.fromBytes(width: w, height: h0, bytes: tinted(gray).buffer, numChannels: 4);
          File(paths[i]).writeAsBytesSync(img.encodePng(image));
        }
        await h.c.read(shotsNotifierProvider.notifier).addFiles(paths);
      });
      final stopped = answer == 'cancel';
      await merge(tester, h, paths, stopped ? null : 'hdrMergeComplete', answer: answer);
      if (!stopped) await until(tester, () => listed(h).contains('${name}_HDR.png'));
      h.c.read(exportSelectionNotifierProvider.notifier).toggleMode();
      await tester.pump(const Duration(seconds: 5));
      await h.settle();
    }
    final names = {'a.jpg', 'b.jpg', 'x.png', 'x2.png', 'x_HDR.png', 'y.png', 'y2.png', 'z.png', 'z2.png', 'z_HDR.png'};
    expect(listed(h), names);
    expect({for (final e in Directory(dir).listSync()) p.basename(e.path)}, names);
    await h.finish();
  });

  testWidgets('导入模式是「仅 RAW」：合成出来的照样加进列表', (tester) async {
    const w = 160, h0 = 120;
    final h = await DevelopHarness.pump(tester);
    final dir = p.dirname(h.a);
    final paths = [p.join(dir, 'x.png'), p.join(dir, 'x2.png')];
    await tester.runAsync(() async {
      for (final (i, gray) in [texture(w, h0), texture(w, h0, gain: 0.45)].indexed) {
        final image = img.Image.fromBytes(width: w, height: h0, bytes: tinted(gray).buffer, numChannels: 4);
        File(paths[i]).writeAsBytesSync(img.encodePng(image));
      }
      await h.c.read(shotsNotifierProvider.notifier).addFiles(paths);
      await h.c.read(importModeProvider.notifier).set(ImportMode.rawOnly);
      await h.c.read(shotsNotifierProvider.notifier).addFiles([p.join(dir, 'c.jpg')]);
    });
    expect(listed(h), {'a.jpg', 'b.jpg', 'x.png', 'x2.png'}, reason: '导入的照旧筛');
    await merge(tester, h, paths, 'hdrMergeComplete');
    await until(tester, () => listed(h).contains('x_HDR.png'));
    await tester.pump(const Duration(seconds: 5));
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
