import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

/// The name of a file for a log line, without its folder, and what about its path can keep it from opening:
/// `"a.nef" (on the network, non-ASCII path)`.
///
/// The quotes let `LogRedactor` find names with spaces.
String logName(String path) => '"${p.basename(path)}"${unusualPath(path)}';

/// What about a path can keep it from working, for a line that leaves out the name: ` (on the network)`, or empty.
String unusualPath(String path) {
  final unusual = [
    if (path.startsWith(r'\\') || path.startsWith('//')) 'on the network',
    if (path.length >= 260) 'path of ${path.length} characters',
    if (path.contains(RegExp(r'[^\x00-\x7F]'))) 'non-ASCII path',
  ];
  return unusual.isEmpty ? '' : ' (${unusual.join(', ')})';
}

/// `27.6 MB`, or why the file cannot be read. Blocks, so on the main isolate use [bytesForLog] with a known size.
String fileSize(String path) {
  try {
    return bytesForLog(File(path).lengthSync());
  } on FileSystemException catch (e) {
    return 'unreadable, ${e.osError?.message ?? e.message}';
  }
}

String bytesForLog(int bytes) => bytes < 10000 ? '$bytes B' : '${(bytes / 1e6).toStringAsFixed(1)} MB';

/// Size and first bytes of a file that does not open: a wrong extension, a web page saved as a photo and an empty file
/// are recognized by them. Blocks.
String brokenFile(String path) {
  final size = fileSize(path);
  try {
    final file = File(path).openSync();
    try {
      return '$size, starts with ${_hex(file.readSync(_head))}';
    } finally {
      file.closeSync();
    }
  } on FileSystemException {
    return size;
  }
}

/// [brokenFile] of a file that has been read already.
String brokenBytes(Uint8List bytes) =>
    '${bytesForLog(bytes.length)}, starts with ${_hex(bytes.take(_head))}';

/// Enough for the brand of HEIF and CR3 files, which follows 8 other bytes.
const _head = 12;

String _hex(Iterable<int> bytes) =>
    bytes.isEmpty ? 'nothing' : bytes.map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase()).join(' ');
