import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../persistence/atomic_file.dart';

class LogEntry {
  final DateTime time;
  final String message;
  final String? tag;
  final String level; // 'error' | 'warning' | 'info'

  LogEntry(this.time, this.message, {this.tag, this.level = 'info'});

  String toLine() {
    final y = time.year.toString().padLeft(4, '0');
    final mo = time.month.toString().padLeft(2, '0');
    final d = time.day.toString().padLeft(2, '0');
    final h = time.hour.toString().padLeft(2, '0');
    final m = time.minute.toString().padLeft(2, '0');
    final s = time.second.toString().padLeft(2, '0');
    return '[$y-$mo-$d $h:$m:$s] $message';
  }
}

class DebugLogService {
  static final instance = DebugLogService();

  /// 应用里只用 [instance]；测试各建各的
  @visibleForTesting
  DebugLogService();

  static const maxEntries = 2000;

  /// 启动时只读日志文件末尾这么多；文件超过 [_shrinkAbove] 就只留下这么多
  static const _tailBytes = 1 << 20;
  static const _shrinkAbove = 4 << 20;

  /// [YYYY-MM-DD HH:MM:SS] message
  static final _linePatternNew = RegExp(
    r'^\[(\d{4})-(\d{2})-(\d{2}) (\d{2}):(\d{2}):(\d{2})\] (.*)$',
  );

  final List<LogEntry> _entries = [];
  bool _enabled = false;
  bool _loaded = false;
  File? _logFile;

  /// 主 Isolate 写日志用的句柄，一直开着：每行开关一次文件在 Windows 上很慢
  RandomAccessFile? _out;

  static const _prefKey = 'debug_log_enabled';

  bool get enabled => _enabled;
  set enabled(bool value) {
    if (_enabled == value) return;
    _enabled = value;
    if (!value) _closeOut();
    SharedPreferences.getInstance().then(
      (prefs) => prefs.setBool(_prefKey, value),
      onError: (e) => debugPrint('[DebugLog] Failed to persist enabled: $e'),
    );
  }

  /// 日志文件的路径，主 Isolate 传给子 Isolate 用。关着时是 null：谁都不写
  String? get logFilePath => _enabled ? _logFile?.path : null;

  /// 日志文件读到了哪里。只有读的那一步往前推
  int _lastSyncedOffset = 0;

  /// 主 Isolate 写进文件、还没有读回来的行（一条有几行的只记第一行）：内存里已经有了，读到时跳过
  final _ownLines = ListQueue<String>();
  bool _syncing = false;

  /// [clear] 过几次：正在读的那一次读完时，如果清空过就不要了
  int _cleared = 0;

  /// 从原始日志消息中解析 tag 和 level（用于 LogEntry 构造）
  static (String?, String) parseTagAndLevel(String message) {
    String? tag;
    final tagMatch = RegExp(r'^\[([^\]]+)\]\s*').firstMatch(message);
    if (tagMatch != null) {
      tag = tagMatch.group(1);
    }
    final lower = message.toLowerCase();
    String level = 'info';
    if (lower.contains('failed') ||
        lower.contains('error') ||
        lower.contains('exception')) {
      level = 'error';
    } else if (lower.contains('skip') ||
        lower.contains('skipping') ||
        lower.contains('give up') ||
        lower.contains('warn')) {
      level = 'warning';
    }
    return (tag, level);
  }

  /// 新日志通知
  final ValueNotifier<int> logCount = ValueNotifier(0);

  /// 释放 [logCount] 等资源
  void dispose() {
    _closeOut();
    logCount.dispose();
  }

  /// 解析一行日志文本，支持新格式 [YYYY-MM-DD HH:MM:SS] 和旧格式 [HH:MM:SS]
  LogEntry? _parseLine(String line) {
    // 优先匹配新格式
    var match = _linePatternNew.firstMatch(line);
    if (match != null) {
      final time = DateTime(
        int.parse(match.group(1)!),
        int.parse(match.group(2)!),
        int.parse(match.group(3)!),
        int.parse(match.group(4)!),
        int.parse(match.group(5)!),
        int.parse(match.group(6)!),
      );
      final msg = match.group(7)!;
      final (tag, level) = parseTagAndLevel(msg);
      return LogEntry(time, msg, tag: tag, level: level);
    }
    return null;
  }

