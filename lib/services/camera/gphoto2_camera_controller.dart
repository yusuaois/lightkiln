import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../debug/error_log.dart';
import '../debug/file_facts.dart';
import '../tether/tether_inbox.dart';
import 'camera_controller.dart';

typedef StartProcess =
    Future<Process> Function(
      String executable,
      List<String> arguments, {
      String? workingDirectory,
      Map<String, String>? environment,
    });

/// Tethering on desktop: the installed `gphoto2` on Linux and macOS, the bundled `lightkiln_camera.exe`
/// (`native/camera`) on Windows.
///
/// Both have the same arguments and output. They differ in how they stop and release the shutter,
/// and the bundled one waits for a lost camera to return. One session is one Future, [_tether]:
/// make the inbox, start the process, wait for its exit, move the remaining photos. However it
/// ends, it emits [CameraDisconnected], on which the UI goes back to the disconnected state.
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

  static const _helper = 'lightkiln_camera.exe';

  /// An app opened from Finder does not have the Homebrew folders in its PATH.
  static const _homebrew = ['/opt/homebrew/bin/gphoto2', '/usr/local/bin/gphoto2'];

  /// Whether [_helper] is used.
  final bool _bundled;
  final StartProcess _start;
  final Duration _detectWait;
  final DateTime Function() _now;

  /// Commands to try in turn. Once one works, only that one is left.
  late List<String> _commands;

  Process? _process;
  Future<void>? _session;
  Future<void>? _stopping;

  @override
  bool get isActive => _session != null;

  static const _encoding = Utf8Codec(allowMalformed: true);

  static const _exitNoChannel = 3, _exitNoCamera = 4;

  static bool _isMissing(Object e) => e is ProcessException && e.errorCode == 2;

  /// Name of the program in the log.
  String get _tool => _bundled ? 'lightkiln_camera' : 'gphoto2';

  /// [camera] in the log. Windows shows the name that the user gave it, so only the port, which has the ids.
  String _nameInLog(DetectedCamera camera) => _bundled ? camera.port : '$camera';

  void _logLine(String line) {
    // Changed settings, which some cameras report many times a second.
    if (line.startsWith('UNKNOWN PTP Property')) return;
    debugPrint('[Camera] $_tool: ${_bundled && line.startsWith(_connected) ? 'connected' : line}');
  }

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

  /// Running processes that look for cameras. Static because every look uses a new controller.
  static final _detecting = <Process>{};

  /// Ends the processes that are looking for cameras and waits until they exit.
  ///
  /// Needed before tethering, because the camera reports that it is busy when two processes use it,
  /// and before quitting or installing an update, because they keep files in the installation
  /// folder open.
  static Future<void> stopDetecting() async {
    final running = _detecting.toList();
    for (final process in running) {
      process.kill(ProcessSignal.sigkill);
    }
    await Future.wait([
      for (final process in running) process.exitCode,
    ]).timeout(const Duration(seconds: 2), onTimeout: () => const []);
  }

  @override
  Future<List<DetectedCamera>> detectCameras() async {
    final Process process;
    try {
      process = await _withCommand((command) => _start(command, ['--auto-detect']));
    } catch (e, stack) {
      logCameraSearch('cannot start $_tool: ${_describeStart(e, stack)}');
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
      // Without this it would keep running, and every look would add another.
      process.kill(ProcessSignal.sigkill);
      read.ignore();
      logCameraSearch('$_tool failed to answer within ${_detectWait.inSeconds} s: ${'$err'.trim()}');
      throw CameraException(tr('cameraUsbTimeout'));
    } finally {
      _detecting.remove(process);
    }
    await read.timeout(const Duration(seconds: 1), onTimeout: () => const []);

    final details = '$err'.trim();
    if (exitCode != 0) logCameraSearch('$_tool failed with exit code $exitCode: $details');
    if (_bundled && exitCode == _exitNoChannel) throw CameraException(tr('cameraNoMediaFeature'));
    if (exitCode != 0) {
      throw CameraException(tr('cameraDetectFailed', args: [details]));
    }
    final found = _parseAutoDetect('$out');
    logCameraSearch([
      found.isEmpty ? 'no camera' : 'found ${found.map(_nameInLog).join(', ')}',
      if (details.isNotEmpty) details,
    ].join('\n'));
    return found;
  }

  /// Without the path of the program.
  static String _describeStart(Object e, StackTrace stack) =>
      e is ProcessException ? '${e.message} (${e.errorCode})' : describeError(e, stack);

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

  @override
  Stream<CameraEvent> startTether({
    required DetectedCamera camera,
    required String saveFolder,
  }) {
    if (isActive) {
      throw CameraException(tr('cameraActiveSession'));
    }
    final events = StreamController<CameraEvent>.broadcast();
    // A line or two may still arrive after the end.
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
    debugPrint('[Camera] connecting to ${_nameInLog(camera)} with $_tool');
    TetherInbox? inbox;
    Timer? timer;
    try {
      final box = inbox = await TetherInbox.open(
        saveFolder,
        now: _now(),
        onSaved: (path) {
          debugPrint('[Camera] received ${logName(path)}, ${fileSize(path)}');
          emit(CameraShotSaved(p.basename(path)));
        },
        onError: (e) {
          debugPrint('[Camera] cannot move a photo to the folder: ${e.message}, ${e.osError}');
          emit(CameraError('$e'));
        },
      );
      await box.recoverOthers(now: _now());
      await stopDetecting();
      final process = _process = await _launch(camera, box.path);
      // Ignore errors of writes after its exit.
      process.stdin.done.ignore();
      // Stopped while it was still starting.
      if (_stopping != null) unawaited(_end(process));
      if (!_bundled) emit(CameraConnected(camera.model));

      // The reason of a failed connection is reported when the process exits.
      var isBusy = false;
      final output = [
        _lines(process.stdout).forEach((line) {
          _logLine(line);
          final event = _eventOf(line);
          if (event != null) emit(event);
          box.sweep();
        }),
        _lines(process.stderr).forEach((line) {
          _logLine(line);
          // Other lines of the bundled program are details for the log.
          final isError = line.contains('*** Error') || !_bundled && line.contains('ERROR');
          if (line.contains('Could not claim')) {
            isBusy = true;
          } else if (!line.startsWith(_cannotConnect) && isError) {
            emit(CameraError(_errorOf(line)));
          }
        }),
      ];
      timer = Timer.periodic(const Duration(milliseconds: 500), (_) => box.sweep());

      final exitCode = await process.exitCode;
      final byItself = _stopping == null;
      // The last lines, which tell why it exited, may not be read yet. Wait only briefly: when
      // another process holds the pipe, the end never comes.
      await Future.wait(output).timeout(const Duration(seconds: 1), onTimeout: () => const []);
      debugPrint('[Camera] $_tool ended${byItself ? ' by itself' : ''} with exit code $exitCode');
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
    } catch (e, stack) {
      debugPrint('[Camera] cannot start $_tool: ${_describeStart(e, stack)}');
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
        // Without it each photo is deleted from the camera after the transfer. Fuji cameras keep
        // tethered photos only in memory, which would fill up.
        if (!_bundled && !camera.model.startsWith('Fuji')) '--keep',
        // Only a file name, since the working folder is the inbox: a `%` in a path would be read as
        // a format.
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
    debugPrint('[Camera] take a photo');
    if (_bundled) {
      process.stdin.writeln('capture');
    } else {
      process.kill(ProcessSignal.sigusr1);
    }
  }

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

  /// Asks the process to shut down, which finishes a photo that exists only in camera memory and
  /// closes the session with the camera. Kills it when it does not exit in time.
  Future<void> _end(Process process) async {
    if (_bundled) {
      process.stdin.close().ignore();
    } else {
      process.kill(ProcessSignal.sigint);
    }
    try {
      await process.exitCode.timeout(const Duration(seconds: 4));
    } on TimeoutException {
      debugPrint('[Camera] $_tool failed to end within 4 s and is killed');
      process.kill(ProcessSignal.sigkill);
    }
  }
}
