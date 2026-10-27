import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';

import '../../brushes/brush_manifest.dart';
import '../../brushes/shared/stamp/stamp_mark.dart';
import '../../core/models/adjustment_params.dart';
import '../../core/models/mask_shape.dart';
import '../../core/models/tethered_shot.dart';
import '../../persistence/asset_store.dart';
import '../../persistence/atomic_file.dart';
import '../../persistence/sidecar_envelope.dart';
import '../../persistence/tolerant_json.dart';

/// 每张 RAW 旁的编辑 sidecar：rawpath.e4pix.json
///
/// - 读取逐项容错：读不懂的局部调整、蒙版、marks 变成占位，原样写回；只有整份
///   读不出来时（JSON 损坏、版本更新、已知字段结构不对）才返回读失败。
/// - 写入前重新读一次现有文件：读不出来的原文件不会被覆盖，也不会被删除；
///   有实际内容要写时先改名为 `.corrupt-<时间戳>`。现有文件里不认识的顶层键和
///   params 键写回原位置。
/// - SAM / 智能选区的栅格存为 PNG 资产（[AssetStore]），JSON 原子写（[AtomicFile]）。
/// - 编码、解码都在 isolate 里做。同一路径不能并发写（由 SidecarWriter 保证）。
class SidecarService {
  SidecarService._();

  static const _ext = '.e4pix.json';

  /// 当前版本认识的顶层键，其余的写回时原样保留
  static const _knownTopKeys = {
    'version',
    'params',
    'rating',
    'flag',
    'savedAt',
    'assets',
  };

  static String sidecarPath(String rawPath) => '$rawPath$_ext';

  static final _notices = StreamController<SidecarNotice>.broadcast();

  /// 需要告诉用户的读写问题（读不出、写失败、原文件被改名）
  static Stream<SidecarNotice> get notices => _notices.stream;

  /// 同一路径连续的相同写入失败只提示一次，写成功后清除
  static final _lastWriteFailure = <String, String>{};

  /// 读取 sidecar。文件不存在返回 null；整份读不出来时返回 [SidecarData.failed]
  /// （params 等为默认值，原文件不会被写入覆盖）
  static Future<SidecarData?> read(String rawPath) async {
    final path = sidecarPath(rawPath);
    final List<int> bytes;
    try {
      bytes = await AtomicFile.readBytes(path);
    } on PathNotFoundException {
      return null;
    } catch (e) {
      return _readFailed(rawPath, SidecarReadFailure.unreadable, '$e');
    }

    final _Decoded decoded;
    try {
      decoded = await Isolate.run(() => _decodeForRead(path, bytes));
    } catch (e) {
      return _readFailed(rawPath, SidecarReadFailure.invalidContent, '$e');
    }
    switch (decoded) {
      case _DecodeFailed(:final failure, :final detail):
        return _readFailed(rawPath, failure, detail);
      case _DecodeOk(:final data, :final missingAssets):
        if (missingAssets.isNotEmpty) {
          debugPrint(
            '[Sidecar] $rawPath: 选区数据缺失（资产 $missingAssets 读不出），引用原样保留',
          );
        }
        return data;
    }
  }

  static SidecarData _readFailed(
    String rawPath,
    SidecarReadFailure failure,
    String detail,
  ) {
    debugPrint('[Sidecar] 读取失败 $rawPath（${failure.name}）：$detail；原文件不会被覆盖');
    _notices.add(SidecarReadFailedNotice(rawPath, failure, detail));
    return SidecarData.failed(failure, detail);
  }

  /// 写 sidecar。全部是默认值时删除 sidecar（现有文件里有本版本不认识的内容时
  /// 仍然写入）。失败时返回 [SidecarWriteFailed] 并发出提示，不会静默。
  static Future<SidecarWriteResult> write(
    String rawPath, {
    required AdjustmentParams params,
    required int rating,
    required ShotFlag flag,
  }) async {
    final path = sidecarPath(rawPath);
    final now = DateTime.now();
    SidecarWriteResult result;
    try {
      result = await Isolate.run(
        () => _writeInIsolate(path, params, rating, flag, now),
      );
    } catch (e) {
      result = SidecarWriteFailed('$e');
    }
    _report(rawPath, result);
    return result;
  }