  /// 为子 Isolate 设置 debugPrint 拦截
  ///
  /// 在 `Isolate.run()` 回调的开头调用
  /// [logFilePath] 由主 Isolate 传入（Dart Isolate 不共享静态变量），null 时什么都不做
  /// 子 Isolate 无法使用平台通道获取文档目录，因此通过主 Isolate
  /// 传递的路径直接写文件
  static void setupIsolateLogging({String? logFilePath}) {
    if (logFilePath == null) return;
    final file = File(logFilePath);

    debugPrint = (String? message, {int? wrapWidth}) {
      final msg = message ?? '';
      final now = DateTime.now();
      final y = now.year.toString().padLeft(4, '0');
      final mo = now.month.toString().padLeft(2, '0');
      final d = now.day.toString().padLeft(2, '0');
      final h = now.hour.toString().padLeft(2, '0');
      final m = now.minute.toString().padLeft(2, '0');
      final s = now.second.toString().padLeft(2, '0');
      try {
        file.writeAsStringSync(
          '[$y-$mo-$d $h:$m:$s] $msg\n',
          mode: FileMode.append,
        );
      } catch (_) {}
    };
  }

  Future<void> ensureLoaded() async {
    if (_loaded) return;
    _loaded = true;
    try {
      // 恢复 debug mode 开关状态
      final prefs = await SharedPreferences.getInstance();
      _enabled = prefs.getBool(_prefKey) ?? false;

      final dir = await getApplicationDocumentsDirectory();
      final file = File(p.join(dir.path, 'debug_log.txt'));
      // 读完（可能还要换成短的）才开始往里写
      try {
        if (await file.exists()) await _loadTail(file);
      } finally {
        _logFile = file;
      }
    } catch (e) {
      debugPrint('[DebugLog] Failed to load log file: $e');
    }
  }

  Future<void> _loadTail(File file) async {
    final size = await file.length();
    final start = max(0, size - _tailBytes);
    var tail = await _read(file, start, size);
    // 从中间读起的：第一行多半不完整
    if (start > 0) tail = Uint8List.sublistView(tail, tail.indexOf(_newline) + 1);
    final entries = [for (final line in _decodeLines(tail)) ?_parseLine(line)];
    _entries.addAll(entries.skip(max(0, entries.length - maxEntries)));
    logCount.value = _entries.length;
    if (size > _shrinkAbove) await AtomicFile.writeBytes(file.path, tail);
    _lastSyncedOffset = await file.length();
  }

  static const _newline = 0x0A;

  static Future<Uint8List> _read(File file, int start, int end) async {
    final raf = await file.open();
    try {
      await raf.setPosition(start);
      return await raf.read(end - start);
    } finally {
      await raf.close();
    }
  }

  static List<String> _decodeLines(List<int> bytes) => utf8.decode(bytes, allowMalformed: true).split('\n');

  void add(String message) {
    if (!enabled) return;

    final (tag, level) = parseTagAndLevel(message);
    final entry = LogEntry(DateTime.now(), message, tag: tag, level: level);
    _entries.add(entry);
    if (_entries.length > maxEntries) {
      _entries.removeAt(0);
    }
    logCount.value = _entries.length;

    // 同步写入磁盘
    _writeLine(entry.toLine());
  }

