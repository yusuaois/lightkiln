import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

/// Returns a damaged copy of [bytes]: truncated, filled with 0 or 0xFF, a few bytes changed, or a
/// range removed or repeated, each with equal probability.
Uint8List damaged(math.Random random, Uint8List bytes) {
  if (bytes.isEmpty) return bytes;
  final at = random.nextInt(bytes.length);
  final length = math.min(1 + random.nextInt(math.max(1, math.min(4096, bytes.length ~/ 4))), bytes.length - at);
  switch (random.nextInt(6)) {
    case 0:
      return Uint8List.sublistView(bytes, 0, at);
    case 1:
      return Uint8List.fromList(bytes)..fillRange(at, at + length, random.nextBool() ? 0 : 0xFF);
    case 2:
      return Uint8List.fromList([...bytes.take(at), ...bytes.skip(at + length)]);
    case 3:
      return Uint8List.fromList([...bytes.take(at + length), ...bytes.skip(at)]);
    default:
      final out = Uint8List.fromList(bytes);
      for (var i = 1 + random.nextInt(8); i > 0; i--) {
        out[random.nextInt(out.length)] = random.nextInt(256);
      }
      return out;
  }
}

/// Returns [text] with a number, a quoted word (sometimes keeping the quotes) or a punctuation mark
/// replaced. One time in three [damaged] is applied as well.
String damagedText(math.Random random, String text) {
  const odd = [
    'NaN', '-NaN', 'Infinity', '-Infinity', '1e999', '-1e999', '1e308', '-1', '0', '1e-320', '99999999999999999999', //
    'null', 'true', '""', '[]', '{}', '" "', '"\u0000"', '-', '', '0x10', '1,5',
  ];
  final parts = RegExp(r'-?\d+(\.\d+)?([eE][-+]?\d+)?|"[^"]*"|[{}\[\]<>/=:,]').allMatches(text).toList();
  var out = text;
  if (parts.isNotEmpty) {
    final part = parts[random.nextInt(parts.length)];
    var value = odd[random.nextInt(odd.length)];
    if (part[0]!.startsWith('"') && !value.contains('"') && random.nextInt(3) > 0) value = '"$value"';
    out = text.replaceRange(part.start, part.end, value);
  }
  if (random.nextInt(3) > 0) return out;
  return String.fromCharCodes(damaged(random, Uint8List.fromList(out.codeUnits)));
}

/// Runs [body] in another isolate. Stops it and throws [TimeoutException] when it has not finished
/// within [limit].
Future<T> inTime<T>(Duration limit, T Function() body) async {
  final port = ReceivePort();
  final isolate = await Isolate.spawn((SendPort out) => out.send((body(),)), port.sendPort, onError: port.sendPort);
  try {
    return switch (await port.first.timeout(limit)) {
      (final T value,) => value,
      [final Object error, final Object? stack] => throw RemoteError('$error', '$stack'),
      final other => throw StateError('$other'),
    };
  } finally {
    isolate.kill(priority: Isolate.immediate);
    port.close();
  }
}
