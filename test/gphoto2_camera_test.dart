// 用 gphoto2 命令联机：命令怎么拼、怎么停，照片怎么落到保存的文件夹里，每一条失败的路都回到没连接的样子。
// Linux、macOS 上真的起一个假的 gphoto2（一段 sh）；Windows 的那一套用假的进程看命令，用假的 wsl 在这里真的跑一遍。
// 装了 WSL 的 Windows 上可以用真的 wsl 跑（里面不用装 gphoto2）：
//   fvm flutter test test/gphoto2_camera_test.dart --dart-define=WSL=true
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:e4pix/services/camera/camera_controller.dart';
import 'package:e4pix/services/camera/gphoto2_camera_controller.dart';

import 'helpers/temp_dir.dart';

const _camera = DetectedCamera(model: 'Test Camera', port: 'usb:001,003');

const _realWsl = bool.fromEnvironment('WSL');

/// 假的 gphoto2：照旁边的 settings 拍几张（像真的那样先写 tmpfile 再改名），然后等着，收到 INT 干净地退出。
/// 参数、当前目录、LC_ALL 记进旁边的 log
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

/// 假的 wsl：`--exec` 后面的直接跑；wslpath 原样回（这里的路径本来就是对的）
const _fakeWsl = r'''#!/bin/sh
[ "$1" = --exec ] || { echo "no --exec" >&2; exit 9; }
shift
if [ "$1" = wslpath ]; then
  printf '%s\n' "$4"
  exit 0
fi
exec "$@"
''';

