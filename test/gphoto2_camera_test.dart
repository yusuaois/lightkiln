// Tethering on the desktop: how commands are built and stopped, how photos reach the save folder,
// and that every failure ends in the disconnected state. On Linux and macOS a fake runs as a real
// sh process. After native/camera/build.sh, the real helper also runs against its fake camera.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/services/camera/camera_controller.dart';
import 'package:lightkiln/services/camera/gphoto2_camera_controller.dart';
import 'package:lightkiln/services/notifications/tether_notification_service.dart';
import 'package:lightkiln/state/providers.dart';

import 'helpers/log_lines.dart';
import 'helpers/temp_dir.dart';

const _camera = DetectedCamera(model: 'Test Camera', port: 'usb:001,003');

/// A fake gphoto2: takes the photos listed in the settings file next to it, writing a tmpfile and
/// renaming it like the real one, then waits and exits cleanly on INT. Logs its arguments, current
/// folder and LC_ALL to the log file next to it.
const _fakeGphoto2 = r'''#!/bin/sh
here=${0%/*}
. "$here/settings"
printf '%s\n' "$PWD" "$LC_ALL" "$@" > "$here/log"
trap 'echo interrupted >> "$here/log"; exit 0' INT
echo "Waiting for events from camera. Press Ctrl-C to abort."
for shot in $SHOTS; do
  echo "UNKNOWN PTP Event c107"
  printf '%s' "$shot" > tmpfileXy12Zw
  mv tmpfileXy12Zw "$shot.JPG"
  echo "Saving file as $shot.JPG"
done
printf half > tmpfileHalf00
[ -n "$FAIL" ] && { echo "*** Error: camera went away" >&2; exit 1; }
while :; do sleep 0.05; done
''';

/// A fake lightkiln_camera: takes a photo for each `capture` line and exits on `quit` or when stdin
/// closes. Logs its arguments and the lines it receives to the log file next to it.
const _fakeHelper = r'''#!/bin/sh
here=${0%/*}
printf '%s\n' "$PWD" "$@" > "$here/log"
echo "Connected to DC-S5"
shot=0
while read -r line; do
  echo "$line" >> "$here/log"
  [ "$line" = quit ] && break
  shot=$((shot + 1))
  echo Capturing
  printf '%s' "$shot" > tmpfile
  mv tmpfile "IMG_$shot.JPG"
  echo "Saving file as IMG_$shot.JPG"
done
echo closed >> "$here/log"
''';

/// Fake detection. Never answers while a file `hang` is beside it, otherwise answers after half a
/// second. Writes its process id to `detect.pid`. A tether call logs one line, after a line
/// `overlap` when the detection is still running.
const _fakeDetect = r'''#!/bin/sh
here=${0%/*}
case "$*" in
*--auto-detect*)
  echo $$ > "$here/detect.pid"
  while [ -f "$here/hang" ]; do sleep 0.05; done
  sleep 0.5
  echo "DC-S5                          usb:04da,2382"
  ;;
*)
  kill -0 "$(cat "$here/detect.pid")" 2>/dev/null && echo overlap >> "$here/log"
  echo tether >> "$here/log"
  ;;
esac
''';

