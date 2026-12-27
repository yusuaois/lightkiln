// Saves that are still waiting are written at once when the app goes to the background or exits. A
// save after a commit is debounced by 500 ms (`SidecarWriter`), and a process in the background can
// be killed at any time.
//
// - hidden, paused, detached: commit the open transaction, then write every pending save.
// - Exit, once confirmed (window close on Windows through `didRequestAppExit`, back on Android
//   through the `PopScope` of `DevelopScreen`, both through `AppExitGuard.confirmExit`): commit,
//   write, and exit only when the write is done.
// - Whatever could not be saved before is tried again at both moments.
// - A failed write is reported as usual (`SidecarService.notices`, a snack bar). On exit there is
//   no time to read it, so a dialog asks whether to exit anyway when something is still not saved
//   or the writes take longer than 15 seconds.
//
// Uses the real `DocumentNotifier`, `SidecarSyncNotifier` and file access under the fake clock of
// `testWidgets`. The clock is never advanced here (`pump()` has no duration), so the debounce timer
// cannot fire and an edit on disk means it was written at once.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/services/export/sidecar_service.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/app/app_exit_guard.dart';

const _grid = SourceInfo(800, 600);

void main() {
  late ProviderContainer c;
  late Directory dir;

  setUp(() async {
    // Auto-save is on. Exiting shows no confirmation, which has a test of its own.
    SharedPreferences.setMockInitialValues({'skip_exit_confirm': true});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('e4pix_exit_flush_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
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

  /// Lets real async work (file access, isolates) run for a moment, then the queued microtasks of
  /// the fake clock zone. Does not move the fake clock.
  Future<void> step(WidgetTester tester) async {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump();
  }

  /// Waits for [done] in real time, at most [seconds] seconds.
  Future<bool> until(WidgetTester tester, bool Function() done, {int seconds = 10}) async {
    final sw = Stopwatch()..start();
    while (!done()) {
      if (sw.elapsed.inSeconds >= seconds) return false;
      await step(tester);
    }
    return true;
  }

  /// Imports and selects a photo with fake content, then waits until its sidecar state and the "do
  /// not ask again" preference are read.
  Future<String> open(WidgetTester tester, String name) async {
    final path = p.join(dir.path, name);
    await tester.runAsync(() async {
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
      c.read(skipExitConfirmProvider);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(path)!);
    expect(c.read(skipExitConfirmProvider), isTrue);
    return path;
  }

  Future<void> pumpGuard(WidgetTester tester) => tester.pumpWidget(
    UncontrolledProviderScope(
      container: c,
      child: const MaterialApp(home: AppExitGuard(child: Scaffold(body: SizedBox.shrink()))),
    ),
  );

  DocumentNotifier docs() => c.read(documentProvider.notifier);
  EditDocument Function(EditDocument) setExposure(double v) =>
      (d) => d.copyWith(develop: d.develop.copyWith(exposure: v));

  /// The exposure in the sidecar on disk, null when the file is missing or being written. Does not
  /// trigger a save.
  double? exposureOnDisk(String path) {
    final f = File(SidecarService.sidecarPath(path));
    try {
      if (!f.existsSync()) return null;
      final json = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
      return (((json['document'] as Map)['develop'] as Map)['exposure'] as num?)?.toDouble();
    } on FormatException catch (_) {
      return null;
    } on FileSystemException catch (_) {
      return null;
    }
  }

  /// Sends an exit request, as the engine does when the window is closed on Windows, and waits for
  /// the answer. [onDialog] runs once the dialog is up, to tap a button.
  Future<AppExitResponse> requestExit(WidgetTester tester, {Future<void> Function()? onDialog}) async {
    AppExitResponse? response;
    tester.binding.handleRequestAppExit().then((r) => response = r);
    await tester.pump();
    if (onDialog != null) {
      expect(await until(tester, () => find.byType(AlertDialog).evaluate().isNotEmpty), isTrue, reason: '应该弹窗');
      await onDialog();
    }
    expect(await until(tester, () => response != null), isTrue, reason: '退出请求没有答复');
    return response!;
  }

  for (final state in const [AppLifecycleState.hidden, AppLifecycleState.paused, AppLifecycleState.detached]) {
    testWidgets('改一个参数 → 生命周期变成 ${state.name}：不等 500 ms，磁盘上的 sidecar 已经有这次修改', (tester) async {
      final path = await open(tester, 'a.jpg');
      await pumpGuard(tester);
      docs().apply(setExposure(0.7));
      await tester.pump();
      expect(exposureOnDisk(path), isNull, reason: '保存还在防抖里等着');

      tester.binding.handleAppLifecycleStateChanged(state);
      expect(
        await until(tester, () => exposureOnDisk(path) == 0.7),
        isTrue,
        reason: '进后台时立即写盘（假时钟没有走：防抖的计时器不可能到点）',
      );

      // The same after returning to the foreground, editing again and leaving again.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      docs().apply(setExposure(-0.3));
      tester.binding.handleAppLifecycleStateChanged(state);
      expect(await until(tester, () => exposureOnDisk(path) == -0.3), isTrue);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });
  }

  testWidgets('事务还开着（手指按着滑块）时进后台：先提交，这一步也写进磁盘', (tester) async {
    final path = await open(tester, 'a.jpg');
    await pumpGuard(tester);
    c.read(isUserDraggingSliderProvider.notifier).set(true);
    docs().edit(setExposure(0.4));
    expect(c.read(documentProvider).inTransaction, isTrue);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(c.read(documentProvider).inTransaction, isFalse);
    expect(await until(tester, () => exposureOnDisk(path) == 0.4), isTrue);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });

  testWidgets('退出确认之后（Windows 关窗口：didRequestAppExit）：写完才答应退出', (tester) async {
    final path = await open(tester, 'a.jpg');
    await pumpGuard(tester);
    docs().apply(setExposure(1.2));
    await tester.pump();
    expect(exposureOnDisk(path), isNull);

    expect(await requestExit(tester), AppExitResponse.exit);
    // Already on disk when the exit is granted: nothing waits here.
    expect(exposureOnDisk(path), 1.2);
  });

  testWidgets('要确认时：点「取消」不退出，保存照旧走防抖；点「退出」才写盘、才退出', (tester) async {
    final path = await open(tester, 'a.jpg');
    c.read(skipExitConfirmProvider.notifier).set(false);
    await pumpGuard(tester);
    docs().apply(setExposure(0.25));

    var response = await requestExit(
      tester,
      onDialog: () async {
        expect(find.text('exitConfirmTitle'), findsOneWidget);
        await tester.tap(find.text('cancel'));
        await tester.pump();
      },
    );
    expect(response, AppExitResponse.cancel);
    for (var i = 0; i < 5; i++) {
      await step(tester);
    }
    expect(exposureOnDisk(path), isNull, reason: '没有退出：保存照旧走防抖');

    response = await requestExit(
      tester,
      onDialog: () async {
        await tester.tap(find.text('exit'));
        await tester.pump();
      },
    );
    expect(response, AppExitResponse.exit);
    expect(exposureOnDisk(path), 0.25);
  });

  testWidgets('事务开着时确认退出：先提交再写盘', (tester) async {
    final path = await open(tester, 'a.jpg');
    await pumpGuard(tester);
    docs().begin();
    docs().preview(setExposure(-1.5));

    expect(await requestExit(tester), AppExitResponse.exit);
    expect(c.read(documentProvider).inTransaction, isFalse);
    expect(exposureOnDisk(path), -1.5);
  });

  testWidgets('没有等着的保存：退出不被拖住；自动保存关着：不写', (tester) async {
    final path = await open(tester, 'a.jpg');
    await pumpGuard(tester);
    expect(await requestExit(tester), AppExitResponse.exit);
    expect(exposureOnDisk(path), isNull);

    await tester.runAsync(() => c.read(sidecarEnabledProvider.notifier).loaded);
    c.read(sidecarEnabledProvider.notifier).set(false);
    docs().apply(setExposure(0.9));
    expect(await requestExit(tester), AppExitResponse.exit);
    expect(exposureOnDisk(path), isNull, reason: '自动保存关着：退出时也不写');
  });

  testWidgets('写盘失败不是静默的：照平时的规则提示；退出时另外问一次「仍然退出？」', (tester) async {
    final path = await open(tester, 'a.jpg');
    await pumpGuard(tester);
    final notices = <SidecarNotice>[];
    final sub = SidecarService.notices.listen(notices.add);
    addTearDown(sub.cancel);
    // A folder in place of the sidecar makes the write fail.
    Directory(SidecarService.sidecarPath(path)).createSync();
    docs().apply(setExposure(0.6));

    // First time: Cancel in the second dialog does not exit.
    var response = await requestExit(
      tester,
      onDialog: () async {
        expect(find.text('exitUnsavedTitle'), findsOneWidget);
        await tester.tap(find.text('cancel'));
        await tester.pump();
      },
    );
    expect(response, AppExitResponse.cancel);
    expect(notices, isNotEmpty, reason: '失败按平时的规则报出来（界面上是提示条）');
    expect(notices.every((n) => n.rawPath == path), isTrue);

    // Edit and exit again: the write still fails, and choosing to exit anyway exits.
    docs().apply(setExposure(0.65));
    response = await requestExit(
      tester,
      onDialog: () async {
        expect(find.text('exitUnsavedTitle'), findsOneWidget);
        await tester.tap(find.text('exitAnyway'));
        await tester.pump();
      },
    );
    expect(response, AppExitResponse.exit);

    // Without a new edit it is still not saved: asked again, with the reason reported once more.
    notices.clear();
    response = await requestExit(
      tester,
      onDialog: () async {
        expect(find.text('exitUnsavedBody'), findsOneWidget);
        await tester.tap(find.text('cancel'));
        await tester.pump();
      },
    );
    expect(response, AppExitResponse.cancel);
    expect(notices.map((n) => n.rawPath), [path]);

    // A failure on going to the background is reported the same way. Repeated identical failures of
    // one path are reported once, so this uses another cause.
    notices.clear();
    Directory(SidecarService.sidecarPath(path)).deleteSync();
    File(SidecarService.sidecarPath(path)).writeAsStringSync('{"someone else wrote this": true}');
    docs().apply(setExposure(0.8));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    expect(await until(tester, () => notices.isNotEmpty), isTrue, reason: '进后台时写不进去：照平时的规则提示');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const SizedBox.shrink());
    c.dispose();
  });

  testWidgets('失败过一次，问题解除之后不再编辑：退出时写上了，不问', (tester) async {
    final path = await open(tester, 'a.jpg');
    await pumpGuard(tester);
    final notices = <SidecarNotice>[];
    final sub = SidecarService.notices.listen(notices.add);
    addTearDown(sub.cancel);
    final blocker = Directory(SidecarService.sidecarPath(path))..createSync();
    docs().apply(setExposure(0.6));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    expect(await until(tester, () => notices.isNotEmpty), isTrue);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    blocker.deleteSync();

    expect(await requestExit(tester), AppExitResponse.exit);
    expect(exposureOnDisk(path), 0.6);
    await tester.pumpWidget(const SizedBox.shrink());
    c.dispose();
  });

  testWidgets('写入一直没有结果：15 秒之后问；取消之后接着写，写成了', (tester) async {
    final path = await open(tester, 'a.jpg');
    await pumpGuard(tester);
    // A photo without a document that has only a rating: its size is probed before the write, and
    // this probe never ends.
    final probe = Completer<SourceInfo?>();
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) => probe.future;
    c.read(shotsNotifierProvider.notifier).updateRating(path, 4);

    AppExitResponse? response;
    tester.binding.handleRequestAppExit().then((r) => response = r);
    await step(tester);
    await tester.pump(const Duration(milliseconds: 14900));
    expect(find.byType(AlertDialog), findsNothing);
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('exitStillSaving'), findsOneWidget);
    await tester.tap(find.text('cancel'));
    expect(await until(tester, () => response != null), isTrue);
    expect(response, AppExitResponse.cancel);

    probe.complete(_grid);
    final file = File(SidecarService.sidecarPath(path));
    expect(await until(tester, () => file.existsSync() && file.readAsStringSync().contains('"rating":4')), isTrue);
  });

  test('退出的两条路（Windows 关窗口、Android 返回键 / 手势）都只经过 AppExitGuard.confirmExit', () {
    // Android back is handled by the PopScope of DevelopScreen, which is too large for this test.
    // The source shows that it calls confirmExit (confirm, commit, write) and not only a dialog.
    final screen = File('lib/screens/develop_screen.dart').readAsStringSync();
    final popScope = screen.substring(screen.indexOf('onPopInvokedWithResult'));
    expect(popScope, contains('await AppExitGuard.confirmExit('));
    expect(RegExp(r'confirmed\)\s*SystemNavigator\.pop\(\)').hasMatch(popScope), isTrue);
    // The confirmation dialog cannot be called on its own, without the save.
    final guard = File('lib/widgets/app/app_exit_guard.dart').readAsStringSync();
    expect(guard, contains('static Future<bool> _showExitConfirmDialog('));
    // Nothing else in lib/ may exit directly. "Restart and update" exits only after saving, see
    // update_flow_test.dart.
    final direct = RegExp(r'SystemNavigator\.pop\(|exitApplication\(|\bexit\(\d');
    final hits = [
      for (final f in Directory('lib').listSync(recursive: true).whereType<File>())
        if (f.path.endsWith('.dart'))
          for (final (i, line) in f.readAsLinesSync().indexed)
            if (direct.hasMatch(line) && !line.trimLeft().startsWith('//'))
              '${f.path.replaceAll(r'\', '/')}:${i + 1}',
    ];
    expect(hits, hasLength(2), reason: '$hits');
    expect(hits, contains(startsWith('lib/screens/develop_screen.dart:')));
    expect(hits, contains(startsWith('lib/widgets/app/app_exit_guard.dart:')));
    expect('await quit();'.allMatches(guard), hasLength(1));
    expect(guard.indexOf('await quit();'), greaterThan(guard.indexOf("return refuse('updateUnsaved')")));
  });
}