void main() {
  late Directory root;
  late Directory saves;
  late File log;

  setUp(() {
    root = Directory.systemTemp.createTempSync('e4pix_gphoto2_');
    saves = Directory(p.join(root.path, 'saves'))..createSync();
    log = File(p.join(root.path, 'log'));
    addTearDown(() => deleteTempDir(root));
  });

  List<String> names([Directory? dir]) => [for (final e in (dir ?? saves).listSync()) p.basename(e.path)]..sort();

  /// 收完一次联机的全部事件：stream 关了才算完
  Future<List<CameraEvent>> collect(Stream<CameraEvent> events) => events.toList();

  Future<void> until(bool Function() done) async {
    final sw = Stopwatch()..start();
    while (!done()) {
      if (sw.elapsed > const Duration(seconds: 10)) fail('等不到');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  group('真的起进程', () {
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

    Gphoto2CameraController native() => Gphoto2CameraController(command: gphoto2, viaWsl: false);

    /// 照 Windows 的办法拼命令，经过假的 wsl 在这里真的跑
    Gphoto2CameraController viaWsl({List<List<String>>? commands}) {
      final wsl = script('wsl', _fakeWsl);
      return Gphoto2CameraController(
        command: gphoto2,
        viaWsl: true,
        start: (exe, args, {workingDirectory, environment}) {
          commands?.add([exe, ...args]);
          return Process.start(wsl, args, environment: environment);
        },
        run: (exe, args, {environment, stdoutEncoding, stderrEncoding}) {
          commands?.add([exe, ...args]);
          return Process.run(
            wsl,
            args,
            environment: environment,
            stdoutEncoding: stdoutEncoding,
            stderrEncoding: stderrEncoding,
          );
        },
      );
    }

    /// 真的 wsl
    Gphoto2CameraController realWsl() {
      final path = Process.runSync(
        'wsl',
        ['--exec', 'wslpath', '-a', '-u', gphoto2.replaceAll(r'\', '/')],
        stdoutEncoding: utf8,
      );
      return Gphoto2CameraController(command: (path.stdout as String).trim(), viaWsl: true);
    }

    final here = Platform.isWindows ? '假的命令是一段 sh' : false;

    test('照片落在保存的文件夹里，已有的不变；停下时干净地退出，收件夹没了', () async {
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
        '--filename',
        '%f.%C',
        'interrupted',
      ]);
    }, skip: here);

    test('自己退出（拔线、没电）：说明原因，回到没连接，传完的都在', () async {
      settings(shots: 'IMG_1 IMG_2', fails: true);
      final controller = native();
      final events = await collect(controller.startTether(camera: _camera, saveFolder: saves.path));
      expect(names(), ['IMG_1.JPG', 'IMG_2.JPG']);
      expect(events.whereType<CameraError>().map((e) => e.message), [
        '*** Error: camera went away',
        'cameraGphoto2Exit',
      ]);
      expect(events.last, isA<CameraDisconnected>());
      expect(controller.isActive, isFalse);

      // 再连一次照常
      settings(shots: 'IMG_3');
      final again = controller.startTether(camera: _camera, saveFolder: saves.path);
      final rest = <CameraEvent>[];
      again.listen(rest.add);
      await until(() => rest.whereType<CameraShotSaved>().isNotEmpty);
      await controller.stopTether();
      expect(names(), ['IMG_1.JPG', 'IMG_2.JPG', 'IMG_3.JPG']);
    }, skip: here);

    test('刚开始就停、停两次：照样干净地停下', () async {
      final controller = native();
      final events = collect(controller.startTether(camera: _camera, saveFolder: saves.path));
      await Future.wait([controller.stopTether(), controller.stopTether()]);
      expect(controller.isActive, isFalse);
      expect((await events).last, isA<CameraDisconnected>());
      expect(names().where((n) => n.startsWith('e4pix-in')), isEmpty);
      await controller.stopTether();
    }, skip: here);

    test('正在联机时再开一次：抛错，不影响正在联机的', () async {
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

    for (final name in ['with space', '带中文（括号）', r"a(b)&c;d$HOME'e", '100%f [x] ^']) {
      test('经过 WSL：文件夹叫「$name」时收得到，停得下来', () async {
        final folder = Directory(p.join(root.path, name))..createSync();
        final commands = <List<String>>[];
        final controller = _realWsl ? realWsl() : viaWsl(commands: commands);
        final events = <CameraEvent>[];
        final done = controller.startTether(camera: _camera, saveFolder: folder.path).listen(events.add).asFuture<void>();
        await until(() => events.any((e) => e is CameraShotSaved || e is CameraError));
        expect(events.whereType<CameraError>().map((e) => e.message), isEmpty);
        await until(() => events.whereType<CameraShotSaved>().length == 2);
        await controller.stopTether();
        await done;
        expect(names(folder), ['IMG_1.JPG', 'IMG_2.JPG']);
        expect(log.readAsLinesSync().last, 'interrupted', reason: '请它自己收尾，不是强行结束的');
        expect(commands.map((c) => c.take(2)), everyElement(['wsl', '--exec']));
      }, skip: _realWsl ? false : here);
    }
  });

  group('假的进程', () {
    late _FakeProcess process;
    late List<List<String>> started, ran;
    late List<Map<String, String>?> environments;
    late Future<ProcessResult> Function(List<String> command) answer;
    late Future<Process> Function() launch;

    Future<ProcessResult> converts(List<String> command) async => ProcessResult(1, 0, '/mnt/d/照片 (1)\n', '');

    setUp(() {
      process = _FakeProcess();
      started = [];
      ran = [];
      environments = [];
      launch = () async => process;
      answer = converts;
    });

    Gphoto2CameraController controller({required bool viaWsl}) => Gphoto2CameraController(
      viaWsl: viaWsl,
      now: () => DateTime(2026, 3, 4, 5, 6, 7),
      start: (exe, args, {workingDirectory, environment}) {
        started.add([exe, ...args, 'in: $workingDirectory']);
        environments.add(environment);
        return launch();
      },
      run: (exe, args, {environment, stdoutEncoding, stderrEncoding}) {
        ran.add([exe, ...args]);
        environments.add(environment);
        return answer(args);
      },
    );

    String inbox(Directory folder) => p.join(folder.path, 'e4pix-in-20260304-050607');

    test('Linux、macOS 的命令：当前目录是收件夹，文件名不带路径', () async {
      final folder = Directory(p.join(saves.path, '100% (照片)'))..createSync();
      final camera = controller(viaWsl: false);
      final events = collect(camera.startTether(camera: _camera, saveFolder: folder.path));
      await until(() => started.isNotEmpty);
      expect(started.single, [
        'gphoto2',
        '--port',
        'usb:001,003',
        '--capture-tethered',
        '--filename',
        '%f.%C',
        'in: ${inbox(folder)}',
      ]);
      expect(environments.single, {'LC_ALL': 'C'});
      process.exit(0);
      await events;
      expect(ran, isEmpty);
    });

    test('Windows 的命令：不经过 WSL 里的 shell，路径由 wslpath 换算', () async {
      final folder = Directory(p.join(saves.path, '100% (照片)'))..createSync();
      final camera = controller(viaWsl: true);
      final events = collect(camera.startTether(camera: _camera, saveFolder: folder.path));
      await until(() => started.isNotEmpty);
      expect(ran.single, ['wsl', '--exec', 'wslpath', '-a', '-u', inbox(folder).replaceAll(r'\', '/')]);
      final command = started.single;
      expect(command.take(4), ['wsl', '--exec', 'sh', '-c']);
      expect(command[4], isNot(contains('"')), reason: '引号经过 wsl 可能会变');
      expect(command.sublist(5), [
        'sh',
        '/mnt/d/照片 (1)',
        'gphoto2',
        '--port',
        'usb:001,003',
        '--capture-tethered',
        '--filename',
        '%f.%C',
        'in: null',
      ]);
      expect(environments, everyElement({'WSL_UTF8': '1'}));
      process.exit(0);
      await events;
    });

    test('探测：Windows 上同样不经过 WSL 里的 shell', () async {
      answer = (_) async => ProcessResult(
        1,
        0,
        'Model                          Port\n'
            '----------------------------------------------------------\n'
            'Nikon Z 6                      usb:001,004\n',
        '',
      );
      for (final viaWsl in [true, false]) {
        ran.clear();
        final found = await controller(viaWsl: viaWsl).detectCameras();
        expect(found.map((c) => '$c'), ['Nikon Z 6 (usb:001,004)']);
        expect(ran.single, [if (viaWsl) ...['wsl', '--exec'], 'gphoto2', '--auto-detect']);
      }
    });

    /// 开始一次注定不成的联机，回说明
    Future<List<String>> fails({required bool viaWsl, String? folder}) async {
      final camera = controller(viaWsl: viaWsl);
      final events = await collect(camera.startTether(camera: _camera, saveFolder: folder ?? saves.path));
      expect(events.last, isA<CameraDisconnected>(), reason: '回到没连接的样子');
      expect(camera.isActive, isFalse);
      if (folder == null) expect(names(), isEmpty, reason: '收件夹删了');
      return [for (final e in events.whereType<CameraError>()) e.message];
    }

    test('WSL 到不了的文件夹：换算不出，或者进不去', () async {
      answer = (_) async => ProcessResult(1, 1, '', 'wslpath: Invalid argument');
      expect(await fails(viaWsl: true), ['cameraFolderUnreachable']);
      expect(started, isEmpty);

      answer = (_) async => ProcessResult(1, 0, '/mnt/z\n', '');
      process.exit(97);
      expect(await fails(viaWsl: true), ['cameraFolderUnreachable']);
      expect(started, hasLength(1));
    });

    test('起不来：没有装、文件夹不存在', () async {
      launch = () async => throw const ProcessException('gphoto2', [], 'No such file or directory', 2);
      expect(await fails(viaWsl: false), ['cameraStartFailed']);
      expect(await fails(viaWsl: true), ['cameraStartFailed']);
      expect(await fails(viaWsl: false, folder: p.join(saves.path, 'gone')), ['cameraStartFailed']);
    });

    test('停：按印出来的进程号请 WSL 里的退出；不听就强行结束，最后才结束 wsl', () async {
      final camera = controller(viaWsl: true);
      final events = collect(camera.startTether(camera: _camera, saveFolder: saves.path));
      await until(() => started.isNotEmpty);
      process.out.add(utf8.encode('e4pix-pid:4321\nWaiting for events\n'));
      await pumpEventQueue();
      ran.clear();
      answer = (command) async {
        if ('$command'.contains('INT')) process.exit(0);
        return ProcessResult(1, 0, '', '');
      };
      await camera.stopTether();
      expect(ran, [
        ['wsl', '--exec', 'sh', '-c', r'kill -INT $1', 'sh', '4321'],
      ]);
      expect(process.killed, isEmpty);
      expect((await events).whereType<CameraError>(), isEmpty);

      // 不听的那一种
      process = _FakeProcess();
      answer = converts;
      final stuck = collect(camera.startTether(camera: _camera, saveFolder: saves.path));
      await until(() => started.length == 2);
      process.out.add(utf8.encode('e4pix-pid:5\n'));
      await pumpEventQueue();
      ran.clear();
      answer = (_) async => throw const ProcessException('wsl', []);
      await camera.stopTether();
      expect([for (final c in ran) c[4]], [r'kill -INT $1', r'kill -KILL $1']);
      expect(process.killed, [ProcessSignal.sigterm]);
      expect((await stuck).last, isA<CameraDisconnected>());
    });

    /// 请它退出就退出；别的照常换算
    Future<ProcessResult> obeys(List<String> command) {
      if ('$command'.contains('INT')) process.exit(0);
      return converts(command);
    }

    test('进程号还没有印出来就停：等它印出来再请它退出；一直没有的，结束 wsl', () async {
      answer = obeys;
      final camera = controller(viaWsl: true);
      final events = collect(camera.startTether(camera: _camera, saveFolder: saves.path));
      await until(() => started.isNotEmpty);
      ran.clear();
      final stopped = camera.stopTether();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(ran, isEmpty);
      process.out.add(utf8.encode('e4pix-pid:77\n'));
      await stopped;
      expect(ran.single.last, '77');
      expect(process.killed, isEmpty);
      await events;

      process = _FakeProcess();
      final silent = collect(camera.startTether(camera: _camera, saveFolder: saves.path));
      await until(() => started.length == 2);
      ran.clear();
      await camera.stopTether();
      expect(ran, isEmpty);
      expect(process.killed, [ProcessSignal.sigterm]);
      await silent;
    });

    test('还在换算路径的时候就停：起来之后马上停', () async {
      final path = Completer<ProcessResult>();
      answer = (_) => path.future;
      final camera = controller(viaWsl: true);
      final events = collect(camera.startTether(camera: _camera, saveFolder: saves.path));
      await until(() => ran.isNotEmpty);
      final stopped = camera.stopTether();
      answer = obeys;
      process.out.add(utf8.encode('e4pix-pid:8\n'));
      path.complete(ProcessResult(1, 0, '/mnt/d\n', ''));
      await stopped;
      expect(ran.last.last, '8');
      expect(process.killed, isEmpty);
      expect((await events).last, isA<CameraDisconnected>());
    });

    test('退出之后才读到最后几行：为什么退出也说了，排在退出码前面', () async {
      final camera = controller(viaWsl: false);
      final events = collect(camera.startTether(camera: _camera, saveFolder: saves.path));
      await until(() => started.isNotEmpty);
      process.exit(1, drained: false);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      process.err.add(utf8.encode('*** Error: could not claim the USB device\n'));
      process.drain();
      expect((await events).whereType<CameraError>().map((e) => e.message), [
        '*** Error: could not claim the USB device',
        'cameraGphoto2Exit',
      ]);
    });

    test('管子一直不关：照样结束，之后再来的不理', () async {
      final camera = controller(viaWsl: false);
      final events = collect(camera.startTether(camera: _camera, saveFolder: saves.path));
      await until(() => started.isNotEmpty);
      process.exit(0, drained: false);
      expect((await events).last, isA<CameraDisconnected>());
      process.out.add(utf8.encode('UNKNOWN PTP Event c107\n'));
      process.err.add(utf8.encode('*** Error: late\n'));
      await pumpEventQueue();
    });

    test('输出里有不是 UTF-8 的字节：不抛错，后面的照常读', () async {
      final camera = controller(viaWsl: false);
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

/// 只记下叫了哪些 kill；[exit] 或者 kill 之后退出。[drain]：输出都读完了
class _FakeProcess implements Process {
  final out = StreamController<List<int>>(), err = StreamController<List<int>>();
  final killed = <ProcessSignal>[];
  final _exited = Completer<int>();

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
  Stream<List<int>> get stdout => out.stream;
  @override
  Stream<List<int>> get stderr => err.stream;
  @override
  Future<int> get exitCode => _exited.future;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killed.add(signal);
    exit(-15);
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
