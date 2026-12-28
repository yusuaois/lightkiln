import 'dart:convert';
import 'dart:typed_data';

const _maxLines = 40;

/// What a tombstone tells about a native crash: the signal, the abort message, and where the crashed thread was, one
/// frame per line. Null when it cannot be read.
///
/// Since Android 12 the system hands it out as the protobuf message `Tombstone` of `debuggerd/proto/tombstone.proto` in
/// AOSP.
String? describeTombstone(Uint8List bytes) {
  try {
    final tombstone = _Message(bytes);
    final signal = tombstone.message(10);
    final crashed = tombstone.number(6);
    final thread = [
      // A map entry: the id and the thread.
      for (final entry in tombstone.messages(16))
        if (entry.number(1) == crashed) ?entry.message(2),
    ].firstOrNull;
    return [
      if (signal != null)
        'signal ${signal.number(1)} (${signal.text(2)}), ${signal.text(4)}'
            '${signal.number(8) == 1 ? ' at 0x${_hex(signal.number(9))}' : ''}',
      if (tombstone.text(14) case final message when message.isNotEmpty) message.trim(),
      for (final cause in tombstone.messages(15)) cause.text(1),
      if (thread != null) ...[
        'thread ${thread.text(2)}',
        for (final (i, frame) in thread.messages(4).take(_maxLines).indexed)
          '#$i ${_baseName(frame.text(6))} 0x${_hex(frame.number(1))}'
              '${frame.text(4).isEmpty ? '' : ' ${frame.text(4)}+${frame.number(5)}'}',
      ],
    ].join('\n');
  } catch (_) {
    return null;
  }
}

/// Where the main thread was when the app did not respond, from the text that Android writes about all threads. Null
/// without one.
String? describeAnr(Uint8List bytes) {
  final lines = const LineSplitter().convert(utf8.decode(bytes, allowMalformed: true));
  final start = lines.indexWhere((line) => line.startsWith('"main"'));
  if (start < 0) return null;
  return lines
      .skip(start)
      .takeWhile((line) => line.trim().isNotEmpty)
      // Priorities and scheduling.
      .where((line) => !line.startsWith('  | '))
      .take(_maxLines)
      .map((line) => line.trim().replaceAllMapped(_path, (path) => _baseName(path[0]!)))
      .join('\n');
}

/// The crashes and hangs in a report of iOS, the JSON form of an `MXDiagnosticPayload`, each with where the thread was,
/// one frame per line. Empty when the report cannot be read.
///
/// Functions have no names there, only their place in a binary.
List<String> describeDiagnostics(String json) {
  try {
    final report = jsonDecode(json) as Map<String, Object?>;
    List<Map<String, Object?>> all(Object? list) => [for (final e in list as List? ?? const []) e as Map<String, Object?>];
    String describe(Map<String, Object?> diagnostic, String Function(Map<String, Object?> data) what) {
      final data = diagnostic['diagnosticMetaData'] as Map<String, Object?>? ?? const {};
      final stacks = all((diagnostic['callStackTree'] as Map<String, Object?>?)?['callStacks']);
      final stack = stacks.where((s) => s['threadAttributed'] == true).firstOrNull ?? stacks.firstOrNull;
      final lines = ['${what(data)}, app ${data['appVersion']}, ${data['osVersion']}'];
      // The innermost function stands at the root.
      var frame = all(stack?['callStackRootFrames']).firstOrNull;
      while (frame != null && lines.length <= _maxLines) {
        final offset = frame['offsetIntoBinaryTextSegment'] as int? ?? 0;
        lines.add('#${lines.length - 1} ${frame['binaryName']} 0x${_hex(offset)}');
        frame = all(frame['subFrames']).firstOrNull;
      }
      return lines.join('\n');
    }

    return [
      for (final crash in all(report['crashDiagnostics']))
        describe(
          crash,
          (data) => [
            'crash: signal ${data['signal']}, exception ${data['exceptionType']}, code ${data['exceptionCode']}',
            ?data['terminationReason'],
            ?data['virtualMemoryRegionInfo'],
          ].join(', '),
        ),
      for (final hang in all(report['hangDiagnostics']))
        describe(hang, (data) => 'not responding for ${data['hangDuration']}'),
    ];
  } catch (_) {
    return const [];
  }
}

final _path = RegExp(r'(?<=\s)/\S+');

String _baseName(String path) => path.substring(path.lastIndexOf('/') + 1);

String _hex(int value) => BigInt.from(value).toUnsigned(64).toRadixString(16);

/// The fields of a protobuf message by their numbers.
class _Message {
  _Message(this._bytes) {
    while (_at < _bytes.length) {
      final key = _varint();
      final value = switch (key & 7) {
        0 => _varint(),
        1 => _take(8),
        2 => _take(_varint()),
        5 => _take(4),
        _ => throw FormatException('unknown wire type ${key & 7}'),
      };
      (_fields[key >> 3] ??= []).add(value);
    }
  }

  final Uint8List _bytes;
  int _at = 0;

  /// A number, or the bytes of a text or of another message.
  final _fields = <int, List<Object>>{};

  int _varint() {
    var value = 0;
    for (var shift = 0; ; shift += 7) {
      final byte = _bytes[_at++];
      value |= (byte & 0x7F) << shift;
      if (byte < 0x80) return value;
    }
  }

  Uint8List _take(int length) => Uint8List.sublistView(_bytes, _at, _at += length);

  int number(int field) => _fields[field]?.last as int? ?? 0;

  String text(int field) => utf8.decode(_fields[field]?.last as Uint8List? ?? const [], allowMalformed: true);

  Iterable<_Message> messages(int field) => [
    for (final bytes in _fields[field] ?? const []) _Message(bytes as Uint8List),
  ];

  _Message? message(int field) => messages(field).lastOrNull;
}
