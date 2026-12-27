import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:ui' show IsolateNameServer;

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../persistence/atomic_file.dart';
import '../../utils/documents_folder.dart';
import '../../utils/monotonic.dart';
import '../app/system_info.dart';

class LogEntry {
  final DateTime time;
  final String message;
  final String? tag;
  final String level; // 'error' | 'warning' | 'info'

  LogEntry(this.time, this.message, {this.tag, this.level = 'info'});

  /// `[YYYY-MM-DD HH:MM:SS.mmm] message`. The other lines of a longer message follow without a time.
  String toLine() {
    String pad(int v, [int width = 2]) => '$v'.padLeft(width, '0');
    return '[${pad(time.year, 4)}-${pad(time.month)}-${pad(time.day)} '
        '${pad(time.hour)}:${pad(time.minute)}:${pad(time.second)}.${pad(time.millisecond, 3)}] $message';
  }
}

class DebugLogService {
  static final instance = DebugLogService();

  /// The app uses only [instance]; tests create their own.
  @visibleForTesting
  DebugLogService();

  static const maxEntries = 2000;

  /// Number of bytes read from the end of the log file at startup. A file above [_shrinkAbove] is
  /// cut to this.
  static const _tailBytes = 1 << 20;
  static const _shrinkAbove = 4 << 20;

  /// The time at the start of an entry. Older logs have no milliseconds.
  static final _start = RegExp(
    r'^\[(\d{4})-(\d{2})-(\d{2}) (\d{2}):(\d{2}):(\d{2})(?:\.(\d{3}))?\](?: |$)',
    multiLine: true,
  );

  final List<LogEntry> _entries = [];
  bool _enabled = false;
  bool _loaded = false;
  File? _logFile;

  /// Open handle for writing on the main isolate: opening the file per line is very slow on
  /// Windows.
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

  /// Path of the log file, passed to other isolates. Null while logging is off, so nothing writes
  /// the file.
  String? get logFilePath => _enabled ? _logFile?.path : null;

  /// How far the log file was read. Only the reader advances it.
  int _lastSyncedOffset = 0;

  /// Entries written by the main isolate and not read back yet, as in the file and in memory.
  final _own = ListQueue<(String, LogEntry)>();
  bool _syncing = false;

  /// Number of calls of [clear]. A read that started before one is discarded.
  int _cleared = 0;

  /// Parses tag and level of a log message.
  static (String?, String) parseTagAndLevel(String message) {
    String? tag;
    final tagMatch = RegExp(r'^\[([^\]]+)\]\s*').firstMatch(message);
    if (tagMatch != null) {
      tag = tagMatch.group(1);
    }
    final lower = message.toLowerCase();
    String level = 'info';
    if (_errorWords.any(lower.contains)) {
      level = 'error';
    } else if (lower.contains('skip') ||
        lower.contains('skipping') ||
        lower.contains('give up') ||
        lower.contains('warn')) {
      level = 'warning';
    }
    return (tag, level);
  }

  static const _errorWords = ['failed', 'error', 'exception', 'cannot', 'could not', 'damaged'];

  /// Changes when there are new entries.
  final ValueNotifier<int> logCount = ValueNotifier(0);

  /// Receives lines from other isolates ([setupIsolateLogging]).
  RawReceivePort? _inbox;
  static const _portName = 'lightkiln/log';

  void _openInbox() {
    final inbox = _inbox = RawReceivePort((Object? message) => add(message as String));
    IsolateNameServer.removePortNameMapping(_portName);
    IsolateNameServer.registerPortWithName(inbox.sendPort, _portName);
  }

  /// Releases [logCount] and other resources.
  void dispose() {
    _closeOut();
    _inbox?.close();
    if (_inbox?.sendPort == IsolateNameServer.lookupPortByName(_portName)) {
      IsolateNameServer.removePortNameMapping(_portName);
    }
    logCount.dispose();
  }

  /// Parses an entry of [_decodeEntries].
  static LogEntry _parse(String entry) {
    final match = _start.matchAsPrefix(entry)!;
    final [year, month, day, hour, minute, second, millisecond] = [
      for (var i = 1; i <= 7; i++) int.parse(match[i] ?? '0'),
    ];
    final message = entry.substring(match.end);
    final (tag, level) = parseTagAndLevel(message);
    return LogEntry(DateTime(year, month, day, hour, minute, second, millisecond), message, tag: tag, level: level);
  }