  /// 同步追加一行到日志文件
  void _writeLine(String line) {
    final file = _logFile;
    if (file == null) return;
    try {
      final data = utf8.encode('$line\n');
      final out = _out ??= file.openSync(mode: FileMode.writeOnlyAppend);
      // 别的 Isolate 也往这个文件里追加：每次都从现在的末尾写
      out.setPositionSync(out.lengthSync());
      out.writeFromSync(data);
      // 记读回来会是的样子：半个代理对这种编不进 UTF-8
      _ownLines.add(_decodeLines(data).first);
    } catch (_) {
      _closeOut();
    }
    // 日志页没有开着时没有人来读，不让它一直涨
    if (_ownLines.length > maxEntries) syncNewEntriesFromDisk();
  }

  void _closeOut() {
    try {
      _out?.closeSync();
    } catch (_) {}
    _out = null;
  }

  /// 从磁盘增量读取子 Isolate 写入的新日志，追加到内存列表
  ///
  /// 由 UI 层定期调用（如 Timer.periodic），确保子 Isolate 写入文件的
  /// 日志能实时显示在 Debug Log Manager 中
  Future<void> syncNewEntriesFromDisk() async {
    final file = _logFile;
    if (file == null || !enabled || _syncing) return;
    _syncing = true;
    final cleared = _cleared;
    var own = _ownLines.length;
    try {
      final size = await file.length();
      if (cleared != _cleared) return;
      if (size < _lastSyncedOffset) {
        // 文件被换掉、清空过：之前写的那些读不回来了
        _lastSyncedOffset = size;
        _ownLines.clear();
        own = 0;
      }
      if (size == _lastSyncedOffset) return;

      final bytes = await _read(file, _lastSyncedOffset, size);
      if (cleared != _cleared) return;
      // 最后一行可能还没有写完，留到下一次
      final end = bytes.lastIndexOf(_newline) + 1;
      _lastSyncedOffset += end;
      final prevCount = _entries.length;
      for (final line in _decodeLines(Uint8List.sublistView(bytes, 0, end))) {
        if (_ownLines.isNotEmpty && line == _ownLines.first) {
          _ownLines.removeFirst();
          own--;
        } else if (_parseLine(line) case final entry?) {
          _entries.add(entry);
        }
      }

      // 开始读之前写的都在这一段里。还没有对上的不再等它：和别的 Isolate 没写完的一行混在一起了
      for (; own > 0; own--) {
        _ownLines.removeFirst();
      }

      // 超过上限时截断旧日志
      if (_entries.length > maxEntries) _entries.removeRange(0, _entries.length - maxEntries);
      if (_entries.length != prevCount) logCount.value = _entries.length;
    } catch (_) {
    } finally {
      _syncing = false;
    }
  }

  Future<void> clear() async {
    _cleared++;
    _entries.clear();
    _ownLines.clear();
    _lastSyncedOffset = 0;
    logCount.value = 0;
    // 清空文件。同步地做：中间插不进新的行
    try {
      final file = _logFile;
      if (file != null && file.existsSync()) file.writeAsBytesSync(const []);
    } catch (_) {}
  }

  List<LogEntry> get entries => List.unmodifiable(_entries);

  int get length => _entries.length;

  Future<File> exportToFile() async {
    final dir = await getTemporaryDirectory();
    final now = DateTime.now();
    final ts =
        '${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}'
        '_${now.hour.toString().padLeft(2, '0')}${now.minute.toString().padLeft(2, '0')}';
    final file = File(p.join(dir.path, 'e4pix_log_$ts.txt'));

    final buf = StringBuffer();
    // 运行环境信息
    buf.writeln(await _collectPlatformInfo());
    buf.writeln();
    // 日志内容
    for (final e in _entries) {
      buf.writeln(e.toLine());
    }
    return file.writeAsString(buf.toString());
  }

