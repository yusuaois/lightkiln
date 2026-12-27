import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:lightkiln/services/app/update_download.dart';
import 'package:lightkiln/services/app/update_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../helpers/log_lines.dart';

/// A file that another program has open: it can be read and written, but not deleted.
class _HeldFile implements File {
  _HeldFile(this._file);
  final File _file;

  @override
  String get path => _file.path;
  @override
  Future<bool> exists() => _file.exists();
  @override
  Future<int> length() => _file.length();
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) => _file.open(mode: mode);
  @override
  Future<File> rename(String newPath) => _file.rename(newPath);
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async =>
      throw FileSystemException('Cannot delete file', path, const OSError('Used by another process', 32));
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _HeldParts extends IOOverrides {
  @override
  File createFile(String path) => path.endsWith('.part') ? _HeldFile(super.createFile(path)) : super.createFile(path);
}

void main() {
  late Directory dir;
  late HttpServer server;
  late Uint8List bytes;

  /// The range of each request. [answer] replaces the default answer.
  late List<String?> ranges;
  Future<void> Function(HttpRequest)? answer;

  UpdateAsset asset({String? digest, int? size}) => UpdateAsset(
    name: 'lightkiln_v3.0.1_Windows_Setup.exe',
    url: 'http://127.0.0.1:${server.port}/setup.exe',
    size: size ?? bytes.length,
    sha256: digest ?? sha256.convert(bytes).toString(),
  );

  List<String> files() => [if (dir.existsSync()) ...dir.listSync().map((f) => p.basename(f.path))]..sort();

  final never = Completer<void>().future;

  Future<File?> download(UpdateAsset a, {Future<void>? cancelled, void Function(int)? onProgress}) =>
      UpdateDownloader(dir).download(a, onProgress: onProgress ?? (_) {}, cancelled: cancelled ?? never);

  Matcher failsWith(UpdateProblem problem) =>
      throwsA(isA<UpdateException>().having((e) => e.problem, 'problem', problem));

  /// Sends only half and disconnects.
  Future<void> half(HttpRequest request) async {
    request.response.contentLength = bytes.length;
    final socket = await request.response.detachSocket();
    socket.add(bytes.sublist(0, bytes.length ~/ 2));
    await socket.flush();
    socket.destroy();
  }

  setUp(() async {
    dir = Directory(p.join(Directory.systemTemp.createTempSync('lightkiln_update_').path, '更新 1'));
    final random = Random(1);
    bytes = Uint8List.fromList(List.generate(3 << 20, (_) => random.nextInt(256)));
    ranges = [];
    answer = null;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final range = request.headers.value(HttpHeaders.rangeHeader);
      ranges.add(range);
      if (answer != null) return answer!(request);
      final from = range == null ? 0 : int.parse(RegExp(r'^bytes=(\d+)-$').firstMatch(range)!.group(1)!);
      final response = request.response;
      if (range != null) {
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $from-${bytes.length - 1}/${bytes.length}');
      }
      response.contentLength = bytes.length - from;
      response.add(bytes.sublist(from));
      await response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
    dir.parent.deleteSync(recursive: true);
  });

  test('downloads and verifies; a finished download is not repeated', () async {
    final seen = <int>[];
    final file = await download(asset(), onProgress: seen.add);
    expect(file!.readAsBytesSync(), bytes);
    expect(seen.first, 0);
    expect(seen.last, bytes.length);
    expect((await download(asset()))!.path, file.path);
    expect(ranges, hasLength(1));
    expect(files(), ['lightkiln_v3.0.1_Windows_Setup.exe']);
  });

  test('an interrupted download continues', () async {
    answer = half;
    await expectLater(download(asset()), failsWith(UpdateProblem.download));
    final got = File(p.join(dir.path, files().single)).lengthSync();
    expect(got, greaterThan(0));

    answer = null;
    final seen = <int>[];
    expect((await download(asset(), onProgress: seen.add))!.readAsBytesSync(), bytes);
    expect(ranges.last, 'bytes=$got-');
    expect(seen.first, got);
    expect(files(), ['lightkiln_v3.0.1_Windows_Setup.exe']);
  });

  test('the log has the time of each stage and how far a broken download got', () async {
    answer = half;
    final broken = await logLines(() => expectLater(download(asset()), throwsA(anything)));
    answer = null;
    final whole = await logLines(() => download(asset()));
    answer = (request) async {
      request.response.contentLength = 20;
      request.response.write('<html>Sign in</html>');
      await request.response.close();
    };
    final page = await logLines(() => expectLater(download(asset(digest: '1' * 64)), throwsA(anything)));

    const name = r'\[Update\] download';
    expect([...broken, ...whole, ...page], [
      matches('^$name started: lightkiln_v3.0.1_Windows_Setup.exe, 3.1 MB, '),
      matches('^$name failed in receive, 1\\.\\d MB received after .*connect \\d+ ms, receive .*Connection closed'),
      matches('^$name started: '),
      matches('^$name done in .*connect \\d+ ms, receive from 1\\.\\d MB \\d+ ms, verify \\d+ ms'),
      matches('^$name started: '),
      matches('^$name failed in receive after .*mismatch, the server sends 20 B'),
    ]);
  });

  test('the server cannot continue: starts again', () async {
    answer = half;
    await expectLater(download(asset()), failsWith(UpdateProblem.download));
    for (final status in [HttpStatus.ok, HttpStatus.requestedRangeNotSatisfiable]) {
      answer = (request) async {
        final again = request.headers.value(HttpHeaders.rangeHeader) != null;
        request.response.statusCode = again ? status : HttpStatus.ok;
        if (request.response.statusCode == HttpStatus.ok) request.response.add(bytes);
        await request.response.close();
      };
      final file = await download(asset());
      expect(file!.readAsBytesSync(), bytes);
      await file.delete();
      answer = half;
      await expectLater(download(asset()), failsWith(UpdateProblem.download));
    }
  });

  test('size or checksum does not match: nothing is kept', () async {
    for (final wrong in [asset(digest: '0' * 64), asset(size: bytes.length - 1), asset(size: bytes.length + 1)]) {
      await expectLater(download(wrong), failsWith(UpdateProblem.mismatch));
      expect(files(), isEmpty);
    }
    // The server gives no length and keeps sending.
    answer = (request) async {
      request.response.add(bytes);
      request.response.add(bytes);
      await request.response.close().catchError((_) {});
    };
    await expectLater(download(asset()), failsWith(UpdateProblem.mismatch));
    expect(files(), isEmpty);
  });

  test('cancel: stops and deletes the partial download', () async {
    final gate = Completer<void>();
    answer = (request) async {
      request.response.contentLength = bytes.length;
      request.response.add(bytes.sublist(0, 1 << 20));
      await request.response.flush();
      await gate.future;
    };
    final cancel = Completer<void>();
    final result = download(
      asset(),
      cancelled: cancel.future,
      onProgress: (n) {
        if (n > 0 && !cancel.isCompleted) cancel.complete();
      },
    );
    expect(await result, isNull);
    expect(files(), isEmpty);
    gate.complete();
  });

  test('a partial download that another program has open cannot be deleted: a mismatch is still reported, and a cancel still stops', () async {
    Future<T> held<T>(Future<T> Function() body) => IOOverrides.runWithIOOverrides(body, _HeldParts());

    await expectLater(held(() => download(asset(digest: '0' * 64))), failsWith(UpdateProblem.mismatch));
    expect(files(), hasLength(1));
    dir.deleteSync(recursive: true);

    final gate = Completer<void>();
    answer = (request) async {
      request.response.contentLength = bytes.length;
      request.response.add(bytes.sublist(0, 1 << 20));
      await request.response.flush();
      await gate.future;
    };
    final cancel = Completer<void>();
    final result = held(
      () => download(
        asset(),
        cancelled: cancel.future,
        onProgress: (n) {
          if (n > 0 && !cancel.isCompleted) cancel.complete();
        },
      ),
    );
    expect(await result, isNull);
    gate.complete();

    // What is left of it can still be continued.
    answer = null;
    expect(await download(asset()), isNotNull);
    expect(files(), ['lightkiln_v3.0.1_Windows_Setup.exe']);
  });

  test('server error, no connection', () async {
    answer = (request) async {
      request.response.statusCode = HttpStatus.forbidden;
      await request.response.close();
    };
    await expectLater(download(asset()), failsWith(UpdateProblem.download));
    final gone = asset();
    await server.close(force: true);
    await expectLater(download(gone), failsWith(UpdateProblem.download));
  });

  test('changed after the download, or a release without checksum: does not count', () async {
    final file = (await download(asset()))!;
    expect(await UpdateDownloader.isIntact(file, asset()), isTrue);
    file.writeAsBytesSync([...bytes.sublist(1), 0]);
    expect(await UpdateDownloader.isIntact(file, asset()), isFalse);
    final plain = UpdateAsset(name: asset().name, url: asset().url, size: bytes.length);
    expect(await UpdateDownloader.isIntact(file, plain), isFalse);
  });

  test('keeps only the files of this version', () async {
    await download(asset());
    File(p.join(dir.path, 'lightkiln_v3.0.0_Windows_Setup.exe')).writeAsBytesSync([1]);
    File(p.join(dir.path, 'lightkiln_v3.0.0_Windows_Setup.exe.01234567.part')).writeAsBytesSync([1]);
    await UpdateDownloader(dir).keepOnly(asset());
    expect(files(), ['lightkiln_v3.0.1_Windows_Setup.exe']);
    await UpdateDownloader(dir).keepOnly(null);
    expect(files(), isEmpty);
  });
}