void main() {
  late Directory root;
  late Directory saves;
  late File log;

  setUp(() {
    root = Directory.systemTemp.createTempSync('lightkiln_gphoto2_');
    saves = Directory(p.join(root.path, 'saves'))..createSync();
    log = File(p.join(root.path, 'log'));
    addTearDown(() => deleteTempDir(root));
  });

  List<String> names([Directory? dir]) => [for (final e in (dir ?? saves).listSync()) p.basename(e.path)]..sort();

  /// All events of a session. Completes only when the stream closes.
  Future<List<CameraEvent>> collect(Stream<CameraEvent> events) => events.toList();

  Future<void> until(bool Function() done) async {
    final sw = Stopwatch()..start();
    while (!done()) {
      if (sw.elapsed > const Duration(seconds: 10)) fail('timed out');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  group('real processes', () {
    late String gphoto2;

    String script(String name, String body) {
      final file = File(p.join(root.path, name))..writeAsStringSync(body);
      if (!Platform.isWindows) Process.runSync('chmod', ['+x', file.path]);
      return file.path;
    }

    void settings({required String shots, bool fails = false}) =>
        File(p.join(root.path, 'settings')).writeAsStringSync("SHOTS='$shots'\nFAIL='${fails ? 1 : ''}'\n");

    setUp(() {
      gphoto2 = script('fake gphoto2', _fakeGphoto2);
      settings(shots: 'IMG_1 IMG_2');
    });

    Gphoto2CameraController native() => Gphoto2CameraController(command: gphoto2, bundled: false);

    final here = Platform.isWindows ? 'the fake command is a sh script' : false;

    test('photos reach the save folder and existing files stay; a stop exits cleanly and removes the inbox', () async {
      File(p.join(saves.path, 'IMG_1.JPG')).writeAsStringSync('old');
      final controller = native();
      final events = <CameraEvent>[];
      final done = controller.startTether(camera: _camera, saveFolder: saves.path).listen(events.add).asFuture<void>();
      expect(controller.isActive, isTrue);
      await until(() => events.whereType<CameraShotSaved>().length == 2);
      await controller.stopTether();
      expect(controller.isActive, isFalse);
      await done;

      expect(names(), ['IMG_1.JPG', 'IMG_1_1.JPG', 'IMG_2.JPG']);
      expect(File(p.join(saves.path, 'IMG_1.JPG')).readAsStringSync(), 'old');
      expect(File(p.join(saves.path, 'IMG_1_1.JPG')).readAsStringSync(), 'IMG_1');
      expect(events.whereType<CameraShotSaved>().map((e) => e.filename).toSet(), {'IMG_1_1.JPG', 'IMG_2.JPG'});
      expect(events.first, isA<CameraConnected>());
      expect(events.whereType<CameraTakingShot>(), hasLength(2));
      expect(events.whereType<CameraError>(), isEmpty);
      expect(events.last, isA<CameraDisconnected>());

      final lines = log.readAsLinesSync();
      expect(p.dirname(lines[0]), saves.resolveSymbolicLinksSync());
      expect(lines[1], 'C');
      expect(lines.sublist(2), [
        '--port',
        'usb:001,003',
        '--capture-tethered',
        '--keep',
        '--filename',
        '%f.%C',
        'interrupted',
      ]);
    }, skip: here);

    test('when it exits by itself (unplugged, battery empty) the reason is reported, the state is disconnected and finished photos are kept', () async {
      settings(shots: 'IMG_1 IMG_2', fails: true);
      final controller = native();
      final events = await collect(controller.startTether(camera: _camera, saveFolder: saves.path));
      expect(names(), ['IMG_1.JPG', 'IMG_2.JPG']);
      expect(events.whereType<CameraError>().map((e) => e.message), [
        '*** Error: camera went away',
        'cameraExited',
      ]);
      expect(events.last, isA<CameraDisconnected>());
      expect(controller.isActive, isFalse);

      // Connecting again works as usual.
      settings(shots: 'IMG_3');
      final again = controller.startTether(camera: _camera, saveFolder: saves.path);
      final rest = <CameraEvent>[];
      again.listen(rest.add);
      await until(() => rest.whereType<CameraShotSaved>().isNotEmpty);
      await controller.stopTether();
      expect(names(), ['IMG_1.JPG', 'IMG_2.JPG', 'IMG_3.JPG']);
    }, skip: here);

    test('stopping right after the start, or twice, still stops cleanly', () async {
      final controller = native();
      final events = collect(controller.startTether(camera: _camera, saveFolder: saves.path));
      await Future.wait([controller.stopTether(), controller.stopTether()]);
      expect(controller.isActive, isFalse);
      expect((await events).last, isA<CameraDisconnected>());
      expect(names().where((n) => n.startsWith('lightkiln-in')), isEmpty);
      await controller.stopTether();
    }, skip: here);

    test('starting during a session throws and leaves that session alone', () async {
      final controller = native();
      final events = collect(controller.startTether(camera: _camera, saveFolder: saves.path));
      expect(
        () => controller.startTether(camera: _camera, saveFolder: saves.path),
        throwsA(isA<CameraException>()),
      );
      expect(controller.isActive, isTrue);
      await controller.stopTether();
      await events;
    }, skip: here);

    test('bundled helper: connected only once it says so, takes a photo on request, and exits cleanly when stdin closes', () async {
      final folder = Directory(p.join(root.path, r"100% (照片) &a;$HOME'b"))..createSync();
      final controller = Gphoto2CameraController(command: script('fake helper', _fakeHelper), bundled: true);
      final events = <CameraEvent>[];
      final done = controller.startTether(camera: _camera, saveFolder: folder.path).listen(events.add).asFuture<void>();
      await until(() => events.isNotEmpty);
      expect((events.first as CameraConnected).model, 'DC-S5');
      await controller.triggerCapture();
      await controller.triggerCapture();
      await until(() => events.whereType<CameraShotSaved>().length == 2);
      await controller.stopTether();
      await controller.triggerCapture();
      await done;
      expect(names(folder), ['IMG_1.JPG', 'IMG_2.JPG']);
      expect(events.whereType<CameraTakingShot>(), hasLength(2));
      expect(events.whereType<CameraError>(), isEmpty);
      final lines = log.readAsLinesSync();
      expect(p.dirname(lines[0]), folder.resolveSymbolicLinksSync());
      expect(lines.sublist(1), [
        '--port',
        'usb:001,003',
        '--capture-tethered',
        '--filename',
        '%f.%C',
        'capture',
        'capture',
        'closed',
      ]);
    }, skip: here);

    test('exiting the app while connected waits for the stop, and the helper exits by itself', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
      TetherNotificationService.debugDisabled = true;
      addTearDown(() => TetherNotificationService.debugDisabled = false);
      final c = ProviderContainer();
      addTearDown(c.dispose);
      await c
          .read(cameraNotifierProvider.notifier)
          .start(
            controller: Gphoto2CameraController(command: script('fake helper', _fakeHelper), bundled: true),
            camera: _camera,
            saveFolder: saves.path,
          );
      await until(() => c.read(cameraNotifierProvider).modelName == 'DC-S5');
      expect(isTethering(c), isTrue);
      await stopTethering(c);
      expect(isTethering(c), isFalse);
      expect(log.readAsLinesSync().last, 'closed');
      expect(names(), isEmpty, reason: 'the inbox is deleted');
    }, skip: here);

    group('detection processes', () {
      late File pid;

      setUp(() {
        pid = File(p.join(root.path, 'detect.pid'));
        addTearDown(() {
          if (pid.existsSync()) Process.runSync('kill', ['-9', pid.readAsStringSync().trim()]);
        });
      });

      Gphoto2CameraController detector({Duration wait = const Duration(seconds: 8)}) =>
          Gphoto2CameraController(command: script('fake detect', _fakeDetect), bundled: true, detectWait: wait);

      Future<void> running() => until(() => pid.existsSync() && pid.readAsStringSync().trim().isNotEmpty);

      bool alive() => Process.runSync('kill', ['-0', pid.readAsStringSync().trim()]).exitCode == 0;

      test('no answer: reports a timeout in time, and the process has ended', () async {
        File(p.join(root.path, 'hang')).createSync();
        await expectLater(
          detector(wait: const Duration(milliseconds: 300)).detectCameras(),
          throwsA(isA<CameraException>().having((e) => e.message, 'message', 'cameraUsbTimeout')),
        );
        await until(() => !alive());
      }, skip: here);

      test('tethering before the answer: ends the detection first, so that two processes never use the camera at once', () async {
        final found = detector().detectCameras().then<Object>((cameras) => cameras, onError: (Object e) => e);
        await running();
        await collect(detector().startTether(camera: _camera, saveFolder: saves.path));
        expect(log.readAsLinesSync(), ['tether']);
        expect(await found, isA<CameraException>());
      }, skip: here);

      test('quitting the app before the answer: ends the detection', () async {
        File(p.join(root.path, 'hang')).createSync();
        final found = detector().detectCameras().then<Object>((cameras) => cameras, onError: (Object e) => e);
        await running();
        await Gphoto2CameraController.stopDetecting();
        expect(alive(), isFalse);
        expect(await found, isA<CameraException>());
      }, skip: here);
    });

    final helper = File('build/camera/test/lightkiln_camera').absolute;
    test('the real helper with the fake camera: detect, take a photo, unplug and plug in again, stop', () async {
      final camera = Directory(p.join(root.path, 'camera'))..createSync();
      final fake = {'FAKE_DIR': camera.path, 'FAKE_BRAND': 'panasonic', 'FAKE_FILES': 'JPG,RW2'};
      void hand(String action) =>
          File(p.join(camera.path, 'control')).writeAsStringSync('$action\n', mode: FileMode.append);
      final controller = Gphoto2CameraController(
        command: helper.path,
        bundled: true,
        start: (command, arguments, {workingDirectory, environment}) =>
            Process.start(command, arguments, workingDirectory: workingDirectory, environment: fake),
      );
      final found = await controller.detectCameras();
      expect(found.map((c) => '$c'), ['DC-S5 (usb:04da,2382)']);
      final events = <CameraEvent>[];
      final done = controller
          .startTether(camera: found.single, saveFolder: saves.path)
          .listen(events.add)
          .asFuture<void>();
      Future<void> saved(int count) => until(() => events.whereType<CameraShotSaved>().length == count);
      await until(() => events.whereType<CameraConnected>().isNotEmpty);
      await controller.triggerCapture();
      await saved(2);
      hand('unplug');
      await until(() => events.whereType<CameraLost>().isNotEmpty);
      hand('press');
      hand('plug');
      await saved(4);
      expect(events.whereType<CameraConnected>(), hasLength(2));
      await controller.stopTether();
      await done;
      expect(events.whereType<CameraError>(), isEmpty);
      expect(names(), hasLength(4));
    }, skip: helper.existsSync() ? here : 'run native/camera/build.sh first');
  });

  group('fake processes', () {
    late _FakeProcess process;
    late List<List<String>> started, ran;
    late List<Map<String, String>?> environments;
    late Future<Process> Function(String command) answer;
    late Future<Process> Function(String command) launch;

    setUp(() {
      process = _FakeProcess();
      started = [];
      ran = [];
      environments = [];
      launch = (_) async => process;
      answer = (_) async => _FakeProcess.ended(0);
    });

    Gphoto2CameraController controller({required bool bundled, String? command, List<String>? fallbacks}) =>
        Gphoto2CameraController(
          bundled: bundled,
          command: command,
          fallbacks: fallbacks,
          now: () => DateTime(2026, 3, 4, 5, 6, 7),
          start: (exe, args, {workingDirectory, environment}) {
            if (args.contains('--auto-detect')) {
              ran.add([exe, ...args]);
              return answer(exe);
            }
            started.add([exe, ...args, 'in: $workingDirectory']);
            environments.add(environment);
            return launch(exe);
          },
        );

    Never missing(String command) => throw ProcessException(command, const [], 'No such file or directory', 2);

    String inbox(Directory folder) => p.join(folder.path, 'lightkiln-in-20260304-050607');

    test('command: runs in the inbox with a file name without a path, and keeps photos on the card except on Fujifilm cameras', () async {
      final folder = Directory(p.join(saves.path, '100% (照片)'))..createSync();
      const fuji = DetectedCamera(model: 'Fuji Fujifilm X-T4', port: 'usb:001,003');
      for (final (bundled, camera, keep) in [(false, _camera, true), (false, fuji, false), (true, _camera, false)]) {
        process = _FakeProcess();
        started.clear();
        environments.clear();
        final events = collect(
          controller(bundled: bundled, command: 'exe').startTether(camera: camera, saveFolder: folder.path),
        );
        await until(() => started.isNotEmpty);
        expect(started.single, [
          'exe',
          '--port',
          'usb:001,003',
          '--capture-tethered',
          if (keep) '--keep',
          '--filename',
          '%f.%C',
          'in: ${inbox(folder)}',
        ]);
        expect(environments.single, bundled ? null : {'LC_ALL': 'C'});
        process.exit(0);
        await events;
      }
    });

    test('the helper is looked up next to Lightkiln', () async {
      await controller(bundled: true).detectCameras();
      expect(ran.single, [p.join(p.dirname(Platform.resolvedExecutable), 'lightkiln_camera.exe'), '--auto-detect']);
    });

    test('without gphoto2 in PATH other locations are tried and the one found is used from then on; with none, it is reported as not installed', () async {
      launch = (command) async => command == '/b/gphoto2' ? process : missing(command);
      answer = (command) async => command == '/b/gphoto2' ? _FakeProcess.ended(0) : missing(command);
      final camera = controller(bundled: false, fallbacks: ['/a/gphoto2', '/b/gphoto2', '/c/gphoto2']);
      await camera.detectCameras();
      await camera.detectCameras();
      expect(ran.map((c) => c.first), ['gphoto2', '/a/gphoto2', '/b/gphoto2', '/b/gphoto2']);
      final events = collect(camera.startTether(camera: _camera, saveFolder: saves.path));
      await until(() => started.isNotEmpty);
      expect(started.single.first, '/b/gphoto2');
      process.exit(0);
      await events;

      ran.clear();
      answer = (command) async => missing(command);
      final none = controller(bundled: false, fallbacks: ['/a/gphoto2']);
      for (var i = 0; i < 2; i++) {
        await expectLater(
          none.detectCameras(),
          throwsA(isA<CameraException>().having((e) => e.message, 'message', 'cameraGphoto2Missing')),
        );
      }
      expect(ran.map((c) => c.first), ['gphoto2', '/a/gphoto2', 'gphoto2', '/a/gphoto2']);
    });

    test('detection reads model and port, and an error gives the reason', () async {
      const table =
          'Model                          Port\n'
          '----------------------------------------------------------\n'
          'DC-S5                          usb:04da,2382\r\n'
          'Nikon Z 6                      usb:001,004\n';
      answer = (_) async => _FakeProcess.ended(0, out: table);
      for (final bundled in [true, false]) {
        final found = await controller(bundled: bundled).detectCameras();
        expect(found.map((c) => '$c'), ['DC-S5 (usb:04da,2382)', 'Nikon Z 6 (usb:001,004)']);
      }
      Future<String> error({required bool bundled}) async {
        try {
          await controller(bundled: bundled).detectCameras();
        } on CameraException catch (e) {
          return e.message;
        }
        return '';
      }

      answer = (_) async => _FakeProcess.ended(3, err: '*** Error: no camera channel');
      expect(await error(bundled: true), 'cameraNoMediaFeature');
      expect(await error(bundled: false), 'cameraDetectFailed');
      answer = (command) async => missing(command);
      expect(await error(bundled: true), 'cameraHelperMissing');
      answer = (command) async => throw ProcessException(command, const [], 'Access is denied', 5);
      expect(await error(bundled: true), 'cameraStartFailed');
    });

    /// Starts a session that is bound to fail and returns the messages.
    Future<List<String>> fails({required bool bundled, String? folder}) async {
      final camera = controller(bundled: bundled);
      final events = await collect(camera.startTether(camera: _camera, saveFolder: folder ?? saves.path));
      expect(events.last, isA<CameraDisconnected>(), reason: 'back to disconnected');
      expect(events.whereType<CameraConnected>(), isEmpty);
      expect(camera.isActive, isFalse);
      if (folder == null) expect(names(), isEmpty, reason: 'the inbox is deleted');
      return [for (final e in events.whereType<CameraError>()) e.message];
    }

    test('cannot start: program missing, folder missing', () async {
      launch = (command) async => missing(command);
      expect(await fails(bundled: true), ['cameraHelperMissing']);
      expect(await fails(bundled: false), ['cameraGphoto2Missing']);
      expect(await fails(bundled: false, folder: p.join(saves.path, 'gone')), ['cameraStartFailed']);
    });

    test('cannot connect: one message for each cause', () async {
      const claim = 'Could not claim the USB device';
      for (final (bundled, code, line, messages) in [
        (true, 3, '*** Error: cannot connect: Unspecified error', ['cameraNoMediaFeature']),
        (true, 4, '*** Error: cannot connect: Could not find the requested device on the USB port', ['cameraNotFound']),
        (true, 4, '*** Error: cannot connect: $claim', ['cameraBusy']),
        (true, 1, '*** Error: cannot connect: Unspecified error', ['cameraExited']),
        (false, 1, "('$claim'): Could not claim interface 0.\n*** Error (-53: '$claim') ***", ['cameraBusy']),
      ]) {
        process = _FakeProcess();
        process.err.add(utf8.encode('$line\r\n'));
        process.exit(code);
        final camera = controller(bundled: bundled);
        final events = await collect(camera.startTether(camera: _camera, saveFolder: saves.path));
        expect([for (final e in events.whereType<CameraError>()) e.message], messages);
        expect(events.last, isA<CameraDisconnected>());
      }
    });

    test('helper: a disconnect waits for the camera to come back and does not end the session; each error has its own message', () async {
      final camera = controller(bundled: true);
      final events = <CameraEvent>[];
      final done = camera.startTether(camera: _camera, saveFolder: saves.path).listen(events.add).asFuture<void>();
      await until(() => started.isNotEmpty);
      process.out.add(utf8.encode('Connected to DC-S5\r\nCapturing\r\nDisconnected\r\n'));
      await pumpEventQueue();
      expect(camera.isActive, isTrue);
      process.out.add(utf8.encode('Connected to DC-S5\r\nSkipping P1.MOV\r\n'));
      process.err.add(
        utf8.encode(
          '*** Error: P1.JPG: cannot save: No space left on device\r\n'
          '*** Error: capture failed: Out of Focus\r\n'
          '*** Error: P2.JPG: Unspecified error\r\n'
          '*** Error: camera does not answer: Unspecified error\r\n',
        ),
      );
      await pumpEventQueue();
      process.exit(0);
      await done;
      expect(events.map((e) => e is CameraError ? e.message : '${e.runtimeType}'), [
        'CameraConnected',
        'CameraTakingShot',
        'CameraLost',
        'CameraConnected',
        'cameraCannotSave',
        'cameraCaptureFailed',
        'cameraReceiveFailed',
        'cameraNoResponse',
        'CameraDisconnected',
      ]);
    });

    test('the log has every line of the helper and only failures reach the user', () async {
      late final List<CameraEvent> events;
      final lines = await logLines(() async {
        final camera = controller(bundled: true);
        final session = collect(camera.startTether(camera: _camera, saveFolder: saves.path));
        await until(() => started.isNotEmpty);
        process.out.add(utf8.encode('Connected to Camera of Bob\nModel DC-S5, firmware 2.9, used as Panasonic DC-S5\n'));
        await pumpEventQueue();
        await camera.triggerCapture();
        process.err.add(
          utf8.encode(
            'camera: refused command 9404 (3000011 0 0): PTP General Error 2002\r\n'
            '*** Error: capture failed: Unspecified error\r\n',
          ),
        );
        await pumpEventQueue();
        File(p.join(inbox(saves), 'P1.RW2')).writeAsStringSync('photo');
        process.out.add(utf8.encode('Saving file as P1.RW2\n'));
        process.exit(1);
        events = await session;
      });
      expect(events.map((e) => e is CameraError ? e.message : '${e.runtimeType}'), [
        'CameraConnected',
        'cameraCaptureFailed',
        'cameraExited',
        'CameraShotSaved',
        'CameraDisconnected',
      ]);
      expect(lines, [
        '[Camera] connecting to usb:001,003 with lightkiln_camera',
        '[Camera] lightkiln_camera: connected',
        '[Camera] lightkiln_camera: Model DC-S5, firmware 2.9, used as Panasonic DC-S5',
        '[Camera] take a photo',
        '[Camera] lightkiln_camera: camera: refused command 9404 (3000011 0 0): PTP General Error 2002',
        '[Camera] lightkiln_camera: *** Error: capture failed: Unspecified error',
        '[Camera] lightkiln_camera: Saving file as P1.RW2',
        '[Camera] lightkiln_camera ended by itself with exit code 1',
        '[Camera] received "P1.RW2", 5 B',
      ]);
    });

    test('the log of gphoto2 leaves out the settings that the camera reports all the time', () async {
      final lines = await logLines(() async {
        final session = collect(controller(bundled: false).startTether(camera: _camera, saveFolder: saves.path));
        await until(() => started.isNotEmpty);
        process.out.add(utf8.encode('UNKNOWN PTP Property d20d changed\n' * 50));
        process.out.add(utf8.encode('UNKNOWN PTP Event c107\n'));
        process.exit(0);
        await session;
      });
      expect(lines, [
        '[Camera] connecting to Test Camera (usb:001,003) with gphoto2',
        '[Camera] gphoto2: UNKNOWN PTP Event c107',
        '[Camera] gphoto2 ended by itself with exit code 0',
      ]);
    });

    test('a search is logged when its result changes, with ids and the reason of a failure', () async {
      Future<List<String>> searching(Future<Process> Function(String command) reply, {int times = 1}) {
        answer = reply;
        return logLines(() async {
          for (var i = 0; i < times; i++) {
            await controller(bundled: true).detectCameras().then<void>((_) {}, onError: (_) {});
          }
        });
      }

      const line = 'Camera of Bob                  usb:04da,2382\n';
      expect(await searching((_) async => _FakeProcess.ended(0, out: line), times: 3), [
        '[Camera] search: found usb:04da,2382',
      ]);
      expect(await searching((_) async => _FakeProcess.ended(0, err: 'not supported: 05ac:12a8\n'), times: 2), [
        '[Camera] search: no camera\nnot supported: 05ac:12a8',
      ]);
      expect(await searching((_) async => _FakeProcess.ended(3, err: '*** Error: no channel')), [
        '[Camera] search: lightkiln_camera failed with exit code 3: *** Error: no channel',
      ]);
      Never denied(String command) => throw ProcessException(command, const [], 'Access is denied', 5);
      expect(await searching((command) async => denied(command)), [
        '[Camera] search: cannot start lightkiln_camera: Access is denied (5)',
      ]);
    });

    test('shutter: a line to the helper, USR1 to gphoto2, nothing after a stop', () async {
      for (final bundled in [true, false]) {
        process = _FakeProcess();
        started.clear();
        final camera = controller(bundled: bundled);
        await camera.triggerCapture();
        final events = collect(camera.startTether(camera: _camera, saveFolder: saves.path));
        await until(() => started.isNotEmpty);
        await pumpEventQueue();
        await camera.triggerCapture();
        await pumpEventQueue();
        expect(process.typed, bundled ? 'capture\n' : '');
        expect(process.killed, bundled ? isEmpty : [ProcessSignal.sigusr1]);
        process.exit(0);
        await events;
        await camera.triggerCapture();
      }
    });

    test('stop: asks it to finish, kills it after four seconds, and does so only once when called twice', () async {
      for (final (bundled, asked) in [(true, const <ProcessSignal>[]), (false, const [ProcessSignal.sigint])]) {
        process = _FakeProcess()..obeys = true;
        started.clear();
        final camera = controller(bundled: bundled);
        final events = collect(camera.startTether(camera: _camera, saveFolder: saves.path));
        await until(() => started.isNotEmpty);
        await Future.wait([camera.stopTether(), camera.stopTether()]);
        expect(process.stdinClosed, bundled);
        expect(process.killed, asked);
        expect((await events).whereType<CameraError>(), isEmpty);
        expect(camera.isActive, isFalse);

        process = _FakeProcess();
        final stuck = collect(camera.startTether(camera: _camera, saveFolder: saves.path));
        await until(() => started.length == 2);
        await camera.stopTether();
        expect(process.killed, [...asked, ProcessSignal.sigkill]);
        expect((await stuck).last, isA<CameraDisconnected>());
      }
    });

    test('a stop before the process is up stops it as soon as it is', () async {
      final slow = Completer<Process>();
      launch = (_) => slow.future;
      process.obeys = true;
      final camera = controller(bundled: true);
      final events = collect(camera.startTether(camera: _camera, saveFolder: saves.path));
      await until(() => started.isNotEmpty);
      final stopped = camera.stopTether();
      slow.complete(process);
      await stopped;
      expect(process.stdinClosed, isTrue);
      expect(process.killed, isEmpty);
      expect((await events).last, isA<CameraDisconnected>());
    });

    test('last lines that arrive after the exit still give the reason, before the exit code', () async {
      final camera = controller(bundled: false);
      final events = collect(camera.startTether(camera: _camera, saveFolder: saves.path));
      await until(() => started.isNotEmpty);
      process.exit(1, drained: false);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      process.err.add(utf8.encode('*** Error: could not claim the USB device\n'));
      process.drain();
      expect((await events).whereType<CameraError>().map((e) => e.message), [
        '*** Error: could not claim the USB device',
        'cameraExited',
      ]);
    });

    test('pipes that never close: the session still ends, and later output is ignored', () async {
      final camera = controller(bundled: false);
      final events = collect(camera.startTether(camera: _camera, saveFolder: saves.path));
      await until(() => started.isNotEmpty);
      process.exit(0, drained: false);
      expect((await events).last, isA<CameraDisconnected>());
      process.out.add(utf8.encode('UNKNOWN PTP Event c107\n'));
      process.err.add(utf8.encode('*** Error: late\n'));
      await pumpEventQueue();
    });

    test('bytes that are not UTF-8 do not throw, and the rest is read as usual', () async {
      final camera = controller(bundled: false);
      final events = collect(camera.startTether(camera: _camera, saveFolder: saves.path));
      await until(() => started.isNotEmpty);
      process.out.add([0xb1, 0xa3, 0xb4, 0xe6, 10, ...utf8.encode('UNKNOWN PTP Event c107\n')]);
      process.err.add([0xff, 10]);
      await pumpEventQueue();
      process.exit(0);
      expect((await events).whereType<CameraTakingShot>(), hasLength(1));
    });
  });
}

/// Records the kill signals and what is written to stdin. [exit] ends the process. With [obeys] it
/// exits when asked to finish, otherwise only when killed. [drain]: all output has been read.
class _FakeProcess implements Process {
  _FakeProcess() {
    _typing.stream.transform(utf8.decoder).listen((text) => typed += text, onDone: () => _asked(stdinClosed = true));
  }

  /// A process that has written its output and exited.
  factory _FakeProcess.ended(int code, {String out = '', String err = ''}) => _FakeProcess()
    ..out.add(utf8.encode(out))
    ..err.add(utf8.encode(err))
    ..exit(code);

  final out = StreamController<List<int>>(), err = StreamController<List<int>>();
  final _typing = StreamController<List<int>>();
  final killed = <ProcessSignal>[];
  String typed = '';
  bool stdinClosed = false, obeys = false;
  final _exited = Completer<int>();

  void _asked(bool _) {
    if (obeys) exit(0);
  }

  void exit(int code, {bool drained = true}) {
    if (_exited.isCompleted) return;
    _exited.complete(code);
    if (drained) drain();
  }

  void drain() {
    out.close();
    err.close();
  }

  @override
  late final IOSink stdin = IOSink(_typing);
  @override
  Stream<List<int>> get stdout => out.stream;
  @override
  Stream<List<int>> get stderr => err.stream;
  @override
  Future<int> get exitCode => _exited.future;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killed.add(signal);
    if (signal == ProcessSignal.sigkill) {
      exit(-9);
    } else if (signal == ProcessSignal.sigint) {
      _asked(true);
    }
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