  /// 导出为 JSON 格式，返回临时文件
  Future<File> exportToJson() async {
    final dir = await getTemporaryDirectory();
    final now = DateTime.now();
    final ts =
        '${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}'
        '_${now.hour.toString().padLeft(2, '0')}${now.minute.toString().padLeft(2, '0')}';
    final file = File(p.join(dir.path, 'e4pix_log_$ts.json'));

    final platformInfo = await _collectPlatformInfoRaw();
    final entriesList = _entries.map((e) {
      final t = e.time;
      final h = t.hour.toString().padLeft(2, '0');
      final m = t.minute.toString().padLeft(2, '0');
      final s = t.second.toString().padLeft(2, '0');
      return {
        'time':
            '${t.year}-${t.month.toString().padLeft(2, '0')}-'
            '${t.day.toString().padLeft(2, '0')} $h:$m:$s',
        if (e.tag != null) 'tag': e.tag,
        'message': e.message,
        'level': e.level,
      };
    }).toList();

    final jsonMap = {
      'platform': platformInfo,
      'exportedAt': now.toIso8601String(),
      'entries': entriesList,
    };

    return file.writeAsString(
      const JsonEncoder.withIndent('  ').convert(jsonMap),
    );
  }

  /// 返回原始平台信息 Map（供 JSON 导出用）
  Future<Map<String, String>> _collectPlatformInfoRaw() async {
    final info = <String, String>{
      'os': '${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
      'locale': Platform.localeName,
      'cpus': '${Platform.numberOfProcessors}',
      'dart': Platform.version,
    };
    final device = DeviceInfoPlugin();
    try {
      if (Platform.isAndroid) {
        final d = await device.androidInfo;
        info['device'] =
            'Android ${d.version.sdkInt} (${d.version.release}) ${d.manufacturer} ${d.model}';
      } else if (Platform.isWindows) {
        final d = await device.windowsInfo;
        info['device'] =
            'Windows ${d.majorVersion}.${d.minorVersion} build ${d.buildNumber} (${d.computerName})';
      } else if (Platform.isMacOS) {
        final d = await device.macOsInfo;
        info['device'] = 'macOS ${d.osRelease}';
      } else if (Platform.isLinux) {
        final d = await device.linuxInfo;
        info['device'] = 'Linux ${d.prettyName}';
      } else if (Platform.isIOS) {
        final d = await device.iosInfo;
        info['device'] = 'iOS ${d.systemVersion} (${d.utsname.machine})';
      }
    } catch (_) {}
    return info;
  }

  Future<String> _collectPlatformInfo() async {
    final buf = StringBuffer();
    buf.writeln('═══ e4pix log export ═══');
    buf.writeln(
      '[Platform] OS: ${Platform.operatingSystem} '
      '${Platform.operatingSystemVersion}',
    );
    buf.writeln('[Platform] Locale: ${Platform.localeName}');
    buf.writeln('[Platform] CPUs: ${Platform.numberOfProcessors}');
    buf.writeln('[Platform] Dart: ${Platform.version}');

    final device = DeviceInfoPlugin();
    try {
      if (Platform.isAndroid) {
        final info = await device.androidInfo;
        buf.writeln(
          '[Device] Android ${info.version.sdkInt} '
          '(${info.version.release})',
        );
        buf.writeln('[Device] ${info.manufacturer} ${info.model}');
        buf.writeln('[Device] ABI: ${info.supportedAbis.join(", ")}');
      } else if (Platform.isWindows) {
        final info = await device.windowsInfo;
        buf.writeln(
          '[Device] Windows ${info.majorVersion}.${info.minorVersion} '
          'build ${info.buildNumber}',
        );
        buf.writeln('[Device] ${info.computerName}');
        buf.writeln('[Device] CPUs: ${info.numberOfCores}');
      } else if (Platform.isMacOS) {
        final info = await device.macOsInfo;
        buf.writeln('[Device] macOS ${info.osRelease}');
      } else if (Platform.isLinux) {
        final info = await device.linuxInfo;
        buf.writeln('[Device] Linux ${info.prettyName}');
      } else if (Platform.isIOS) {
        final info = await device.iosInfo;
        buf.writeln(
          '[Device] iOS ${info.systemVersion} '
          '(${info.utsname.machine})',
        );
      }
    } catch (e) {
      buf.writeln('[Device] Failed to get device info: $e');
    }
    buf.writeln('═══════════════════════');
    return buf.toString();
  }
}
