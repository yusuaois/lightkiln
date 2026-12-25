import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:easy_localization/easy_localization.dart';
import 'package:path/path.dart' as p;

import '../tether/tether_inbox.dart';
import 'camera_controller.dart';

typedef StartProcess =
    Future<Process> Function(
      String executable,
      List<String> arguments, {
      String? workingDirectory,
      Map<String, String>? environment,
    });
typedef RunProcess =
    Future<ProcessResult> Function(
      String executable,
      List<String> arguments, {
      Map<String, String>? environment,
      Encoding? stdoutEncoding,
      Encoding? stderrEncoding,
    });

/// 用 `gphoto2` 命令联机（Windows 上在 WSL 里跑）。
///
/// 一次联机从头到尾是 [_tether] 一个 Future：建收件夹、起进程、等它退出、把剩下的照片搬走。在哪一步失败、怎么停的，
/// 最后都发 [CameraDisconnected]，界面才回到没连接的样子。
class Gphoto2CameraController implements CameraController {
  Gphoto2CameraController({
    this.command = 'gphoto2',
    bool? viaWsl,
    StartProcess start = Process.start,
    RunProcess run = Process.run,
    DateTime Function()? now,
  }) : _viaWsl = viaWsl ?? Platform.isWindows,
       _start = start,
       _run = run,
       _now = now ?? (() => DateTime.now());

  final String command;
  final bool _viaWsl;
  final StartProcess _start;
  final RunProcess _run;
  final DateTime Function() _now;

  Process? _process;

  /// WSL 里的进程号，[_launcher] 印出来的那一行到了才有
  var _wslPid = Completer<int>();
  Future<void>? _session;
  Future<void>? _stopping;

  @override
  bool get isActive => _session != null;

  static const _encoding = Utf8Codec(allowMalformed: true);

  /// 不设的话，`wsl` 自己的报错是 UTF-16
  static const _wslEnvironment = {'WSL_UTF8': '1'};

  /// 在 WSL 里进到 `$1`、印出进程号，再换成后面的命令。
  /// 里面不用引号（`IFS` 清空、`set -f`，变量就不会再被拆开）：少一层要转义的
  static const _launcher =
      'set -f; IFS=; cd \$1 || exit $_exitUnreachable; shift; echo $_pidMark\$\$; exec env LC_ALL=C \$@';
  static const _pidMark = 'e4pix-pid:';
  static const _exitUnreachable = 97;

  /// `--exec`：不经过 WSL 里的 shell，不然参数里的 `(`、`&`、`$` 会被它再解析一遍
  Future<ProcessResult> _runWsl(List<String> command) => _run(
    'wsl',
    ['--exec', ...command],
    environment: _wslEnvironment,
    stdoutEncoding: _encoding,
    stderrEncoding: _encoding,
  ).timeout(const Duration(seconds: 8));

  // 探测相机
  @override
  Future<List<DetectedCamera>> detectCameras() async {
    final ProcessResult res;
    try {
      res = _viaWsl
          ? await _runWsl([command, '--auto-detect'])
          : await _run(
              command,
              ['--auto-detect'],
              stdoutEncoding: _encoding,
              stderrEncoding: _encoding,
            ).timeout(const Duration(seconds: 8));
    } on TimeoutException {
      throw CameraException(tr('cameraGphoto2Timeout'));
    } catch (e) {
      throw CameraException(tr('cameraGphoto2StartFailed', args: [e.toString()]));
    }

    if (res.exitCode != 0) {
      throw CameraException(tr('cameraGphoto2Error', args: ['${res.stderr}']));
    }
    return _parseAutoDetect(res.stdout as String);
  }

  static final _cameraLineRe = RegExp(r'^(.+?)\s{2,}(usb:\S+|ptpip:\S+)\s*$');

