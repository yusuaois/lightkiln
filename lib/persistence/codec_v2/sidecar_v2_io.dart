import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import '../../core/document/document.dart';
import '../asset_store.dart';
import '../atomic_file.dart';
import '../migrations/v1_to_v2.dart';
import '../sidecar_envelope.dart';
import '../sidecar_io_types.dart';
import 'sidecar_v2.dart';

/// v2 的迁移链（v1 的 `SidecarService` 不迁移，仍然只认 v1）
const List<SidecarMigration> sidecarV2Migrations = [V1ToV2()];

/// 读 v2 sidecar 的结果
sealed class SidecarV2Read {
  const SidecarV2Read();
}

/// 没有 sidecar（[SidecarFingerprint.absent]）
final class SidecarV2Absent extends SidecarV2Read {
  const SidecarV2Absent();
}

final class SidecarV2Loaded extends SidecarV2Read {
  final SidecarV2 file;

  /// 读到的字节的指纹：之后的写入必须带着它（§3.5.9）
  final SidecarFingerprint fingerprint;

  /// 文件里的版本。小于 2 说明在内存里迁移过：第一次写入前备份成 `.v<N>.bak`
  final int fileVersion;

  /// sidecar 记录的 S0 尺寸与这次解码的源图不符（Q8：5c 起只读打开，提供「按比例重映射」）
  final bool sourceMismatch;

  /// 读不懂、变成占位的项（路径 + 原因）
  final List<String> unknowns;

  const SidecarV2Loaded(
    this.file,
    this.fingerprint,
    this.fileVersion, {
    this.sourceMismatch = false,
    this.unknowns = const [],
  });

  bool get migrated => fileVersion < kSidecarV2Version;
}

/// 整份读不出来：原文件不会被写入覆盖，也不会被删除
final class SidecarV2Failed extends SidecarV2Read {
  final SidecarReadFailure failure;
  final String detail;

  /// 读到了字节、内容读不懂时才有（放弃它时只改名这一份）
  final SidecarFingerprint? fingerprint;

  const SidecarV2Failed(this.failure, this.detail, {this.fingerprint});

  bool get canDiscard => failure.canDiscard && fingerprint != null;
}

/// v2 sidecar 的读写（阶段 5a：只有测试在用，5c 接入 `SidecarSyncNotifier`）。
///
/// 与 v1（`SidecarService`，§3.5.9 的修复）保持同样的保证：
/// - 读取返回指纹（文件字节的 sha256）；读失败时区分暂时读不出（不给指纹）和内容读不懂（给指纹，
///   可以放弃）；
/// - 写入前在 isolate 里重新读磁盘：与调用方读到时（或上一次写出）的指纹不一致就不写也不删
///   （[SidecarWriteConflict]）；
/// - 读不出来的原文件不会被覆盖，也不会被删除：全默认请求跳过；有内容要写时先改名为
///   `.corrupt-<时间戳>`（资产目录一起改名）；更新版本写出的文件拒绝写；
/// - 全默认时才删除 sidecar，而且原来就没有 sidecar 时什么都不动；
/// - 迁移过的文件第一次覆盖或者删掉之前备份成 `.v<N>.bak`（已有的备份从不覆盖）；
/// - 编码、解码、迁移都在 isolate 里；JSON 原子写，资产先写、清理在 JSON 写成功之后
abstract final class SidecarV2Io {
  static String sidecarPath(String rawPath) => '$rawPath.e4pix.json';

  /// 读 sidecar。[source] 是这次解码的源图（v1 迁移要用它的 S0 尺寸；Q8 的尺寸核对）
  static Future<SidecarV2Read> read(
    String rawPath, {
    required SourceInfo source,
  }) async {
    final path = sidecarPath(rawPath);
    final List<int>? bytes;
    try {
      bytes = await _readFile(path);
    } catch (e) {
      return SidecarV2Failed(SidecarReadFailure.unreadable, '$e');
    }
    if (bytes == null) return const SidecarV2Absent();
    try {
      return await Isolate.run(() => decodeBytes(path, bytes!, source));
    } catch (e) {
      return SidecarV2Failed(
        SidecarReadFailure.invalidContent,
        '$e',
        fingerprint: SidecarFingerprint.ofBytes(bytes),
      );
    }
  }

