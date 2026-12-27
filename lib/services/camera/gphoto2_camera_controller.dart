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

/// 桌面上联机：Linux、macOS 用装好的 `gphoto2`，Windows 用随应用带着的 `e4pix_camera.exe`（`native/camera`）。
/// 两个的参数和输出一样；怎么停、怎么按快门不同，后一个断开了会等相机回来。
///
/// 一次联机从头到尾是 [_tether] 一个 Future：建收件夹、起进程、等它退出、把剩下的照片搬走。在哪一步失败、怎么停的，
/// 最后都发 [CameraDisconnected]，界面才回到没连接的样子。
class Gphoto2CameraController implements CameraController {
  Gphoto2CameraController({
    bool? bundled,
    String? command,
    List<String>? fallbacks,
    StartProcess start = Process.start,
    Duration detectWait = const Duration(seconds: 8),
    DateTime Function()? now,
  }) : _bundled = bundled ?? Platform.isWindows,
       _start = start,
       _detectWait = detectWait,
       _now = now ?? (() => DateTime.now()) {
    _commands = [
      command ?? (_bundled ? p.join(p.dirname(Platform.resolvedExecutable), _helper) : 'gphoto2'),
      ...?fallbacks ?? (Platform.isMacOS ? _homebrew : null),
    ];
  }

  static const _helper = 'e4pix_camera.exe';

  /// 从访达打开的应用，PATH 里没有 Homebrew 的文件夹
  static const _homebrew = ['/opt/homebrew/bin/gphoto2', '/usr/local/bin/gphoto2'];

  /// 用的是 [_helper]
  final bool _bundled;
  final StartProcess _start;
  final Duration _detectWait;
  final DateTime Function() _now;

  /// 依次试；找到了就只剩那一个
  late List<String> _commands;

  Process? _process;
  Future<void>? _session;
  Future<void>? _stopping;

  @override
  bool get isActive => _session != null;

  static const _encoding = Utf8Codec(allowMalformed: true);

  static const _exitNoChannel = 3, _exitNoCamera = 4;

  static bool _isMissing(Object e) => e is ProcessException && e.errorCode == 2;

  Future<T> _withCommand<T>(Future<T> Function(String command) launch) async {
    for (var i = 0; ; i++) {
      try {
        final result = await launch(_commands[i]);
        _commands = [_commands[i]];
        return result;
      } on ProcessException catch (e) {
        if (!_isMissing(e) || i == _commands.length - 1) rethrow;
      }
    }
  }

  String _startError(Object e) => switch (e) {
    CameraException(:final message) => message,
    _ when _isMissing(e) => tr(_bundled ? 'cameraHelperMissing' : 'cameraGphoto2Missing'),
    _ => tr('cameraStartFailed', args: ['$e']),
  };

  /// 正在看接着哪些相机的进程。每看一次用一个新的控制器，所以放在一处
  static final _detecting = <Process>{};

  /// 结束还在看相机的进程，等它们退出。开始联机之前：两个进程同时碰相机，会说相机忙；
  /// 退出、装新版本之前：留下的会占着安装文件夹里的文件
  static Future<void> stopDetecting() async {
    final running = _detecting.toList();
    for (final process in running) {
      process.kill(ProcessSignal.sigkill);
    }
    await Future.wait([
      for (final process in running) process.exitCode,
    ]).timeout(const Duration(seconds: 2), onTimeout: () => const []);
  }

