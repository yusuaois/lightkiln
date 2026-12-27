// 星级 / 旗标在两处显示一致：直方图下方的 RatingFlagBar 和缩略图条
//
// 真实控件、真实调用路径：点 RatingFlagBar 的星星 / 旗标按钮 → ShotsNotifier.updateRating /
// updateFlag。以前 RatingFlagBar watch 的 activeShotProvider 在改星级时不通知
// （TetheredShot 的 == 只比较路径），缩略图条更新了它不更新。

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/models/tethered_shot.dart';
import 'package:e4pix/core/theme/app_colors.dart';
import 'package:e4pix/persistence/codec_v2/codec_v2.dart';
import 'package:e4pix/services/export/sidecar_service.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/develop_misc_widgets.dart';
import 'package:e4pix/widgets/tether/tether_widgets.dart';

void main() {
  late Directory dir;
  late ProviderContainer c;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    // 照片是假字节：源图网格由测试钩子给（5c 起写的是 v2 文件，要记下源图尺寸）
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => const SourceInfo(600, 400);
    dir = Directory.systemTemp.createTempSync('e4pix_rating_flag_');
    // 「当前图解码完成」由覆盖模拟：不在后台真的去解码假字节（收尾时文件还开着，删不掉临时目录）
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith(
          (ref) => ref.watch(activeShotPathProvider) == null
              ? null
              : const SourceInfo(600, 400),
        ),
      ],
    );
  });

  tearDown(() {
    SourceProbe.debugOverride = null;
    c.dispose();
    dir.deleteSync(recursive: true);
  });

  final bar = find.byType(RatingFlagBar);
  final strip = find.byType(TetherThumbStrip);

  /// 与 develop_screen 相同的两处：直方图下方（compact）和缩略图条
  Future<String> openPhoto(WidgetTester tester, {String? sidecar}) async {
    final path = p.join(dir.path, 'a.jpg');
    File(path).writeAsBytesSync([0, 1, 2, 3]);
    if (sidecar != null) {
      File(SidecarService.sidecarPath(path)).writeAsStringSync(sidecar);
    }
    // 先挂上控件树，Riverpod 的刷新才走 Flutter 的帧
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                const SizedBox(
                  width: 400,
                  height: 40,
                  child: RatingFlagBar(compact: true),
                ),
                Consumer(
                  builder: (context, ref, _) => TetherThumbStrip(
                    shots: ref.watch(filteredShotsProvider),
                    activeShot: ref.watch(activeShotProvider),
                    onSelect: (_) {},
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.runAsync(
      () => c.read(shotsNotifierProvider.notifier).addFiles([path]),
    );
    await tester.pump();
    return path;
  }

  Future<void> tapStar(WidgetTester tester, int n) async {
    await tester.tap(
      find
          .descendant(of: bar, matching: find.byType(GestureDetector))
          .at(n - 1),
    );
    await tester.pump();
  }

  Future<void> tapFlag(WidgetTester tester, IconData icon) async {
    await tester.tap(find.descendant(of: bar, matching: find.byIcon(icon)));
    await tester.pump();
  }

  int starsIn(Finder where) => find
      .descendant(of: where, matching: find.byIcon(Icons.star))
      .evaluate()
      .length;

  ShotFlag barFlag(WidgetTester tester) {
    Color? color(IconData icon) => tester
        .widget<Icon>(find.descendant(of: bar, matching: find.byIcon(icon)))
        .color;
    if (color(Icons.flag) == AppColors.semanticSuccess) return ShotFlag.pick;
    if (color(Icons.block) == AppColors.semanticError) return ShotFlag.reject;
    return ShotFlag.none;
  }

  ShotFlag stripFlag() {
    bool has(IconData icon) => find
        .descendant(of: strip, matching: find.byIcon(icon))
        .evaluate()
        .isNotEmpty;
    if (has(Icons.flag)) return ShotFlag.pick;
    if (has(Icons.flag_outlined)) return ShotFlag.reject;
    return ShotFlag.none;
  }

  void expectSame(
    WidgetTester tester, {
    required int rating,
    required ShotFlag flag,
  }) {
    final shot = c.read(shotsNotifierProvider).single;
    expect((shot.rating, shot.flag), (rating, flag), reason: '状态');
    expect(starsIn(strip), rating, reason: '缩略图条的星级');
    expect(starsIn(bar), rating, reason: '星级条的星级');
    expect(stripFlag(), flag, reason: '缩略图条的旗标');
    expect(barFlag(tester), flag, reason: '星级条的旗标');
  }

  /// 等保存完成。写入在 isolate 里，结果从真实事件循环回来：轮流让真实时间走一点
  /// （runAsync）和处理测试时钟里的微任务（pump）
  Future<void> settleWrites(WidgetTester tester) async {
    var finished = false;
    c
        .read(sidecarSyncProvider.notifier)
        .settle()
        .whenComplete(() => finished = true);
    for (var i = 0; i < 100 && !finished; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    expect(finished, isTrue, reason: '保存没有完成');
  }

  bool unsavedMark() => find
      .descendant(of: bar, matching: find.byIcon(Icons.sync_problem))
      .evaluate()
      .isNotEmpty;

  testWidgets('正常的图：点星级 / 旗标，两处一致并保存', (tester) async {
    final path = await openPhoto(tester);
    expectSame(tester, rating: 0, flag: ShotFlag.none);

    await tapStar(tester, 3);
    expectSame(tester, rating: 3, flag: ShotFlag.none);
    await tapStar(tester, 3); // 再点同一颗：按当前星级减一
    expectSame(tester, rating: 2, flag: ShotFlag.none);
    await tapFlag(tester, Icons.flag);
    expectSame(tester, rating: 2, flag: ShotFlag.pick);
    await tapFlag(tester, Icons.block);
    expectSame(tester, rating: 2, flag: ShotFlag.reject);
    expect(unsavedMark(), isFalse);

    await settleWrites(tester);
    final saved =
        jsonDecode(File(SidecarService.sidecarPath(path)).readAsStringSync())
            as Map;
    expect((saved['rating'], saved['flag']), (2, 'reject'));
  });

  testWidgets('文件里的星级大得离谱：两处都是五颗，照样能改', (tester) async {
    final file = SidecarV2(document: const EditDocument(source: SourceInfo(600, 400)), rating: 300);
    await openPhoto(tester, sidecar: jsonEncode(SidecarV2Codec.encodeEmbedded(file)));
    expect(starsIn(strip), 5);
    expect(starsIn(bar), 5);
    await tapStar(tester, 2);
    expectSame(tester, rating: 2, flag: ShotFlag.none);
    await settleWrites(tester);
  });

  testWidgets('读取失败的图：可以改，两处一致，标出未保存，文件不动', (tester) async {
    const corrupt = '{"version": 1, "params": {"exposure": 1.0,';
    final path = await openPhoto(tester, sidecar: corrupt);
    expect(
      c.read(sidecarSyncProvider.notifier).statusOf(path),
      isA<SidecarLoadFailed>(),
    );
    expect(unsavedMark(), isTrue);

    await tapStar(tester, 4);
    await tapFlag(tester, Icons.flag);
    expectSame(tester, rating: 4, flag: ShotFlag.pick);
    expect(unsavedMark(), isTrue, reason: '修改了也仍然标出未保存');

    await settleWrites(tester);
    expect(File(SidecarService.sidecarPath(path)).readAsStringSync(), corrupt);
  });
}