  /// 磁盘上的 sidecar；没有这个文件时返回 null。盘拔掉了、网络路径连不上，系统报的也是「找不到」，那不是文件
  /// 被删了：它所在的文件夹在读的前后都在才算没有，不在的照样抛错。只看一次不够：盘可能在读和看之间接回来
  static Future<List<int>?> _readFile(String path) async {
    final folder = File(path).parent;
    for (var present = false; ; present = true) {
      try {
        return await AtomicFile.readBytes(path);
      } on PathNotFoundException {
        if (!await folder.exists()) rethrow;
        if (present) return null;
      }
    }
  }

  /// 字节 → 文件模型（含迁移、资产解析）。[path] 是 sidecar 的路径（旁路资产目录相对它）
  static Future<SidecarV2Read> decodeBytes(
    String path,
    List<int> bytes,
    SourceInfo source,
  ) async {
    final fingerprint = SidecarFingerprint.ofBytes(bytes);
    SidecarV2Failed failed(SidecarReadFailure f, String detail) =>
        SidecarV2Failed(f, detail, fingerprint: fingerprint);

    switch (SidecarEnvelope.parseRoot(bytes)) {
      case EnvelopeCorrupt(:final message):
        return failed(SidecarReadFailure.corrupt, message);
      case EnvelopeTooNew(:final version):
        return failed(SidecarReadFailure.newerVersion, 'v$version');
      case EnvelopeOk(:final json, :final fileVersion):
        if (fileVersion > kSidecarV2Version) {
          return failed(
            SidecarReadFailure.newerVersion,
            '文件版本 v$fileVersion，本版本只认识到 v$kSidecarV2Version',
          );
        }
        final store = AssetStore(path);
        try {
          var j = json;
          for (var v = fileVersion; v < kSidecarV2Version; v++) {
            final step = sidecarV2Migrations.firstWhere((m) => m.fromVersion == v);
            final pixels = await store.load(j['assets']);
            j = step.migrate(
              j,
              MigrationContext(source: source, assetPixels: pixels),
            );
          }
          final pixels = await store.load(j['assets']);
          final unknowns = <String>[];
          final file = SidecarV2Codec.decode(j, pixels: pixels, unknowns: unknowns);
          return SidecarV2Loaded(
            file,
            fingerprint,
            fileVersion,
            sourceMismatch: !file.document.source.sameGrid(source),
            unknowns: unknowns,
          );
        } catch (e) {
          return failed(SidecarReadFailure.invalidContent, '$e');
        }
    }
  }

  /// 写 sidecar。磁盘上的文件必须与 [expected]（读到时的指纹，或上一次写入返回的指纹）一致，
  /// 否则返回 [SidecarWriteConflict]，不写也不删。[file] 应当由读到的文件 `copyWith` 而来
  /// （带着读不懂的顶层键和资产条目）。全默认时删除 sidecar
  static Future<SidecarWriteResult> write(
    String rawPath,
    SidecarV2 file, {
    required SidecarFingerprint expected,
    RawJson? writer,
  }) async {
    final path = sidecarPath(rawPath);
    final w = writer ?? sidecarWriter();
    try {
      return await Isolate.run(() => _writeInIsolate(path, file, expected, w));
    } catch (e) {
      return SidecarWriteFailed('$e');
    }
  }