  static void _report(String rawPath, SidecarWriteResult result) {
    switch (result) {
      case SidecarWriteFailed(:final message):
        debugPrint('[Sidecar] 写入失败 $rawPath：$message');
        if (_lastWriteFailure[rawPath] != message) {
          _lastWriteFailure[rawPath] = message;
          _notices.add(SidecarWriteFailedNotice(rawPath, result));
        }
      case SidecarWriteSkipped(:final reason):
        debugPrint('[Sidecar] 跳过写入 $rawPath：$reason');
      case SidecarWritten(:final quarantinedTo):
        _lastWriteFailure.remove(rawPath);
        if (quarantinedTo != null) {
          debugPrint('[Sidecar] $rawPath 的原文件读不出，已改名为 $quarantinedTo');
          _notices.add(SidecarQuarantinedNotice(rawPath, quarantinedTo));
        }
      case SidecarDeleted():
        _lastWriteFailure.remove(rawPath);
    }
  }

  // ── isolate 内 ──

  static Future<_Decoded> _decodeForRead(String path, List<int> bytes) async {
    final decoded = _decode(bytes);
    if (decoded is! _DecodeOk) return decoded;

    final refs = <String>{};
    for (final l in decoded.data.params.locals) {
      final m = l.mask;
      if (m is BrushMask && m.unresolvedBase != null) {
        refs.addAll(collectAssetRefs(m.unresolvedBase!.value));
      }
    }
    if (refs.isEmpty) return decoded;

    final pixels = await AssetStore(path).load(decoded.json['assets']);
    final params = decoded.data.params;
    final locals = [
      for (final l in params.locals)
        if (l.mask case final BrushMask m when m.unresolvedBase != null)
          l.copyWith(mask: m.resolveBase((id) => pixels[id]))
        else
          l,
    ];
    final missing = refs.where((id) => !pixels.containsKey(id)).toList();
    return _DecodeOk(
      decoded.json,
      decoded.fileVersion,
      SidecarData(
        params: params.copyWith(locals: locals),
        rating: decoded.data.rating,
        flag: decoded.data.flag,
      ),
      missingAssets: missing,
    );
  }

  /// bytes → 模型。读取和写入（检查现有文件）共用同一个判断标准
  static _Decoded _decode(List<int> bytes) {
    switch (SidecarEnvelope.decode(bytes)) {
      case EnvelopeCorrupt(:final message):
        return _DecodeFailed(SidecarReadFailure.corrupt, message);
      case EnvelopeTooNew(:final version):
        return _DecodeFailed(
          SidecarReadFailure.newerVersion,
          '文件版本 v$version，本版本只认识到 v$kSidecarVersion',
        );
      case EnvelopeOk(:final json, :final fileVersion):
        try {
          final paramsJson = json['params'];
          final AdjustmentParams params;
          if (paramsJson == null) {
            params = AdjustmentParams.neutral;
          } else {
            final p = paramsJson as Map<String, dynamic>;
            final (known, unknown) = _parseBrushMarks(p['brushMarks']);
            params = AdjustmentParams.fromJson(
              p,
              brushMarks: known,
              unknownBrushMarks: unknown,
            );
          }
          final rating = (json['rating'] as num?)?.toInt() ?? 0;
          final flag = _flagFromString(json['flag'] as String?);
          return _DecodeOk(
            json,
            fileVersion,
            SidecarData(params: params, rating: rating, flag: flag),
          );
        } catch (e) {
          return _DecodeFailed(SidecarReadFailure.invalidContent, '$e');
        }
    }
  }

  /// 逐个 mark 容错：未知画笔 id 的整个列表、已知画笔里解析失败的单个 mark
  /// 都放进第二个 map，原样写回
  static (Map<String, List<StampMark>>, Map<String, List<UnknownJson>>)
  _parseBrushMarks(Object? raw) {
    final known = <String, List<StampMark>>{};
    final unknown = <String, List<UnknownJson>>{};
    if (raw == null) return (known, unknown);
    if (raw is! Map) throw FormatException('brushMarks 应为对象：$raw');
    for (final entry in raw.entries) {
      final id = entry.key as String;
      final list = entry.value;
      if (list is! List) throw FormatException('brushMarks.$id 应为列表');
      if (list.isEmpty) continue;
      final parse = manifestForId(id)?.marksFromJson;
      for (final item in list) {
        try {
          if (parse == null) throw FormatException('未知画笔 $id');
          final marks = parse([item as Map<String, dynamic>]);
          (known[id] ??= []).addAll(marks);
        } catch (e) {
          (unknown[id] ??= []).add(UnknownJson(item, reason: '$e'));
        }
      }
    }
    return (known, unknown);
  }

