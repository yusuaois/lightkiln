import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../debug/file_facts.dart';
import '../debug/task_log.dart';
import 'update_http.dart';
import 'update_service.dart';

enum UpdateProblem {
  /// The connection failed or the server refused.
  download,

  /// The download differs from the release.
  mismatch,

  diskFull,

  /// Downloaded, but not installed.
  install,
}

class UpdateException implements Exception {
  const UpdateException(this.problem, [this.cause]);
  final UpdateProblem problem;
  final Object? cause;

  @override
  String toString() => 'UpdateException(${problem.name}${cause == null ? '' : ', $cause'})';
}

/// Downloads installers into [folder]. A partial file, named after the installer with the first 8
/// digits of the checksum and `.part`, is continued later.
class UpdateDownloader {
  const UpdateDownloader(this.folder);
  final Directory folder;

  /// Time without data after which the connection counts as lost.
  static const stallTimeout = Duration(seconds: 30);

  File file(UpdateAsset asset) => File(p.join(folder.path, asset.name));

  File _part(UpdateAsset asset) => File(p.join(folder.path, '${asset.name}.${asset.sha256!.substring(0, 8)}.part'));

  /// Deletes everything except the files of [asset].
  Future<void> keepOnly(UpdateAsset? asset) async {
    if (!await folder.exists()) return;
    final keep = {
      if (asset?.sha256 != null) ...[file(asset!).path, _part(asset).path],
    };
    await for (final entry in folder.list()) {
      if (keep.contains(entry.path)) continue;
      try {
        await entry.delete(recursive: true);
      } on FileSystemException catch (e) {
        debugPrint('[Update] cannot delete ${logName(entry.path)}: ${e.osError ?? e.message}');
      }
    }
  }

  /// Downloads and checks an installer. [onProgress] gets the number of bytes so far.
  ///
  /// When [cancelled] completes, the partial file is deleted and null returned. When the connection
  /// is lost, the partial file stays and [UpdateException] is thrown.
  Future<File?> download(
    UpdateAsset asset, {
    required void Function(int received) onProgress,
    required Future<void> cancelled,
  }) async {
    final log = TaskLog('[Update] download', '${asset.name}, ${bytesForLog(asset.size)}');
    void progress(int received) {
      log.detail = '${bytesForLog(received)} received';
      onProgress(received);
    }

    try {
      final file = await withSystemProxy(() => _download(asset, progress, cancelled, log));
      file == null ? log.cancelled() : log.done();
      return file;
    } catch (e, stack) {
      log.failed(e, stack);
      rethrow;
    }
  }

  Future<File?> _download(
    UpdateAsset asset,
    void Function(int received) onProgress,
    Future<void> cancelled,
    TaskLog log,
  ) async {
    var stop = false;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    unawaited(
      cancelled.then((_) {
        stop = true;
        client.close(force: true);
      }),
    );
    final part = _part(asset);
    try {
      await folder.create(recursive: true);
      if (await isIntact(file(asset), asset)) return file(asset);
      if (!await part.exists() || await part.length() != asset.size) {
        await _receive(client, asset, part, onProgress, () => stop, log);
      }
      if (!stop) {
        log.stage('verify');
        if (await isIntact(part, asset)) return await part.rename(file(asset).path);
        throw const UpdateException(UpdateProblem.mismatch, 'wrong checksum');
      }
    } on UpdateException {
      await _discard(part);
      rethrow;
    } catch (e) {
      if (!stop) throw UpdateException(_isDiskFull(e) ? UpdateProblem.diskFull : UpdateProblem.download, e);
    } finally {
      client.close(force: true);
    }
    await _discard(part);
    return null;
  }

  /// Deletes [part]. A failure (another program has the file open) is not an error: the next
  /// download checks what is left, and continues or deletes it.
  static Future<void> _discard(File part) async {
    try {
      if (await part.exists()) await part.delete();
    } on FileSystemException catch (e) {
      debugPrint('[Update] cannot delete ${logName(part.path)}: ${e.osError ?? e.message}');
    }
  }

  Future<void> _receive(
    HttpClient client,
    UpdateAsset asset,
    File part,
    void Function(int received) onProgress,
    bool Function() stopped,
    TaskLog log,
  ) async {
    var from = await part.exists() ? await part.length() : 0;
    if (from > asset.size) from = 0;
    log.stage('connect');
    final request = await client.getUrl(Uri.parse(asset.url));
    if (from > 0) request.headers.set(HttpHeaders.rangeHeader, 'bytes=$from-');
    final response = await request.close().timeout(stallTimeout);
    if (response.statusCode == HttpStatus.partialContent) {
      final range = response.headers.value(HttpHeaders.contentRangeHeader);
      if (range?.startsWith('bytes $from-') != true) throw HttpException('Content-Range: $range');
    } else if (response.statusCode == HttpStatus.ok) {
      from = 0; // The server does not continue: start over
    } else if (from > 0 && response.statusCode == HttpStatus.requestedRangeNotSatisfiable) {
      await part.delete();
      return _receive(client, asset, part, onProgress, stopped, log);
    } else {
      throw HttpException('HTTP ${response.statusCode}');
    }
    log.stage(from > 0 ? 'receive from ${bytesForLog(from)}' : 'receive');
    final length = response.contentLength;
    if (length >= 0 && from + length != asset.size) {
      throw UpdateException(UpdateProblem.mismatch, 'the server sends ${bytesForLog(length)}');
    }

    final out = await part.open(mode: from > 0 ? FileMode.append : FileMode.write);
    try {
      var received = from;
      onProgress(received);
      await for (final chunk in response.timeout(stallTimeout)) {
        if (stopped()) return;
        received += chunk.length;
        if (received > asset.size) throw const UpdateException(UpdateProblem.mismatch, 'too long');
        await out.writeFrom(chunk);
        onProgress(received);
      }
      await out.flush();
    } finally {
      await out.close();
    }
    if (await part.length() < asset.size) throw const HttpException('Connection closed');
  }

  /// Whether size and checksum match the release.
  static Future<bool> isIntact(File file, UpdateAsset asset) async {
    final expected = asset.sha256;
    if (expected == null || !await file.exists() || await file.length() != asset.size) return false;
    final path = file.path;
    return await Isolate.run(() async => (await sha256.bind(File(path).openRead()).first).toString()) == expected;
  }

  static bool _isDiskFull(Object e) =>
      e is FileSystemException && (e.osError?.errorCode == (Platform.isWindows ? 112 : 28));
}
