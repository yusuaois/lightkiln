import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'update_http.dart';
import 'update_service.dart';

enum UpdateProblem {
  /// 网络断了、服务器不给
  download,

  /// 下载的和发布的对不上
  mismatch,

  diskFull,

  /// 下载好了，没有装上
  install,
}

class UpdateException implements Exception {
  const UpdateException(this.problem, [this.cause]);
  final UpdateProblem problem;
  final Object? cause;

  @override
  String toString() => 'UpdateException(${problem.name}${cause == null ? '' : ', $cause'})';
}

/// 下载好的安装包放在 [folder] 里。下到一半的叫 `<名字>.<校验和前 8 位>.part`，下次接着下
class UpdateDownloader {
  const UpdateDownloader(this.folder);
  final Directory folder;

  /// 这么久没有收到东西就算断了
  static const stallTimeout = Duration(seconds: 30);

  File file(UpdateAsset asset) => File(p.join(folder.path, asset.name));

  File _part(UpdateAsset asset) => File(p.join(folder.path, '${asset.name}.${asset.sha256!.substring(0, 8)}.part'));

  /// 除了 [asset] 的，都删掉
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
        debugPrint('[Update] 删不掉 ${entry.path}：$e');
      }
    }
  }

  /// 下载并核对，返回安装包。[onProgress] 给已经有的字节数；[cancelled] 完成时停下，删掉下到一半的，返回 null。
  /// 断了的留着下到一半的，抛出 [UpdateException]
  Future<File?> download(
    UpdateAsset asset, {
    required void Function(int received) onProgress,
    required Future<void> cancelled,
  }) => withSystemProxy(() => _download(asset, onProgress, cancelled));

  Future<File?> _download(UpdateAsset asset, void Function(int received) onProgress, Future<void> cancelled) async {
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
        await _receive(client, asset, part, onProgress, () => stop);
      }
      if (!stop) {
        if (await isIntact(part, asset)) return await part.rename(file(asset).path);
        throw const UpdateException(UpdateProblem.mismatch);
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

  /// 删不掉（别的程序占着）不算出错：留着的下次核对，对得上的接着用，对不上的再删
  static Future<void> _discard(File part) async {
    try {
      if (await part.exists()) await part.delete();
    } on FileSystemException catch (e) {
      debugPrint('[Update] 删不掉 ${part.path}：$e');
    }
  }

  Future<void> _receive(
    HttpClient client,
    UpdateAsset asset,
    File part,
    void Function(int received) onProgress,
    bool Function() stopped,
  ) async {
    var from = await part.exists() ? await part.length() : 0;
    if (from > asset.size) from = 0;
    final request = await client.getUrl(Uri.parse(asset.url));
    if (from > 0) request.headers.set(HttpHeaders.rangeHeader, 'bytes=$from-');
    final response = await request.close().timeout(stallTimeout);
    if (response.statusCode == HttpStatus.partialContent) {
      final range = response.headers.value(HttpHeaders.contentRangeHeader);
      if (range?.startsWith('bytes $from-') != true) throw HttpException('Content-Range: $range');
    } else if (response.statusCode == HttpStatus.ok) {
      from = 0; // 服务器不接着给，从头来
    } else if (from > 0 && response.statusCode == HttpStatus.requestedRangeNotSatisfiable) {
      await part.delete();
      return _receive(client, asset, part, onProgress, stopped);
    } else {
      throw HttpException('HTTP ${response.statusCode}');
    }
    final length = response.contentLength;
    if (length >= 0 && from + length != asset.size) throw const UpdateException(UpdateProblem.mismatch);

    final out = await part.open(mode: from > 0 ? FileMode.append : FileMode.write);
    try {
      var received = from;
      onProgress(received);
      await for (final chunk in response.timeout(stallTimeout)) {
        if (stopped()) return;
        received += chunk.length;
        if (received > asset.size) throw const UpdateException(UpdateProblem.mismatch);
        await out.writeFrom(chunk);
        onProgress(received);
      }
      await out.flush();
    } finally {
      await out.close();
    }
    if (await part.length() < asset.size) throw const HttpException('Connection closed');
  }

  /// 大小和校验和都和发布页上的一样
  static Future<bool> isIntact(File file, UpdateAsset asset) async {
    final expected = asset.sha256;
    if (expected == null || !await file.exists() || await file.length() != asset.size) return false;
    final path = file.path;
    return await Isolate.run(() async => (await sha256.bind(File(path).openRead()).first).toString()) == expected;
  }

  static bool _isDiskFull(Object e) =>
      e is FileSystemException && (e.osError?.errorCode == (Platform.isWindows ? 112 : 28));
}
