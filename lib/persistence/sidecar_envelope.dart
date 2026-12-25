import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals;

import '../core/geometry/source_info.dart';
import 'asset_store.dart';
import 'atomic_file.dart';

/// 当前写出的 sidecar schema 版本
const kSidecarVersion = 1;

/// 迁移时需要的上下文。迁移是纯函数（会在 isolate 里跑），读文件的事由调用方先做好
class MigrationContext {
  /// 源图（S0 宽高、方向约定、解码器）。v1 → v2 需要它把归一化坐标换成 C 像素
  final SourceInfo? source;

  /// 旧文件资产表里能读出的栅格（含旁路文件），资产 id → 像素。v1 → v2 重采样
  /// `guideSpace = lensCorrected` 的栅格时要用
  final Map<String, Uint8List> assetPixels;

  const MigrationContext({this.source, this.assetPixels = const {}});
}

/// 迁移链的一步：把 [fromVersion] 版的 JSON 变成 `fromVersion + 1` 版。
/// 必须是纯函数（会在 isolate 里跑），不能读写文件。
abstract class SidecarMigration {
  const SidecarMigration();
  int get fromVersion;
  Map<String, dynamic> migrate(Map<String, dynamic> json, MigrationContext ctx);
}

/// 迁移链。阶段 5a 加入 V1ToV2。
const List<SidecarMigration> sidecarMigrations = [];

/// sidecar 文件外层的解码结果
sealed class EnvelopeDecodeResult {
  const EnvelopeDecodeResult();
}

/// 解码成功，[json] 已经迁移到当前版本
class EnvelopeOk extends EnvelopeDecodeResult {
  final Map<String, dynamic> json;

  /// 文件里记录的版本（缺失按 1）。小于当前版本说明做过迁移，第一次写入前要备份
  final int fileVersion;
  const EnvelopeOk(this.json, this.fileVersion);
}

/// JSON 本身无法解析、顶层不是对象、`version` 不是正整数，或迁移链断了
class EnvelopeCorrupt extends EnvelopeDecodeResult {
  final String message;
  const EnvelopeCorrupt(this.message);
}

/// 由更新的版本写出，本版本读不懂，不能覆盖
class EnvelopeTooNew extends EnvelopeDecodeResult {
  final int version;
  const EnvelopeTooNew(this.version);
}

/// sidecar 外层：版本检测、迁移链、`.bak` 备份、`.corrupt-*` 隔离
class SidecarEnvelope {
  SidecarEnvelope._();

  static EnvelopeDecodeResult decode(
    List<int> bytes, {
    List<SidecarMigration> migrations = sidecarMigrations,
    int currentVersion = kSidecarVersion,
    MigrationContext context = const MigrationContext(),
  }) {
    final parsed = parseRoot(bytes);
    if (parsed is! EnvelopeOk) return parsed;
    final version = parsed.fileVersion;
    if (version > currentVersion) return EnvelopeTooNew(version);

    var json = parsed.json;
    for (var v = version; v < currentVersion; v++) {
      final step = migrations.where((m) => m.fromVersion == v).firstOrNull;
      if (step == null) return EnvelopeCorrupt('缺少 v$v → v${v + 1} 的迁移');
      try {
        json = step.migrate(json, context);
      } catch (e) {
        return EnvelopeCorrupt('v$v → v${v + 1} 迁移失败：$e');
      }
    }
    return EnvelopeOk(json, version);
  }

  /// 只解析外层：JSON、顶层对象、`version`（缺失按 1）。不迁移；返回 [EnvelopeOk]
  /// （json 是文件里的原样内容）或 [EnvelopeCorrupt]
  static EnvelopeDecodeResult parseRoot(List<int> bytes) {
    final Object? root;
    try {
      var text = utf8.decode(bytes);
      // 用记事本「UTF-8 with BOM」另存过的文件
      if (text.startsWith('\uFEFF')) text = text.substring(1);
      root = jsonDecode(text);
    } on FormatException catch (e) {
      return EnvelopeCorrupt('JSON: ${e.message}');
    }
    if (root is! Map<String, dynamic>) {
      return EnvelopeCorrupt('顶层不是对象：${root.runtimeType}');
    }
    final rawVersion = root['version'];
    final int version;
    if (rawVersion == null) {
      version = 1;
    } else if (rawVersion is int && rawVersion >= 1) {
      version = rawVersion;
    } else {
      return EnvelopeCorrupt('version 无效：$rawVersion');
    }
    return EnvelopeOk(root, version);
  }

  /// 迁移前的原文件备份：`<sidecar>.v<N>.bak`，第 [n] 份（从 2 起）是 `<sidecar>.v<N>-<n>.bak`
  static String backupPath(String sidecarPath, int version, [int n = 1]) =>
      '$sidecarPath.v$version${n == 1 ? '' : '-$n'}.bak';

  /// 读不出来的原文件改名后的位置：`<sidecar>.corrupt-<yyyyMMdd-HHmmss>`
  static String corruptPath(String sidecarPath, DateTime now) {
    String two(int n) => n.toString().padLeft(2, '0');
    final ts =
        '${now.year}${two(now.month)}${two(now.day)}-'
        '${two(now.hour)}${two(now.minute)}${two(now.second)}';
    return '$sidecarPath.corrupt-$ts';
  }

  /// 覆盖或者删掉迁移前的原文件之前，把它复制成 `.v<N>.bak`。已有的备份从不覆盖：内容相同就不再备份，
  /// 不同（照片的编辑文件换过一份）、或者读不出来就用下一个名字
  static Future<void> backupOnce(String sidecarPath, int version) async {
    final bytes = await AtomicFile.readBytes(sidecarPath);
    for (var n = 1; ; n++) {
      final bak = backupPath(sidecarPath, version, n);
      if (await FileSystemEntity.type(bak) == FileSystemEntityType.notFound) {
        return AtomicFile.writeBytes(bak, bytes);
      }
      if (await _hasBytes(bak, bytes)) return;
    }
  }

  static Future<bool> _hasBytes(String path, List<int> bytes) async {
    try {
      return await File(path).exists() && listEquals(await AtomicFile.readBytes(path), bytes);
    } on FileSystemException {
      return false;
    }
  }

  /// [quarantine]，并把选区栅格的旁路目录改成同样的后缀一起保留（否则下一次保存会把它们
  /// 当成没人引用的文件清掉）。返回 JSON 的新路径
  static Future<String> quarantineWithAssets(String sidecarPath, DateTime now) async {
    final movedTo = await quarantine(sidecarPath, now);
    final assets = Directory(AssetStore(sidecarPath).dirPath);
    if (await assets.exists()) {
      await assets.rename('${assets.path}${movedTo.substring(sidecarPath.length)}');
    }
    return movedTo;
  }

  /// 把读不出来的原文件改名为 `.corrupt-<时间戳>`，返回新路径。同一秒内重名时加序号。
  static Future<String> quarantine(String sidecarPath, DateTime now) async {
    final base = corruptPath(sidecarPath, now);
    var target = base;
    for (var i = 1; await File(target).exists(); i++) {
      target = '$base-$i';
    }
    await AtomicFile.rename(sidecarPath, target);
    return target;
  }
}
