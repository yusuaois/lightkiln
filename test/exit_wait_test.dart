// Exit stops tethering: after the save, and edits made meanwhile are saved too. A camera that does
// not stop or fails does not block the exit, and without tethering nothing is touched. A long wait
// shows a "Saving" dialog, and a second exit request during an exit does not start over.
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
import 'package:lightkiln/services/camera/camera_controller.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/services/notifications/tether_notification_service.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/app/app_exit_guard.dart';

import 'helpers/temp_dir.dart';

const _grid = SourceInfo(800, 600);

/// A fake camera. [onStop] runs when it is stopped.
class _Camera implements CameraController {
  _Camera(this.onStop);
  final Future<void> Function() onStop;
  final _events = StreamController<CameraEvent>();
  int stops = 0;

  @override
  Future<List<DetectedCamera>> detectCameras() async => const [];

  @override
  Stream<CameraEvent> startTether({required DetectedCamera camera, required String saveFolder}) => _events.stream;

  @override
  Future<void> stopTether() {
    stops++;
    return onStop();
  }

  @override
  Future<void> triggerCapture() async {}

  @override
  bool get isActive => true;
}

void main() {
  late ProviderContainer c;
  late Directory dir;
  late String photo;

  setUp(() {
    SharedPreferences.setMockInitialValues({'skip_exit_confirm': true});
    TetherNotificationService.debugDisabled = true;
    addTearDown(() => TetherNotificationService.debugDisabled = false);
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    addTearDown(() => SourceProbe.debugOverride = null);
    dir = Directory.systemTemp.createTempSync('lightkiln_exit_tether_');
    photo = p.join(dir.path, 'a.jpg');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
      ],
    );
    c.listen(documentProvider, (_, _) {});
  });

  /// Lets real async work (file access) run for a moment, then the queued microtasks of the fake
  /// clock zone. Does not move the fake clock.
  Future<void> step(WidgetTester tester) async {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump();
  }

  Future<void> until(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 500 && !done(); i++) {
      await step(tester);
    }
    expect(done(), isTrue);
  }

  /// Opens a photo and builds the exit guard.
  Future<void> open(WidgetTester tester) async {
    await tester.runAsync(() async {
      File(photo).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([photo]);
      c.read(skipExitConfirmProvider);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(photo)!);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: AppExitGuard(child: Scaffold())),
      ),
    );
  }

  /// Starts tethering with a fake camera.
  Future<_Camera> tether(WidgetTester tester, {Future<void> Function()? onStop}) async {
    final camera = _Camera(onStop ?? () async {});
    await tester.runAsync(
      () => c
          .read(cameraNotifierProvider.notifier)
          .start(
            controller: camera,
            camera: const DetectedCamera(model: 'Test', port: 'usb:1'),
            saveFolder: dir.path,
          ),
    );
    expect(isTethering(c), isTrue);
    return camera;
  }

  void setExposure(double v) => c
      .read(documentProvider.notifier)
      .apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: v)));

  double? exposureOnDisk() {
    final f = File(SidecarV2Io.sidecarPath(photo));
    if (!f.existsSync()) return null;
    final json = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
    return (((json['document'] as Map)['develop'] as Map)['exposure'] as num?)?.toDouble();
  }

  /// Sends an exit request. The answer is added to the returned list.
  List<AppExitResponse> requestExit(WidgetTester tester) {
    final responses = <AppExitResponse>[];
    unawaited(tester.binding.handleRequestAppExit().then(responses.add));
    return responses;
  }

  /// Keeps the save from finishing until the returned [Completer] completes: the photo has only a
  /// rating and no document, so its size is probed before the write.
  Completer<SourceInfo?> stallSaving() {
    final probe = Completer<SourceInfo?>();
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) => probe.future;
    c.read(shotsNotifierProvider.notifier).updateRating(photo, 4);
    return probe;
  }

  /// Advances the fake clock and finishes dialog animations.
  Future<void> elapse(WidgetTester tester, int ms) async {
    await step(tester);
    await tester.pump(Duration(milliseconds: ms));
    await step(tester);
  }

  /// Disposes the container and deletes the temp folder before the test ends. Folder watchers have
  /// to stop here.
  Future<void> finish(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    c.dispose();
    await tester.pump(const Duration(seconds: 1));
    await deleteTempDirIn(tester, dir);
  }

  testWidgets('tethering: the camera and the watcher stop after the save, and the app exits once they have stopped', (tester) async {
    await open(tester);
    double? atStop;
    final camera = await tether(tester, onStop: () async => atStop = exposureOnDisk());
    setExposure(0.7);
    final responses = requestExit(tester);
    await until(tester, () => responses.isNotEmpty);
    expect(responses, [AppExitResponse.exit]);
    expect(camera.stops, 1);
    expect(atStop, 0.7);
    expect(isTethering(c), isFalse);
    expect(c.read(tetherSessionNotifierProvider), isNull);
    await finish(tester);
  });

  testWidgets('an edit made while stopping is saved too', (tester) async {
    await open(tester);
    final stopping = Completer<void>();
    final camera = await tether(tester, onStop: () => stopping.future);
    setExposure(0.7);
    final responses = requestExit(tester);
    await until(tester, () => camera.stops == 1);
    setExposure(1.1);
    stopping.complete();
    await until(tester, () => responses.isNotEmpty);
    expect(exposureOnDisk(), 1.1);
    await finish(tester);
  });

  testWidgets('a camera that never stops: the app exits after 5 seconds', (tester) async {
    await open(tester);
    final camera = await tether(tester, onStop: () => Completer<void>().future);
    final responses = requestExit(tester);
    await until(tester, () => camera.stops == 1);
    await tester.pump(const Duration(milliseconds: 4900));
    await step(tester);
    expect(responses, isEmpty);
    await tester.pump(const Duration(milliseconds: 200));
    await until(tester, () => responses.isNotEmpty);
    expect(responses, [AppExitResponse.exit]);
    await finish(tester);
  });

  testWidgets('an error while stopping: the watcher still stops and the app exits', (tester) async {
    await open(tester);
    await tether(tester, onStop: () async => throw const SocketException('gone'));
    final responses = requestExit(tester);
    await until(tester, () => responses.isNotEmpty);
    expect(responses, [AppExitResponse.exit]);
    expect(isTethering(c), isFalse);
    await finish(tester);
  });

  testWidgets('no tethering: nothing is touched, and unused providers are not created', (tester) async {
    await open(tester);
    var responses = requestExit(tester);
    await until(tester, () => responses.isNotEmpty);
    expect(c.exists(cameraNotifierProvider), isFalse);

    // Used once and already stopped.
    final camera = await tether(tester);
    await tester.runAsync(() => stopTethering(c));
    expect(camera.stops, 1);
    responses = requestExit(tester);
    await until(tester, () => responses.isNotEmpty);
    expect(camera.stops, 1);
    await finish(tester);
  });

  testWidgets('Cancel leaves tethering alone', (tester) async {
    await open(tester);
    c.read(skipExitConfirmProvider.notifier).set(false);
    final camera = await tether(tester);
    final responses = requestExit(tester);
    await until(tester, () => find.text('cancel').evaluate().isNotEmpty);
    await tester.tap(find.text('cancel'));
    await until(tester, () => responses.isNotEmpty);
    expect(responses, [AppExitResponse.cancel]);
    expect(camera.stops, 0);
    expect(isTethering(c), isTrue);
    await tester.runAsync(() => stopTethering(c));
    await finish(tester);
  });

  testWidgets('a second request during an exit: one confirmation, one stop, and the same result for every request', (tester) async {
    await open(tester);
    c.read(skipExitConfirmProvider.notifier).set(false);
    final stopping = Completer<void>();
    final camera = await tether(tester, onStop: () => stopping.future);
    final first = requestExit(tester);
    await until(tester, () => find.text('exit').evaluate().isNotEmpty);
    final second = requestExit(tester);
    await elapse(tester, 500);
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.text('exit'));
    await until(tester, () => camera.stops == 1);
    final third = requestExit(tester);
    await elapse(tester, 500);
    expect(find.byType(AlertDialog), findsNothing);
    stopping.complete();
    await until(tester, () => third.isNotEmpty);
    expect([first, second, third], everyElement([AppExitResponse.exit]));
    expect(camera.stops, 1);
    await finish(tester);
  });

  testWidgets('a request after Cancel asks again', (tester) async {
    await open(tester);
    c.read(skipExitConfirmProvider.notifier).set(false);
    for (final (button, response) in [('cancel', AppExitResponse.cancel), ('exit', AppExitResponse.exit)]) {
      final responses = requestExit(tester);
      await until(tester, () => find.text(button).evaluate().isNotEmpty);
      await tester.tap(find.text(button));
      await until(tester, () => responses.isNotEmpty);
      expect(responses, [response]);
      await elapse(tester, 500);
      expect(find.byType(AlertDialog), findsNothing);
    }
    await finish(tester);
  });

  testWidgets('a save that hangs shows the "Saving" dialog after 1 second, which neither back nor a tap outside closes; it goes away when the save ends and the app exits', (tester) async {
    await open(tester);
    final probe = stallSaving();
    final responses = requestExit(tester);
    await elapse(tester, 900);
    expect(find.text('exitSaving'), findsNothing);
    await elapse(tester, 200);
    expect(find.text('exitSaving'), findsOneWidget);
    await elapse(tester, 500);
    await tester.binding.handlePopRoute();
    await tester.tapAt(const Offset(5, 5));
    await elapse(tester, 500);
    expect(find.text('exitSaving'), findsOneWidget);
    expect(responses, isEmpty);

    probe.complete(_grid);
    await until(tester, () => responses.isNotEmpty);
    expect(responses, [AppExitResponse.exit]);
    await elapse(tester, 500);
    expect(find.text('exitSaving'), findsNothing);
    await finish(tester);
  });

  testWidgets('after 15 seconds the "Saving" dialog closes before the question whether to exit anyway; stopping the camera starts the time over', (tester) async {
    await open(tester);
    final camera = await tether(tester, onStop: () => Completer<void>().future);
    stallSaving();
    final responses = requestExit(tester);
    await elapse(tester, 1100);
    expect(find.text('exitSaving'), findsOneWidget);
    await elapse(tester, 14000);
    await elapse(tester, 500);
    expect(find.text('exitSaving'), findsNothing);
    expect(find.text('exitStillSaving'), findsOneWidget);
    expect(camera.stops, 0);

    await tester.tap(find.text('exitAnyway'));
    await elapse(tester, 500);
    expect(find.text('exitSaving'), findsNothing);
    await elapse(tester, 600);
    expect(find.text('exitSaving'), findsOneWidget);
    // 5 seconds to stop tethering and 5 seconds for another save, both without a result.
    await elapse(tester, 5000);
    expect(camera.stops, 1);
    expect(responses, isEmpty);
    await elapse(tester, 5000);
    await until(tester, () => responses.isNotEmpty);
    expect(responses, [AppExitResponse.exit]);
    await elapse(tester, 500);
    expect(find.text('exitSaving'), findsNothing);
    await finish(tester);
  });

  testWidgets('a save that ends at once never shows the "Saving" dialog', (tester) async {
    await open(tester);
    setExposure(0.7);
    final responses = requestExit(tester);
    await until(tester, () {
      expect(find.text('exitSaving'), findsNothing);
      return responses.isNotEmpty;
    });
    await elapse(tester, 2000);
    expect(find.text('exitSaving'), findsNothing);
    expect(exposureOnDisk(), 0.7);
    await finish(tester);
  });

  testWidgets('the confirmation tells the truth: edits are saved automatically, or will be lost with auto-save off', (tester) async {
    await open(tester);
    c.read(skipExitConfirmProvider.notifier).set(false);
    await tester.runAsync(() => c.read(sidecarEnabledProvider.notifier).loaded);
    for (final (enabled, body) in [(true, 'exitConfirmBody'), (false, 'exitConfirmBodyNoSave')]) {
      c.read(sidecarEnabledProvider.notifier).set(enabled);
      final responses = requestExit(tester);
      await until(tester, () => find.text('cancel').evaluate().isNotEmpty);
      expect(find.text(body), findsOneWidget);
      await tester.tap(find.text('cancel'));
      await until(tester, () => responses.isNotEmpty);
      await elapse(tester, 500);
    }
    await finish(tester);
  });
}