  static Future<SidecarWriteResult> _writeInIsolate(
    String path,
    SidecarV2 file,
    SidecarFingerprint expected,
    RawJson writer,
  ) async {
    try {
      // 1. 现有文件：必须还是调用方读到（或上次写出）的那一份
      final oldBytes = await _readFile(path);
      final found = oldBytes == null
          ? SidecarFingerprint.absent
          : SidecarFingerprint.ofBytes(oldBytes);
      if (found != expected) return SidecarWriteConflict(found);

      // 2. 原文件读不出来：不覆盖、不删除
      final old = oldBytes == null
          ? null
          : await decodeBytes(path, oldBytes, file.document.source);
      String? quarantinedTo;
      var oldVersion = kSidecarV2Version;
      switch (old) {
        case SidecarV2Failed(:final failure, :final detail):
          if (file.isDefault) {
            return SidecarWriteSkipped('原文件读不出（${failure.name}），没有要保存的内容，原文件保留');
          }
          if (failure == SidecarReadFailure.newerVersion) {
            return SidecarWriteFailed('sidecar 由更新的版本写出（$detail），不覆盖');
          }
          quarantinedTo = await SidecarEnvelope.quarantineWithAssets(path, DateTime.now());
        case SidecarV2Loaded(:final fileVersion):
          oldVersion = fileVersion;
        case SidecarV2Absent() || null:
          break;
      }

      final store = AssetStore(path);

      // 3. 迁移过的文件第一次覆盖或者删掉之前备份
      if (old is SidecarV2Loaded && oldVersion < kSidecarV2Version) {
        await SidecarEnvelope.backupOnce(path, oldVersion);
      }

      // 4. 全默认：删除 sidecar 和资产。原来就没有 sidecar 时什么都不动
      if (file.isDefault && quarantinedTo == null) {
        if (oldBytes == null) return const SidecarDeleted();
        await File(path).delete();
        await _cleanup(store, const {});
        return const SidecarDeleted();
      }

      // 5. 编码；栅格 → 资产（旁路文件在 JSON 之前写）
      final (docJson, assets) = SidecarV2Codec.encodeDocument(file);
      final table = await store.store(assets, carried: file.carriedAssets.cast());
      final json = SidecarV2Codec.assemble(file, docJson, table, writer: writer);

      // 6. 写 JSON，成功后清理不再引用的资产文件
      final bytes = SidecarV2Codec.toBytes(json);
      await AtomicFile.writeBytes(path, bytes);
      await _cleanup(store, {
        for (final e in table.entries)
          if (e.value is Map && (e.value as Map).containsKey('file')) e.key,
      });
      return SidecarWritten(
        SidecarFingerprint.ofBytes(bytes),
        quarantinedTo: quarantinedTo,
      );
    } on FileSystemException catch (e) {
      return sidecarWriteFailureOf(e);
    } catch (e) {
      return SidecarWriteFailed('$e');
    }
  }

  /// 清理 [keep] 以外的资产文件。清理不掉的只是孤儿文件，不影响数据；编辑文件已经写好或删掉了，不能算写失败
  static Future<void> _cleanup(AssetStore store, Set<String> keep) async {
    try {
      await store.cleanup(keep);
    } catch (_) {}
  }

  /// 放弃读不懂的 sidecar（[SidecarV2Failed.canDiscard]）：原文件改名为 `.corrupt-<时间戳>`
  /// 保留（资产目录一起改名），之后这张图按「没有 sidecar」保存。磁盘上的文件必须还是读失败时
  /// 的那一份（[expected]），否则返回 [SidecarWriteConflict]，什么都不动
  static Future<SidecarWriteResult> discardUnreadable(
    String rawPath, {
    required SidecarFingerprint expected,
  }) async {
    final path = sidecarPath(rawPath);
    try {
      final bytes = await _readFile(path);
      final found = bytes == null ? SidecarFingerprint.absent : SidecarFingerprint.ofBytes(bytes);
      if (found != expected) return SidecarWriteConflict(found);
      return SidecarDiscarded(
        await SidecarEnvelope.quarantineWithAssets(path, DateTime.now()),
      );
    } on FileSystemException catch (e) {
      return sidecarWriteFailureOf(e);
    } catch (e) {
      return SidecarWriteFailed('$e');
    }
  }

  /// 测试用：在内存里把 [file] 编码成字节（资产全部嵌入）
  static Uint8List encodeEmbeddedBytes(SidecarV2 file, {RawJson? writer}) =>
      SidecarV2Codec.toBytes(SidecarV2Codec.encodeEmbedded(file, writer: writer));
}
