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

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/persistence/codec_v2/sidecar_v2_io.dart';
import 'package:lightkiln/services/export/sidecar_service.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/app/app_exit_guard.dart';

const _grid = SourceInfo(800, 600);

void main() {
  late ProviderContainer c;
  late Directory dir;

  setUp(() async {
    // Auto-save is on. Exiting shows no confirmation, which has a test of its own.
    SharedPreferences.setMockInitialValues({'skip_exit_confirm': true});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('lightkiln_exit_flush_');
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
    final f = File(SidecarV2Io.sidecarPath(path));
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
      expect(await until(tester, () => find.byType(AlertDialog).evaluate().isNotEmpty), isTrue, reason: 'a dialog should appear');
      await onDialog();
    }
    expect(await until(tester, () => response != null), isTrue, reason: 'the exit request got no answer');
    return response!;
  }

  for (final state in const [AppLifecycleState.hidden, AppLifecycleState.paused, AppLifecycleState.detached]) {
    testWidgets('an edit is in the sidecar on disk as soon as the app becomes ${state.name}, without waiting 500 ms', (tester) async {
      final path = await open(tester, 'a.jpg');
      await pumpGuard(tester);
      docs().apply(setExposure(0.7));
      await tester.pump();
      expect(exposureOnDisk(path), isNull, reason: 'the save is still waiting for the debounce');

      tester.binding.handleAppLifecycleStateChanged(state);
      expect(
        await until(tester, () => exposureOnDisk(path) == 0.7),
        isTrue,
        reason: 'written at once when the app goes to the background (the fake clock has not moved, so the debounce timer cannot have fired)',
      );

      // The same after returning to the foreground, editing again and leaving again.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      docs().apply(setExposure(-0.3));
      tester.binding.handleAppLifecycleStateChanged(state);
      expect(await until(tester, () => exposureOnDisk(path) == -0.3), isTrue);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });
  }

  testWidgets('going to the background with an open transaction (finger on a slider) commits it first and writes that step too', (tester) async {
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

  testWidgets('a confirmed exit (window close on Windows, didRequestAppExit) is granted only after the write', (tester) async {
    final path = await open(tester, 'a.jpg');
    await pumpGuard(tester);
    docs().apply(setExposure(1.2));
    await tester.pump();
    expect(exposureOnDisk(path), isNull);

    expect(await requestExit(tester), AppExitResponse.exit);
    // Already on disk when the exit is granted: nothing waits here.
    expect(exposureOnDisk(path), 1.2);
  });

  testWidgets('with a confirmation: Cancel does not exit and leaves the save to the debounce, Exit writes and then exits', (tester) async {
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
    expect(exposureOnDisk(path), isNull, reason: 'not exited, so the save still waits for the debounce');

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

  testWidgets('a confirmed exit with an open transaction commits it before writing', (tester) async {
    final path = await open(tester, 'a.jpg');
    await pumpGuard(tester);
    docs().begin();
    docs().preview(setExposure(-1.5));

    expect(await requestExit(tester), AppExitResponse.exit);
    expect(c.read(documentProvider).inTransaction, isFalse);
    expect(exposureOnDisk(path), -1.5);
  });

  testWidgets('nothing pending does not delay the exit, and with auto-save off nothing is written', (tester) async {
    final path = await open(tester, 'a.jpg');
    await pumpGuard(tester);
    expect(await requestExit(tester), AppExitResponse.exit);
    expect(exposureOnDisk(path), isNull);

    await tester.runAsync(() => c.read(sidecarEnabledProvider.notifier).loaded);
    c.read(sidecarEnabledProvider.notifier).set(false);
    docs().apply(setExposure(0.9));
    expect(await requestExit(tester), AppExitResponse.exit);
    expect(exposureOnDisk(path), isNull, reason: 'with auto-save off, exiting writes nothing either');
  });

  testWidgets('a failed write is reported as usual, and on exit a second dialog asks whether to exit anyway', (tester) async {
    final path = await open(tester, 'a.jpg');
    await pumpGuard(tester);
    final notices = <SidecarNotice>[];
    final sub = SidecarService.notices.listen(notices.add);
    addTearDown(sub.cancel);
    // A folder in place of the sidecar makes the write fail.
    Directory(SidecarV2Io.sidecarPath(path)).createSync();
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
    expect(notices, isNotEmpty, reason: 'the failure is reported as usual (a snack bar in the UI)');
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
    Directory(SidecarV2Io.sidecarPath(path)).deleteSync();
    File(SidecarV2Io.sidecarPath(path)).writeAsStringSync('{"someone else wrote this": true}');
    docs().apply(setExposure(0.8));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    expect(await until(tester, () => notices.isNotEmpty), isTrue, reason: 'a failed write on going to the background is reported as usual');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const SizedBox.shrink());
    c.dispose();
  });

  testWidgets('after a failure whose cause is gone, exiting without a new edit saves and does not ask', (tester) async {
    final path = await open(tester, 'a.jpg');
    await pumpGuard(tester);
    final notices = <SidecarNotice>[];
    final sub = SidecarService.notices.listen(notices.add);
    addTearDown(sub.cancel);
    final blocker = Directory(SidecarV2Io.sidecarPath(path))..createSync();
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

  testWidgets('a write without a result leads to the question after 15 seconds; after Cancel it goes on and succeeds', (tester) async {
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
    final file = File(SidecarV2Io.sidecarPath(path));
    expect(await until(tester, () => file.existsSync() && file.readAsStringSync().contains('"rating":4')), isTrue);
  });

  test('both ways to exit (window close on Windows, back on Android) go only through AppExitGuard.confirmExit', () {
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