  static Future<SidecarWriteResult> _writeInIsolate(
    String path,
    AdjustmentParams params,
    int rating,
    ShotFlag flag,
    DateTime now,
  ) async {
    try {
      // 1. 现有文件
      List<int>? oldBytes;
      try {
        oldBytes = await AtomicFile.readBytes(path);
      } on PathNotFoundException {
        oldBytes = null;
      }
      var old = oldBytes == null ? null : _decode(oldBytes);

      final isDefault =
          params == AdjustmentParams.neutral &&
          rating == 0 &&
          flag == ShotFlag.none;

      // 2. 原文件读不出来：不覆盖、不删除
      String? quarantinedTo;
      if (old case _DecodeFailed(:final failure, :final detail)) {
        if (isDefault) {
          return SidecarWriteSkipped('原文件读不出（${failure.name}），没有要保存的内容，原文件保留');
        }
        if (failure == SidecarReadFailure.newerVersion) {
          return SidecarWriteFailed('sidecar 由更新的版本写出（$detail），不覆盖');
        }
        quarantinedTo = await SidecarEnvelope.quarantine(path, now);
        old = null;
      }
      final oldOk = old as _DecodeOk?;

      // 3. 不认识的顶层键、params 键
      final paramsJson = params.toJson();
      final topExtras = oldOk == null
          ? const <String, dynamic>{}
          : extraKeys(oldOk.json, _knownTopKeys);
      final oldParams = oldOk?.json['params'];
      final paramsExtras = oldParams is Map<String, dynamic>
          ? extraKeys(oldParams, paramsJson.keys)
          : const <String, dynamic>{};

      final store = AssetStore(path);

      // 4. 全默认：删除 sidecar 和资产
      if (isDefault && topExtras.isEmpty && paramsExtras.isEmpty) {
        if (oldBytes != null) await File(path).delete();
        await store.cleanup(const {});
        return const SidecarDeleted();
      }

      // 5. 栅格 → 资产
      paramsJson.addAll(paramsExtras);
      final localsJson = paramsJson['locals'] as List;
      final assets = <String, MaskAsset>{};
      for (var i = 0; i < params.locals.length; i++) {
        final m = params.locals[i].mask;
        if (m is! BrushMask || m.baseRaster == null) continue;
        final asset = MaskAsset(m.baseRaster!, m.baseW, m.baseH);
        assets[asset.id] = asset;
        final maskJson = (localsJson[i] as Map)['mask'] as Map;
        (maskJson['base'] as Map)['asset'] = asset.id;
      }
      final refs = collectAssetRefs(paramsJson)
        ..addAll(collectAssetRefs(topExtras));
      final oldTable = oldOk?.json['assets'];
      final carried = <String, dynamic>{
        if (oldTable is Map)
          for (final e in oldTable.entries)
            if (refs.contains(e.key) && !assets.containsKey(e.key))
              e.key as String: e.value,
      };
      final assetTable = await store.store(assets, carried: carried);

      final json = <String, dynamic>{
        'version': kSidecarVersion,
        'params': paramsJson,
        'rating': rating,
        'flag': _flagToString(flag),
        'savedAt': now.toIso8601String(),
        if (assetTable.isNotEmpty) 'assets': assetTable,
        ...topExtras,
      };

      // 6. 迁移过的文件第一次写入前备份
      if (oldOk != null && oldOk.fileVersion < kSidecarVersion) {
        await SidecarEnvelope.backupOnce(path, oldOk.fileVersion);
      }

      // 7. 写 JSON，成功后清理不再引用的资产文件
      await AtomicFile.writeBytes(path, utf8.encode(jsonEncode(json)));
      try {
        await store.cleanup({
          for (final e in assetTable.entries)
            if (e.value is Map && (e.value as Map).containsKey('file')) e.key,
        });
      } catch (e) {
        debugPrint('[Sidecar] 清理资产失败 $path：$e');
      }
      return SidecarWritten(quarantinedTo: quarantinedTo);
    } on FileSystemException catch (e) {
      // 不带 e.path：tmp 文件名是随机的，消息要稳定才能去重提示
      final os = e.osError;
      return SidecarWriteFailed(
        os == null
            ? e.message
            : '${e.message}: ${os.message.trim()} (${os.errorCode})',
        osErrorCode: os?.errorCode,
      );
    } catch (e) {
      return SidecarWriteFailed('$e');
    }
  }

