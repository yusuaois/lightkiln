import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

/// 一份改坏了的拷贝：截断、抹成 0 或 0xFF、改几个字节、删掉或者重复一段，各种情形等概率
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

/// 文本：把一个数、一个引号里的词（引号有时留着）或者一个标点换成别的，再有三分之一的机会照 [damaged] 改一次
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

/// 在另一个 isolate 里算；过了 [limit] 还没有算完就停掉它，抛 [TimeoutException]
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