  /// Redirects debugPrint in another isolate. Call it first in an `Isolate.run()` callback.
  ///
  /// Isolates share no static variables and cannot ask the platform for the folder, so the main
  /// isolate passes [logFilePath], to which lines are written directly. When it is null, logging is
  /// off and lines are sent to the main isolate, which keeps them in memory.
  static void setupIsolateLogging({String? logFilePath}) {
    if (logFilePath == null) {
      final main = IsolateNameServer.lookupPortByName(_portName);
      if (main != null) debugPrint = (String? message, {int? wrapWidth}) => main.send(message ?? '');
      return;
    }
    final file = File(logFilePath);

    debugPrint = (String? message, {int? wrapWidth}) {
      try {
        file.writeAsStringSync('${LogEntry(DateTime.now(), message ?? '').toLine()}\n', mode: FileMode.append);
      } catch (_) {}
    };
  }

  Future<void> ensureLoaded() async {
    if (_loaded) return;
    _loaded = true;
    _openInbox();
    try {
      final prefs = await SharedPreferences.getInstance();
      _enabled = prefs.getBool(_prefKey) ?? false;

      final dir = await documentsFolder();
      final file = File(p.join(dir.path, 'debug_log.txt'));
      // Read the file, and shorten it if needed, before writing to it.
      try {
        if (await file.exists()) await _loadTail(file);
      } finally {
        _logFile = file;
        if (_enabled) _entries.skip(max(0, _entries.length - _early)).forEach(_write);
      }
    } catch (e) {
      debugPrint('[DebugLog] Failed to load log file: $e');
    }
  }

