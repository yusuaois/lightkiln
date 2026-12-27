// "Discard the damaged file and start again".
//
// Real files and the real call path: import (addFiles), change the rating or edit, discard (the
// snack bar and the ⚠ menu both call confirmDiscardCorruptSidecar →
// SidecarSyncNotifier.discardCorrupt). It is offered only for files whose content is unreadable
// (damaged JSON, known fields with a wrong structure), not for ones that are temporarily
// unreadable, do not match or were written by a newer version.

import 'dart:convert';
import 'dart:io';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/core/models/tethered_shot.dart';
import 'package:e4pix/persistence/sidecar_envelope.dart';
import 'package:e4pix/services/export/sidecar_service.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/develop_misc_widgets.dart';

import 'helpers/sidecar_helpers.dart';

const _corrupt = '{"version": 1, "params": {"exposure": 1.0,';
const _assetId = 'a_0123456789abcdef0123456789abcdef';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late ProviderContainer c;
  late List<SidecarNotice> notices;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    // The photos are fake bytes. A test hook provides the source grid, which the migration of v1
    // files needs, and an override simulates the end of decoding.
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => const SourceInfo(600, 400);
    addTearDown(() => SourceProbe.debugOverride = null);
    dir = await Directory.systemTemp.createTemp('e4pix_sidecar_discard_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith(
          (ref) => ref.watch(activeShotPathProvider) == null
              ? null
              : const SourceInfo(600, 400),
        ),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    notices = [];
    final sub = SidecarService.notices.listen(notices.add);
    addTearDown(() async {
      await sub.cancel();
      c.dispose();
      if (await dir.exists()) await dir.delete(recursive: true);
    });
  });

  String photo(String name, {String? sidecar}) {
    final path = p.join(dir.path, name);
    File(path).writeAsBytesSync([0, 1, 2, 3]);
    if (sidecar != null) sidecarOf(path).writeAsStringSync(sidecar);
    return path;
  }

  ShotsNotifier shots() => c.read(shotsNotifierProvider.notifier);
  SidecarSyncNotifier sync() => c.read(sidecarSyncProvider.notifier);
  SidecarStatus status(String path) => sync().statusOf(path);
  Future<void> settle() async {
    await sync().settle();
    await Future<void>.delayed(Duration.zero);
  }

  List<String> siblings() =>
      dir.listSync().map((e) => p.basename(e.path)).toList()..sort();

  group('提供放弃的情况', () {
    test('JSON 坏了：原文件和选区目录改名保留，内存里的修改立即保存，之后正常保存', () async {
      final b = photo('b.jpg', sidecar: _corrupt);
      final assets = Directory(
        '${sidecarOf(b).path.replaceAll('.json', '')}.assets',
      )..createSync();
      File(p.join(assets.path, '$_assetId.mask')).writeAsBytesSync([7, 8, 9]);

      await shots().addFiles([b]);
      final failed = status(b) as SidecarLoadFailed;
      expect(failed.failure, SidecarReadFailure.corrupt);
      expect(failed.canDiscard, isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(
        notices.whereType<SidecarReadFailedNotice>().single.canDiscard,
        isTrue,
        reason: '提示里提供放弃',
      );

      shots().updateRating(b, 4); // After a failed read edits are possible but not saved.
      await settle();
      expect(sidecarOf(b).readAsStringSync(), _corrupt);

      await sync().discardCorrupt(b);
      await settle();

      final movedJson = siblings().singleWhere(
        (n) => n.startsWith('b.jpg.e4pix.json.corrupt-'),
      );
      expect(File(p.join(dir.path, movedJson)).readAsStringSync(), _corrupt);
      final suffix = movedJson.substring('b.jpg.e4pix.json'.length);
      final movedAssets = Directory(
        p.join(dir.path, 'b.jpg.e4pix.assets$suffix'),
      );
      expect(
        File(p.join(movedAssets.path, '$_assetId.mask')).readAsBytesSync(),
        [7, 8, 9],
        reason: '选区栅格跟着原文件保留，不会在下一次保存时被清掉',
      );
      expect(
        notices.whereType<SidecarQuarantinedNotice>().map((n) => n.movedTo),
        [p.join(dir.path, movedJson)],
      );

      expect(status(b), isA<SidecarLoaded>());
      final saved = jsonDecode(sidecarOf(b).readAsStringSync()) as Map;
      expect(saved['rating'], 4, reason: '放弃之前内存里的修改立即保存');

      shots().updateFlag(b, ShotFlag.pick);
      await settle();
      expect(
        (jsonDecode(sidecarOf(b).readAsStringSync()) as Map)['flag'],
        'pick',
      );
    });

    test('已知字段结构不对（JSON 合法）同样可以放弃', () async {
      final content = jsonEncode({
        'version': kSidecarVersion,
        'params': {'exposure': 'abc'},
      });
      final b = photo('b.jpg', sidecar: content);
      await shots().addFiles([b]);
      expect((status(b) as SidecarLoadFailed).canDiscard, isTrue);

      await sync().discardCorrupt(b);
      await settle();
      expect(status(b), isA<SidecarAbsent>(), reason: '内存里是默认值，没有要写的');
      expect(sidecarOf(b).existsSync(), isFalse);
      expect(siblings().where((n) => n.contains('.corrupt-')), hasLength(1));
    });

    test('读失败之后文件变了（例如已经修好）：不动它，记为对不上', () async {
      final b = photo('b.jpg', sidecar: _corrupt);
      await shots().addFiles([b]);
      final fixed = jsonEncode({
        'version': kSidecarVersion,
        'params': const AdjustmentParams(exposure: 1.0).toJson(),
      });
      sidecarOf(b).writeAsStringSync(fixed);

      await sync().discardCorrupt(b);
      await settle();
      expect(sidecarOf(b).readAsStringSync(), fixed);
      expect(siblings().where((n) => n.contains('.corrupt-')), isEmpty);
      expect(status(b), isA<SidecarConflict>());
    });
  });

  group('不提供放弃的情况（原文件可能是好的）', () {
    test('暂时读不出', () async {
      final b = photo('b.jpg', sidecar: jsonEncode({'version': 1}));
      final original = sidecarOf(b).readAsBytesSync();
      final unlock = await lockForRead(sidecarOf(b).path);
      if (unlock == null) {
        markTestSkipped('无法在本平台 / 当前用户下让文件暂时读不出');
        return;
      }
      try {
        await shots().addFiles([b]);
      } finally {
        await unlock();
      }
      final failed = status(b) as SidecarLoadFailed;
      expect(failed.failure, SidecarReadFailure.unreadable);
      expect(failed.canDiscard, isFalse);
      await Future<void>.delayed(Duration.zero);
      expect(
        notices.whereType<SidecarReadFailedNotice>().single.canDiscard,
        isFalse,
      );

      await sync().discardCorrupt(b);
      await settle();
      expect(sidecarOf(b).readAsBytesSync(), original);
      expect(siblings().where((n) => n.contains('.corrupt-')), isEmpty);
    });

    test('更新版本写出的', () async {
      final b = photo('b.jpg', sidecar: jsonEncode({'version': 99}));
      await shots().addFiles([b]);
      expect((status(b) as SidecarLoadFailed).canDiscard, isFalse);
      await sync().discardCorrupt(b);
      expect(siblings().where((n) => n.contains('.corrupt-')), isEmpty);
    });

    test('对不上', () async {
      final b = photo('b.jpg');
      await shots().addFiles([b]);
      final appeared = jsonEncode({'version': kSidecarVersion, 'rating': 2});
      sidecarOf(b).writeAsStringSync(appeared);
      shots().updateRating(b, 4);
      await settle();
      expect(status(b), isA<SidecarConflict>());

      await sync().discardCorrupt(b);
      await settle();
      expect(sidecarOf(b).readAsStringSync(), appeared);
      expect(siblings().where((n) => n.contains('.corrupt-')), isEmpty);
    });
  });

  group('星级旁的 ⚠ 菜单（真实控件）', () {
    final bar = find.byType(RatingFlagBar);

    Future<String> open(WidgetTester tester, {required String sidecar}) async {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: c,
          child: const MaterialApp(
            home: Scaffold(
              body: SizedBox(width: 400, height: 40, child: RatingFlagBar()),
            ),
          ),
        ),
      );
      final b = photo('b.jpg', sidecar: sidecar);
      await tester.runAsync(() => shots().addFiles([b]));
      await tester.pump();
      return b;
    }

    /// File access finishes in the real event loop, so alternate between letting real time pass and
    /// handling the test clock.
    Future<void> pumpUntil(WidgetTester tester, bool Function() done) async {
      for (var i = 0; i < 100 && !done(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(done(), isTrue);
    }

    testWidgets('损坏：菜单里有放弃；取消不动，确认后改名并恢复保存', (tester) async {
      final b = await open(tester, sidecar: _corrupt);
      shots().updateRating(b, 3);
      await tester.pump();

      Future<void> chooseDiscard() async {
        await tester.tap(
          find.descendant(
            of: bar,
            matching: find.byType(PopupMenuButton<bool>),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text(tr('sidecarReload')), findsOneWidget);
        await tester.tap(find.text(tr('sidecarDiscard')));
        await tester.pumpAndSettle();
        expect(find.text(tr('sidecarDiscardTitle')), findsOneWidget);
      }

      await chooseDiscard();
      await tester.tap(find.text(tr('cancel')));
      await tester.pumpAndSettle();
      expect(sidecarOf(b).readAsStringSync(), _corrupt, reason: '取消不动文件');
      expect(status(b), isA<SidecarLoadFailed>());

      await chooseDiscard();
      await tester.tap(find.text(tr('sidecarDiscardConfirm')));
      await tester.pump();
      await pumpUntil(tester, () => status(b) is SidecarLoaded);

      expect(siblings().where((n) => n.contains('.corrupt-')), hasLength(1));
      expect((jsonDecode(sidecarOf(b).readAsStringSync()) as Map)['rating'], 3);
      expect(
        find.descendant(of: bar, matching: find.byIcon(Icons.sync_problem)),
        findsNothing,
        reason: '恢复正常保存，不再标出未保存',
      );
    });

    testWidgets('更新版本写出的：⚠ 是直接重新读取的按钮，没有放弃', (tester) async {
      await open(tester, sidecar: jsonEncode({'version': 99}));
      final mark = find.descendant(
        of: bar,
        matching: find.byIcon(Icons.sync_problem),
      );
      expect(mark, findsOneWidget);
      expect(
        find.descendant(of: bar, matching: find.byType(PopupMenuButton<bool>)),
        findsNothing,
      );
    });
  });
}

File sidecarOf(String path) => File(SidecarService.sidecarPath(path));