  // 探测相机
  @override
  Future<List<DetectedCamera>> detectCameras() async {
    final Process process;
    try {
      process = await _withCommand((command) => _start(command, ['--auto-detect']));
    } catch (e) {
      throw CameraException(_startError(e));
    }
    _detecting.add(process);
    final out = StringBuffer(), err = StringBuffer();
    final read = Future.wait([
      process.stdout.transform(_encoding.decoder).forEach(out.write),
      process.stderr.transform(_encoding.decoder).forEach(err.write),
    ]);
    final int exitCode;
    try {
      exitCode = await process.exitCode.timeout(_detectWait);
    } on TimeoutException {
      // 只是不等的话它还在：每看一次多一个
      process.kill(ProcessSignal.sigkill);
      read.ignore();
      throw CameraException(tr('cameraUsbTimeout'));
    } finally {
      _detecting.remove(process);
    }
    await read.timeout(const Duration(seconds: 1), onTimeout: () => const []);

    if (_bundled && exitCode == _exitNoChannel) throw CameraException(tr('cameraNoMediaFeature'));
    if (exitCode != 0) {
      throw CameraException(tr('cameraDetectFailed', args: ['$err'.trim()]));
    }
    return _parseAutoDetect('$out');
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
    try {
      final box = inbox = await TetherInbox.open(
        saveFolder,
        now: _now(),
        onSaved: (path) => emit(CameraShotSaved(p.basename(path))),
        onError: (e) => emit(CameraError('$e')),
      );
      await box.recoverOthers(now: _now());
      await stopDetecting();
      final process = _process = await _launch(camera, box.path);
      // 它退出之后再写的，出错不管
      process.stdin.done.ignore();
      // 还在启动的时候就说停了
      if (_stopping != null) unawaited(_end(process));
      if (!_bundled) emit(CameraConnected(camera.model));

      // 连不上的原因等退出了一起说
      var isBusy = false;
      final output = [
        _lines(process.stdout).forEach((line) {
          final event = _eventOf(line);
          if (event != null) emit(event);
          box.sweep();
        }),
        _lines(process.stderr).forEach((line) {
          if (line.contains('Could not claim')) {
            isBusy = true;
          } else if (!line.startsWith(_cannotConnect) && (line.contains('ERROR') || line.contains('*** Error'))) {
            emit(CameraError(_errorOf(line)));
          }
        }),
      ];
      timer = Timer.periodic(const Duration(milliseconds: 500), (_) => box.sweep());

      final exitCode = await process.exitCode;
      // 它退出时，最后几行（为什么退出）可能还没有读到。只等一会儿：有别的进程占着管子时等不到头
      await Future.wait(output).timeout(const Duration(seconds: 1), onTimeout: () => const []);
      if (exitCode != 0 && _stopping == null) {
        emit(
          CameraError(switch (exitCode) {
            _ when isBusy => tr('cameraBusy'),
            _exitNoChannel when _bundled => tr('cameraNoMediaFeature'),
            _exitNoCamera when _bundled => tr('cameraNotFound'),
            _ => tr('cameraExited', args: ['$exitCode']),
          }),
        );
      }
    } catch (e) {
      emit(CameraError(_startError(e)));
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

  static const _connected = 'Connected to ', _cannotConnect = '*** Error: cannot connect: ';

  CameraEvent? _eventOf(String line) {
    if (line.startsWith(_connected)) return CameraConnected(line.substring(_connected.length));
    if (line == 'Disconnected') return const CameraLost();
    if (line == 'Capturing' || line.contains('UNKNOWN PTP Event c107')) return const CameraTakingShot();
    return null;
  }

  static final _errorRe = RegExp(r'^\*\*\* Error: (.+?): (.+)$');

  String _errorOf(String line) {
    final match = _bundled ? _errorRe.firstMatch(line) : null;
    if (match == null) return line;
    final what = match[1]!, why = match[2]!;
    return switch (what) {
      'capture failed' => tr('cameraCaptureFailed', args: [why]),
      'camera does not answer' => tr('cameraNoResponse'),
      _ => tr(why.startsWith('cannot save') ? 'cameraCannotSave' : 'cameraReceiveFailed', args: [what]),
    };
  }

  Future<Process> _launch(DetectedCamera camera, String inbox) => _withCommand(
    (command) => _start(
      command,
      [
        '--port',
        camera.port,
        '--capture-tethered',
        // 不加的话，收一张就删掉相机里的一张。富士联机时照片只在相机的内存里，不删会占满
        if (!_bundled && !camera.model.startsWith('Fuji')) '--keep',
        // 当前目录就是收件夹，所以只写文件名：路径里要是有 `%`，在这里是格式符
        '--filename',
        '%f.%C',
      ],
      workingDirectory: inbox,
      environment: _bundled ? null : const {'LC_ALL': 'C'},
    ),
  );

  @override
  Future<void> triggerCapture() async {
    final process = _process;
    if (process == null || _stopping != null) return;
    if (_bundled) {
      process.stdin.writeln('capture');
    } else {
      process.kill(ProcessSignal.sigusr1);
    }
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

  /// 先请它自己收尾（手上那张只在相机内存里的要收完，再合上和相机的会话），不听再强行结束
  Future<void> _end(Process process) async {
    if (_bundled) {
      process.stdin.close().ignore();
    } else {
      process.kill(ProcessSignal.sigint);
    }
    try {
      await process.exitCode.timeout(const Duration(seconds: 4));
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
    }
  }
}