  Future<void> _loadTail(File file) async {
    final size = await file.length();
    final start = max(0, size - _tailBytes);
    var tail = await _read(file, start, size);
    // When starting in the middle, the first line is probably incomplete.
    if (start > 0) tail = Uint8List.sublistView(tail, tail.indexOf(_newline) + 1);
    // Entries logged during the read come after these.
    _entries.insertAll(0, _decodeEntries(tail).map(_parse));
    if (_entries.length > maxEntries) _entries.removeRange(0, _entries.length - maxEntries);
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

  /// Splits a part of the file into entries. Lines without a time belong to the entry before them,
  /// such as a stack trace to its error; at the start of [bytes] they are dropped.
  static List<String> _decodeEntries(List<int> bytes) {
    final text = utf8.decode(bytes, allowMalformed: true);
    final starts = [for (final match in _start.allMatches(text)) match.start, text.length];
    return [for (var i = 0; i + 1 < starts.length; i++) text.substring(starts[i], starts[i + 1]).trimRight()];
  }

  /// Adds an entry. While logging is off it stays in memory, so that a problem report has the log
  /// of this run.
  void add(String message) {
    final text = message.trimRight();
    if (monotonicNow() - _countedFrom >= _countFor) _sumUp();
    final count = _counts.update(text.split('\n').first, (count) => count + 1, ifAbsent: () => 1);
    if (count <= _repeats) _add(text);
  }

  /// How often each message came since [_countedFrom], by its first line. Only the first [_repeats]
  /// are kept: a failure that comes with every frame would push out everything that led to it.
  final _counts = <String, int>{};
  Duration _countedFrom = monotonicNow();
  static const _countFor = Duration(seconds: 10), _repeats = 5;

  /// Tells how many repeats were left out, and starts counting again. While a message goes on, only
  /// its number is logged.
  void _sumUp() {
    final left = {
      for (final MapEntry(:key, :value) in _counts.entries)
        if (value > _repeats) key: value - _repeats,
    };
    _counts
      ..clear()
      ..addAll({for (final message in left.keys) message: _repeats});
    _countedFrom = monotonicNow();
    left.forEach((message, count) => _add('[Log] left out $count repeats of: $message'));
  }

  void _add(String message) {
    final (tag, level) = parseTagAndLevel(message);
    final entry = LogEntry(DateTime.now(), message, tag: tag, level: level);
    _entries.add(entry);
    if (_entries.length > maxEntries) {
      _entries.removeAt(0);
    }
    logCount.value = _entries.length;

    if (_logFile == null) {
      _early++;
    } else if (enabled) {
      _write(entry);
    }
  }

  /// Number of entries logged before the file was read. They are written to it then.
  int _early = 0;

  /// Appends an entry to the log file, synchronously.
  void _write(LogEntry entry) {
    final file = _logFile;
    if (file == null) return;
    try {
      final data = utf8.encode('${entry.toLine()}\n');
      final out = _out ??= file.openSync(mode: FileMode.writeOnlyAppend);
      // Other isolates append to this file too, so always write at the current end.
      out.setPositionSync(out.lengthSync());
      out.writeFromSync(data);
      // Remember the entry as it will be read back: lone surrogates do not survive UTF-8.
      _own.addAll([for (final text in _decodeEntries(data)) (text, entry)]);
    } catch (_) {
      _closeOut();
    }
    // Nobody reads the file while the log page is closed. Do not let this grow.
    if (_own.length > maxEntries) syncNewEntriesFromDisk();
  }

  void _closeOut() {
    try {
      _out?.closeSync();
    } catch (_) {}
    _out = null;
  }

  /// Reads entries that other isolates have added to the file. The log page calls it regularly.
  Future<void> syncNewEntriesFromDisk() async {
    final file = _logFile;
    if (file == null || !enabled || _syncing) return;
    _syncing = true;
    final cleared = _cleared;
    var own = _own.length;
    try {
      final size = await file.length();
      if (cleared != _cleared) return;
      if (size < _lastSyncedOffset) {
        // The file was replaced or cleared, so entries written before cannot be read back.
        _lastSyncedOffset = size;
        _own.clear();
        own = 0;
      }
      if (size == _lastSyncedOffset) return;

      final bytes = await _read(file, _lastSyncedOffset, size);
      if (cleared != _cleared) return;
      // The last line may be incomplete. Leave it for next time.
      final end = bytes.lastIndexOf(_newline) + 1;
      _lastSyncedOffset += end;
      final prevCount = _entries.length;
      // Entries of other isolates go between those of the main isolate, as in the file.
      final first = _own.isEmpty ? prevCount : max(0, _entries.indexOf(_own.first.$2));
      final waiting = ListQueue.of(_entries.skip(first));
      _entries.length = first;
      for (final entry in _decodeEntries(Uint8List.sublistView(bytes, 0, end))) {
        if (_own.isEmpty || entry != _own.first.$1) {
          _entries.add(_parse(entry));
          continue;
        }
        final written = _own.removeFirst().$2;
        own--;
        // Not there when the list was full and dropped it.
        if (!waiting.contains(written)) continue;
        while (!identical(_entries.lastOrNull, written)) {
          _entries.add(waiting.removeFirst());
        }
      }
      _entries.addAll(waiting);

      // Everything written before the read is in this block. Stop waiting for entries without a
      // match: they were mixed with an unfinished line of another isolate.
      for (; own > 0; own--) {
        _own.removeFirst();
      }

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
    _counts.clear();
    _own.clear();
    _lastSyncedOffset = 0;
    logCount.value = 0;
    // Clear the file synchronously, so that no new line gets in between.
    try {
      final file = _logFile;
      if (file != null && file.existsSync()) file.writeAsBytesSync(const []);
    } catch (_) {}
  }

  List<LogEntry> get entries => List.unmodifiable(_entries);

  int get length => _entries.length;

  /// Entries for a problem report: the last two days, at most [_recentMax].
  Future<List<LogEntry>> recent({DateTime? now}) async {
    _sumUp();
    await syncNewEntriesFromDisk();
    final from = (now ?? DateTime.now()).subtract(const Duration(days: 2));
    final lines = [for (final e in _entries) if (e.time.isAfter(from)) e];
    return lines.sublist(max(0, lines.length - _recentMax));
  }

  static const _recentMax = 1000;

  Future<File> exportToFile() async {
    final dir = await getTemporaryDirectory();
    final now = DateTime.now();
    final ts =
        '${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}'
        '_${now.hour.toString().padLeft(2, '0')}${now.minute.toString().padLeft(2, '0')}';
    final file = File(p.join(dir.path, 'lightkiln_log_$ts.txt'));

    final buf = StringBuffer();
    (await SystemInfo.collect()).toMap().forEach((name, value) => buf.writeln('$name: $value'));
    buf.writeln();
    for (final e in _entries) {
      buf.writeln(e.toLine());
    }
    return file.writeAsString(buf.toString());
  }

  /// Exports the log as JSON to a temporary file.
  Future<File> exportToJson() async {
    final dir = await getTemporaryDirectory();
    final now = DateTime.now();
    final ts =
        '${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}'
        '_${now.hour.toString().padLeft(2, '0')}${now.minute.toString().padLeft(2, '0')}';
    final file = File(p.join(dir.path, 'lightkiln_log_$ts.json'));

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
      'platform': (await SystemInfo.collect()).toMap(),
      'exportedAt': now.toIso8601String(),
      'entries': entriesList,
    };

    return file.writeAsString(
      const JsonEncoder.withIndent('  ').convert(jsonMap),
    );
  }
}