  List<DetectedCamera> _parseAutoDetect(String out) {
    final cameras = <DetectedCamera>[];
    for (final raw in out.split('\n')) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('Model') || line.startsWith('---')) continue;
      final m = _cameraLineRe.firstMatch(line);
      if (m != null) {
        cameras.add(
          DetectedCamera(model: m.group(1)!.trim(), port: m.group(2)!.trim()),
        );
      }
    }
    return cameras;
  }

  // 启动 tether
  @override
  Stream<CameraEvent> startTether({
    required DetectedCamera camera,
    required String saveFolder,
  }) {
    if (isActive) {
      throw CameraException(tr('cameraActiveSession'));
    }
    final events = StreamController<CameraEvent>.broadcast();
    // 都结束了之后还可能读到一两行
    void emit(CameraEvent event) {
      if (!events.isClosed) events.add(event);
    }

    _session = _tether(camera, saveFolder, emit).whenComplete(() {
      _session = null;
      _stopping = null;
      emit(const CameraDisconnected());
      events.close();
    });
    return events.stream;
  }

  Future<void> _tether(DetectedCamera camera, String saveFolder, void Function(CameraEvent) emit) async {
    TetherInbox? inbox;
    Timer? timer;
    final pid = _wslPid = Completer<int>();
    try {
      final box = inbox = await TetherInbox.open(
        saveFolder,
        now: _now(),
        onSaved: (path) => emit(CameraShotSaved(p.basename(path))),
        onError: (e) => emit(CameraError('$e')),
      );
      await box.recoverOthers(now: _now());
      final process = _process = await _launch(camera, box.path, saveFolder);
      // 还在启动的时候就说停了
      if (_stopping != null) unawaited(_end(process));
      emit(CameraConnected(camera.model));

      final output = [
        _lines(process.stdout).forEach((line) {
          if (line.startsWith(_pidMark) && !pid.isCompleted) pid.complete(int.parse(line.substring(_pidMark.length)));
          if (line.contains('UNKNOWN PTP Event c107')) emit(const CameraTakingShot());
          box.sweep();
        }),
        _lines(process.stderr).forEach((line) {
          if (line.contains('ERROR') || line.contains('*** Error')) emit(CameraError(line));
        }),
      ];
      timer = Timer.periodic(const Duration(milliseconds: 500), (_) => box.sweep());

      final exitCode = await process.exitCode;
      // 它退出时，最后几行（为什么退出）可能还没有读到。只等一会儿：有别的进程占着管子时等不到头
      await Future.wait(output).timeout(const Duration(seconds: 1), onTimeout: () => const []);
      if (_viaWsl && exitCode == _exitUnreachable) {
        emit(CameraError(tr('cameraFolderUnreachable', args: [saveFolder])));
      } else if (exitCode != 0 && _stopping == null) {
        emit(CameraError(tr('cameraGphoto2Exit', args: ['$exitCode'])));
      }
    } catch (e) {
      emit(CameraError(e is CameraException ? e.message : tr('cameraStartFailed', args: ['$e'])));
    } finally {
      timer?.cancel();
      _process = null;
      await inbox?.close();
    }
  }

  static Stream<String> _lines(Stream<List<int>> bytes) => bytes
      .transform(_encoding.decoder)
      .transform(const LineSplitter())
      .map((line) => line.trim())
      .where((line) => line.isNotEmpty);

  Future<Process> _launch(DetectedCamera camera, String inbox, String saveFolder) async {
    // 当前目录就是收件夹，所以只写文件名：路径里要是有 `%`，在这里是格式符
    final arguments = ['--port', camera.port, '--capture-tethered', '--filename', '%f.%C'];
    if (!_viaWsl) {
      return _start(command, arguments, workingDirectory: inbox, environment: const {'LC_ALL': 'C'});
    }
    final converted = await _runWsl(['wslpath', '-a', '-u', inbox.replaceAll(r'\', '/')]);
    final path = (converted.stdout as String).trim();
    if (converted.exitCode != 0 || path.isEmpty) {
      throw CameraException(tr('cameraFolderUnreachable', args: [saveFolder]));
    }
    return _start(
      'wsl',
      ['--exec', 'sh', '-c', _launcher, 'sh', path, command, ...arguments],
      environment: _wslEnvironment,
    );
  }

  // 停止
  @override
  Future<void> stopTether() async {
    final session = _session;
    if (session == null) return;
    await (_stopping ??= () async {
      final process = _process;
      if (process != null) await _end(process);
      await session;
    }());
  }

  /// 先请它自己收尾（合上和相机的会话），不听再强行结束
  Future<void> _end(Process process) async {
    Future<bool> exitedWithin(int seconds) =>
        process.exitCode.then((_) => true).timeout(Duration(seconds: seconds), onTimeout: () => false);
    if (!_viaWsl) {
      process.kill(ProcessSignal.sigint);
      if (!await exitedWithin(2)) process.kill(ProcessSignal.sigkill);
      return;
    }
    // 结束 `wsl` 不等于结束 WSL 里的 `gphoto2`，它还占着相机：按进程号来。刚启动的等它印出来
    final pid = await Future.any<int?>([
      _wslPid.future,
      process.exitCode.then((_) => null),
    ]).timeout(const Duration(seconds: 2), onTimeout: () => null);
    if (pid != null) {
      for (final (signal, wait) in const [('INT', 3), ('KILL', 1)]) {
        try {
          await _runWsl(['sh', '-c', 'kill -$signal \$1', 'sh', '$pid']);
        } catch (_) {
          // WSL 叫不动，下面直接结束 `wsl`
        }
        if (await exitedWithin(wait)) return;
      }
    }
    process.kill();
  }
}