  static String _flagToString(ShotFlag f) => switch (f) {
    ShotFlag.pick => 'pick',
    ShotFlag.reject => 'reject',
    ShotFlag.none => 'none',
  };
  static ShotFlag _flagFromString(String? s) => switch (s) {
    'pick' => ShotFlag.pick,
    'reject' => ShotFlag.reject,
    _ => ShotFlag.none,
  };
}

/// 整份 sidecar 读不出来的原因
enum SidecarReadFailure {
  /// 文件存在但打不开（权限、被占用）
  unreadable,

  /// JSON 本身无法解析
  corrupt,

  /// 由更新的版本写出
  newerVersion,

  /// JSON 能解析，但已知字段的结构或类型不对
  invalidContent,
}

class SidecarData {
  final AdjustmentParams params;
  final int rating;
  final ShotFlag flag;

  /// 非 null 表示整份文件读不出来：params 等为默认值，原文件不会被覆盖
  final SidecarReadFailure? failure;
  final String? failureDetail;

  const SidecarData({
    required this.params,
    required this.rating,
    required this.flag,
  }) : failure = null,
       failureDetail = null;

  const SidecarData.failed(SidecarReadFailure this.failure, this.failureDetail)
    : params = AdjustmentParams.neutral,
      rating = 0,
      flag = ShotFlag.none;

  bool get readFailed => failure != null;
}

sealed class SidecarWriteResult {
  const SidecarWriteResult();
}

class SidecarWritten extends SidecarWriteResult {
  /// 原文件读不出、被改名到的位置（`.corrupt-<时间戳>`）；没有改名时为 null
  final String? quarantinedTo;
  const SidecarWritten({this.quarantinedTo});
}

/// 全是默认值，sidecar 已删除
class SidecarDeleted extends SidecarWriteResult {
  const SidecarDeleted();
}

/// 没有写，也没有要保存的内容（原文件读不出且请求是全默认值）
class SidecarWriteSkipped extends SidecarWriteResult {
  final String reason;
  const SidecarWriteSkipped(this.reason);
}

/// 写入失败（目录只读、磁盘满、文件被占用、原文件来自更新的版本……）
class SidecarWriteFailed extends SidecarWriteResult {
  final String message;
  final int? osErrorCode;
  const SidecarWriteFailed(this.message, {this.osErrorCode});
}

/// 需要提示用户的 sidecar 问题
sealed class SidecarNotice {
  final String rawPath;
  const SidecarNotice(this.rawPath);
}

class SidecarReadFailedNotice extends SidecarNotice {
  final SidecarReadFailure failure;
  final String detail;
  const SidecarReadFailedNotice(super.rawPath, this.failure, this.detail);
}

class SidecarWriteFailedNotice extends SidecarNotice {
  final SidecarWriteFailed result;
  const SidecarWriteFailedNotice(super.rawPath, this.result);
}

class SidecarQuarantinedNotice extends SidecarNotice {
  final String movedTo;
  const SidecarQuarantinedNotice(super.rawPath, this.movedTo);
}

sealed class _Decoded {
  const _Decoded();
}

class _DecodeOk extends _Decoded {
  final Map<String, dynamic> json;
  final int fileVersion;
  final SidecarData data;
  final List<String> missingAssets;
  const _DecodeOk(
    this.json,
    this.fileVersion,
    this.data, {
    this.missingAssets = const [],
  });
}

class _DecodeFailed extends _Decoded {
  final SidecarReadFailure failure;
  final String detail;
  const _DecodeFailed(this.failure, this.detail);
}
