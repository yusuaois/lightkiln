// Rating and flag agree in both places that show them: the RatingFlagBar below the histogram and
// the thumbnail strip.
//
// Real widgets and the real call path: tapping a star or flag of the RatingFlagBar calls
// ShotsNotifier.updateRating or updateFlag. The bar must also update although TetheredShot compares
// only the path, so that watching only the active shot would miss a new rating.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/tethered_shot.dart';
import 'package:lightkiln/core/theme/app_colors.dart';
import 'package:lightkiln/persistence/codec_v2/codec_v2.dart';
import 'package:lightkiln/services/export/sidecar_service.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/develop_misc_widgets.dart';
import 'package:lightkiln/widgets/tether/tether_widgets.dart';

void main() {
  late Directory dir;
  late ProviderContainer c;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    // The photos are fake bytes, so a test hook provides the source grid (a v2 file records the
    // source size).
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => const SourceInfo(600, 400);
    dir = Directory.systemTemp.createTempSync('lightkiln_rating_flag_');
    // An override simulates the end of decoding. Really decoding the fake bytes in the background
    // would keep the file open at the end, so that the temp folder could not be deleted.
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

  /// The same two places as in develop_screen: below the histogram (compact) and the thumbnail
  /// strip.
  Future<String> openPhoto(WidgetTester tester, {String? sidecar}) async {
    final path = p.join(dir.path, 'a.jpg');
    File(path).writeAsBytesSync([0, 1, 2, 3]);
    if (sidecar != null) {
      File(SidecarService.sidecarPath(path)).writeAsStringSync(sidecar);
    }
    // Mount the widget tree first, so that Riverpod refreshes with the frames of Flutter.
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
    expect((shot.rating, shot.flag), (rating, flag), reason: 'state');
    expect(starsIn(strip), rating, reason: 'rating in the thumbnail strip');
    expect(starsIn(bar), rating, reason: 'rating in the rating bar');
    expect(stripFlag(), flag, reason: 'flag in the thumbnail strip');
    expect(barFlag(tester), flag, reason: 'flag in the rating bar');
  }

  /// Waits until the save is done. It runs in an isolate and its result comes from the real event
  /// loop, so this alternates between letting real time pass (runAsync) and handling microtasks of
  /// the test clock (pump).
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
    expect(finished, isTrue, reason: 'the save did not finish');
  }

  bool unsavedMark() => find
      .descendant(of: bar, matching: find.byIcon(Icons.sync_problem))
      .evaluate()
      .isNotEmpty;

  testWidgets('normal photo: after tapping a star or flag both places agree, and it is saved', (tester) async {
    final path = await openPhoto(tester);
    expectSame(tester, rating: 0, flag: ShotFlag.none);

    await tapStar(tester, 3);
    expectSame(tester, rating: 3, flag: ShotFlag.none);
    await tapStar(tester, 3); // Tapping the same star again lowers the current rating by one.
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

  testWidgets('an absurdly high rating in the file: both places show five stars, and it can still be changed', (tester) async {
    final file = SidecarV2(document: const EditDocument(source: SourceInfo(600, 400)), rating: 300);
    await openPhoto(tester, sidecar: jsonEncode(SidecarV2Codec.encodeEmbedded(file)));
    expect(starsIn(strip), 5);
    expect(starsIn(bar), 5);
    await tapStar(tester, 2);
    expectSame(tester, rating: 2, flag: ShotFlag.none);
    await settleWrites(tester);
  });

  testWidgets('a photo whose edit file cannot be read: it can be changed, both places agree, it is marked as unsaved, and the file is untouched', (tester) async {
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
    expect(unsavedMark(), isTrue, reason: 'still marked as unsaved after the change');

    await settleWrites(tester);
    expect(File(SidecarService.sidecarPath(path)).readAsStringSync(), corrupt);
  });
}
