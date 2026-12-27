import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../brushes/brush_manifest.dart';
import '../../brushes/shared/stamp/stamp_mark.dart';
import '../../core/models/adjustment_params.dart';
import '../../core/models/mask_shape.dart';
import '../../core/models/tethered_shot.dart';
import '../../persistence/asset_store.dart';
import '../../persistence/atomic_file.dart';
import '../../persistence/sidecar_envelope.dart';
import '../../persistence/sidecar_io_types.dart';
import '../../persistence/tolerant_json.dart';
import '../debug/file_facts.dart';

export '../../persistence/sidecar_io_types.dart';

/// Reads and writes v1 sidecars, `<photo>.e4pix.json`.
///
/// - Reading is tolerant: unreadable locals, masks and marks become placeholders and are written
///   back verbatim. Only damaged JSON, a newer version or a wrong known structure make the whole
///   file unreadable.
/// - Before a write the file is read again and compared with the fingerprint the caller holds
///   ([SidecarFingerprint]). When it differs, nothing is written or deleted
///   ([SidecarWriteConflict]).
/// - An unreadable file is never overwritten or deleted. With edits to save it is first renamed to
///   `.corrupt-<timestamp>`. Unknown top-level and params keys are written back in place.
/// - Rasters of SAM and smart regions are stored as PNG assets ([AssetStore]), the JSON is written
///   atomically ([AtomicFile]).
/// - Coding runs in an isolate. Never write one path concurrently (SidecarWriter prevents it).
class SidecarService {
  SidecarService._();

  static const _ext = '.e4pix.json';

  /// Known top-level keys. All others are written back verbatim.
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

  /// Problems the user should know: unreadable files, failed writes, renamed files.
  static Stream<SidecarNotice> get notices => _notices.stream;

  /// Last failure per path: equal failures in a row are reported once. Cleared by a successful
  /// write.
  static final _lastWriteFailure = <String, String>{};

  /// Reads the sidecar. Null when there is none.
  ///
  /// An unreadable file gives [SidecarData.failed] with default values, and writes will not
  /// overwrite it.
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
        // The content is unreadable: keep the fingerprint, so that discarding renames exactly this
        // file.
        return _readFailed(
          rawPath,
          failure,
          detail,
          fingerprint: SidecarFingerprint.ofBytes(bytes),
        );
      case _DecodeOk(:final data, :final missingAssets):
        if (missingAssets.isNotEmpty) {
          debugPrint(
            '[Sidecar] ${logName(rawPath)}: selection data is missing (cannot read assets $missingAssets), '
            'references are kept',
          );
        }
        return data;
    }
  }

  static SidecarData _readFailed(
    String rawPath,
    SidecarReadFailure failure,
    String detail, {
    SidecarFingerprint? fingerprint,
  }) {
    debugPrint(
      '[Sidecar] cannot read the edits of ${logName(rawPath)} (${failure.name}): $detail; '
      'the file will not be overwritten',
    );
    final data = SidecarData.failed(failure, detail, fingerprint: fingerprint);
    _notices.add(
      SidecarReadFailedNotice(
        rawPath,
        failure,
        detail,
        canDiscard: data.canDiscard,
      ),
    );
    return data;
  }

  /// Discards an unreadable sidecar ([SidecarData.canDiscard]).
  ///
  /// Renames it to `.corrupt-<timestamp>`; the photo then counts as having no sidecar. The file
  /// must still be the one that failed to read ([expected]), otherwise returns
  /// [SidecarWriteConflict] and changes nothing.
  static Future<SidecarWriteResult> discardUnreadable(
    String rawPath, {
    required SidecarFingerprint expected,
  }) async {
    final path = sidecarPath(rawPath);
    SidecarWriteResult result;
    try {
      final found = await _fingerprintOf(path);
      result = found != expected
          ? SidecarWriteConflict(found)
          : SidecarDiscarded(await _quarantine(path, DateTime.now()));
    } on FileSystemException catch (e) {
      result = _fsFailure(e);
    } catch (e) {
      result = SidecarWriteFailed('$e');
    }
    _report(rawPath, result);
    return result;
  }

  /// Renames the file and its asset folder to `.corrupt-<timestamp>`. Returns the new path of the
  /// JSON.
  static Future<String> _quarantine(String path, DateTime now) =>
      SidecarEnvelope.quarantineWithAssets(path, now);

  static Future<SidecarFingerprint> _fingerprintOf(String path) async {
    try {
      return SidecarFingerprint.ofBytes(await AtomicFile.readBytes(path));
    } on PathNotFoundException {
      return SidecarFingerprint.absent;
    }
  }

  static SidecarWriteFailed _fsFailure(FileSystemException e) =>
      sidecarWriteFailureOf(e);

  /// Writes the sidecar.
  ///
  /// The file on disk must match [expected], the fingerprint from reading or from the last write;
  /// otherwise returns [SidecarWriteConflict] and changes nothing. With only default values the
  /// file is deleted, unless it holds content unknown to this version. A failure is reported and
  /// returned as [SidecarWriteFailed].
  static Future<SidecarWriteResult> write(
    String rawPath, {
    required AdjustmentParams params,
    required int rating,
    required ShotFlag flag,
    required SidecarFingerprint expected,
  }) async {
    final path = sidecarPath(rawPath);
    final now = DateTime.now();
    SidecarWriteResult result;
    try {
      result = await Isolate.run(
        () => _writeInIsolate(path, params, rating, flag, now, expected),
      );
    } catch (e) {
      result = SidecarWriteFailed('$e');
    }
    _report(rawPath, result);
    return result;
  }

  /// Reports the result of a v2 write through the same notices.
  static void reportWrite(String rawPath, SidecarWriteResult result) =>
      _report(rawPath, result);

  /// Forgets the last failures of these photos, so that the next one is reported even with the same
  /// reason.
  static void forgetWriteFailures(Iterable<String> rawPaths) => rawPaths.forEach(_lastWriteFailure.remove);

  /// Reports a failed v2 read through the same notices.
  static void reportReadFailure(
    String rawPath,
    SidecarReadFailure failure,
    String detail, {
    SidecarFingerprint? fingerprint,
  }) => _readFailed(rawPath, failure, detail, fingerprint: fingerprint);

  /// Reports a conflict found by the state layer, for example edits made while saving was off when
  /// the disk holds edits too.
  static void reportConflict(String rawPath, SidecarConflictKind kind) {
    debugPrint('[Sidecar] cannot save ${logName(rawPath)}: ${kind.name}');
    _notices.add(SidecarConflictNotice(rawPath, kind));
  }

  /// Fingerprint of the file now on disk, for tests that write without reading first.
  @visibleForTesting
  static Future<SidecarFingerprint> fingerprintOnDisk(String rawPath) =>
      _fingerprintOf(sidecarPath(rawPath));

  static void _report(String rawPath, SidecarWriteResult result) {
    switch (result) {
      case SidecarWriteFailed(:final message):
        debugPrint('[Sidecar] cannot save ${logName(rawPath)}: $message');
        if (_lastWriteFailure[rawPath] != message) {
          _lastWriteFailure[rawPath] = message;
          _notices.add(SidecarWriteFailedNotice(rawPath, result));
        }
      case SidecarWriteSkipped(:final reason):
        debugPrint('[Sidecar] skipped saving ${logName(rawPath)}: $reason');
      case SidecarWriteConflict(:final found):
        reportConflict(
          rawPath,
          found.isAbsent
              ? SidecarConflictKind.removedOnDisk
              : SidecarConflictKind.changedOnDisk,
        );
      case SidecarWritten(:final quarantinedTo):
        _lastWriteFailure.remove(rawPath);
        if (quarantinedTo != null) {
          debugPrint(
            '[Sidecar] the original file of ${logName(rawPath)} is unreadable and was renamed to '
            '*${p.extension(quarantinedTo)}',
          );
          _notices.add(SidecarQuarantinedNotice(rawPath, quarantinedTo));
        }
      case SidecarDeleted():
        _lastWriteFailure.remove(rawPath);
      case SidecarDiscarded(:final movedTo):
        _lastWriteFailure.remove(rawPath);
        debugPrint(
          '[Sidecar] discarded the unreadable file of ${logName(rawPath)}, renamed to *${p.extension(movedTo)}',
        );
        _notices.add(SidecarQuarantinedNotice(rawPath, movedTo));
    }
  }

  // ---- Inside the isolate ----

  static Future<_Decoded> _decodeForRead(String path, List<int> bytes) async {
    final decoded = _decode(bytes);
    if (decoded is! _DecodeOk) return decoded;
    final fingerprint = SidecarFingerprint.ofBytes(bytes);

    final refs = <String>{};
    for (final l in decoded.data.params.locals) {
      final m = l.mask;
      if (m is BrushMask && m.unresolvedBase != null) {
        refs.addAll(collectAssetRefs(m.unresolvedBase!.value));
      }
    }
    var params = decoded.data.params;
    var missing = const <String>[];
    if (refs.isNotEmpty) {
      final pixels = await AssetStore(path).load(decoded.json['assets']);
      params = params.copyWith(
        locals: [
          for (final l in params.locals)
            if (l.mask case final BrushMask m when m.unresolvedBase != null)
              l.copyWith(mask: m.resolveBase((id) => pixels[id]))
            else
              l,
        ],
      );
      missing = refs.where((id) => !pixels.containsKey(id)).toList();
    }
    return _DecodeOk(
      decoded.json,
      decoded.fileVersion,
      SidecarData(
        params: params,
        rating: decoded.data.rating,
        flag: decoded.data.flag,
        fingerprint: fingerprint,
      ),
      missingAssets: missing,
    );
  }

  /// Decodes bytes to the model. Reading and the check before writing share it.
  static _Decoded _decode(List<int> bytes) {
    switch (SidecarEnvelope.decode(bytes)) {
      case EnvelopeCorrupt(:final message):
        return _DecodeFailed(SidecarReadFailure.corrupt, message);
      case EnvelopeTooNew(:final version):
        return _DecodeFailed(
          SidecarReadFailure.newerVersion,
          'the file has version v$version, this app supports up to v$kSidecarVersion',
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

  /// Parses marks one by one.
  ///
  /// Lists of unknown brushes and single marks that cannot be parsed go to the second map and are
  /// written back verbatim.
  static (Map<String, List<StampMark>>, Map<String, List<UnknownJson>>)
  _parseBrushMarks(Object? raw) {
    final known = <String, List<StampMark>>{};
    final unknown = <String, List<UnknownJson>>{};
    if (raw == null) return (known, unknown);
    if (raw is! Map) throw FormatException('brushMarks should be an object: $raw');
    for (final entry in raw.entries) {
      final id = entry.key as String;
      final list = entry.value;
      if (list is! List) throw FormatException('brushMarks.$id should be a list');
      if (list.isEmpty) continue;
      final parse = manifestForId(id)?.marksFromJson;
      for (final item in list) {
        try {
          if (parse == null) throw FormatException('unknown brush $id');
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
    SidecarFingerprint expected,
  ) async {
    try {
      // The file must still be the one the caller read or last wrote.
      List<int>? oldBytes;
      try {
        oldBytes = await AtomicFile.readBytes(path);
      } on PathNotFoundException {
        oldBytes = null;
      }
      final found = oldBytes == null
          ? SidecarFingerprint.absent
          : SidecarFingerprint.ofBytes(oldBytes);
      if (found != expected) return SidecarWriteConflict(found);
      var old = oldBytes == null ? null : _decode(oldBytes);

      final isDefault =
          params == AdjustmentParams.neutral &&
          rating == 0 &&
          flag == ShotFlag.none;

      // An unreadable file is neither overwritten nor deleted.
      String? quarantinedTo;
      if (old case _DecodeFailed(:final failure, :final detail)) {
        if (isDefault) {
          return SidecarWriteSkipped('the file is unreadable (${failure.name}) and there is nothing to save, so it is kept');
        }
        if (failure == SidecarReadFailure.newerVersion) {
          return SidecarWriteFailed('the sidecar was written by a newer version ($detail) and is not overwritten');
        }
        quarantinedTo = await _quarantine(path, now);
        old = null;
      }
      final oldOk = old as _DecodeOk?;

      // Unknown top-level and params keys.
      final paramsJson = params.toJson();
      final topExtras = oldOk == null
          ? const <String, dynamic>{}
          : extraKeys(oldOk.json, _knownTopKeys);
      final oldParams = oldOk?.json['params'];
      final paramsExtras = oldParams is Map<String, dynamic>
          ? extraKeys(oldParams, paramsJson.keys)
          : const <String, dynamic>{};

      final store = AssetStore(path);

      // Only defaults: delete the sidecar and its assets. Without a sidecar do nothing: a sync
      // client may have brought the asset folder first.
      if (isDefault && topExtras.isEmpty && paramsExtras.isEmpty) {
        if (oldBytes == null) return const SidecarDeleted();
        await File(path).delete();
        await store.cleanup(const {});
        return const SidecarDeleted();
      }

      // Turn rasters into assets.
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

      // Back up a migrated file before its first write.
      if (oldOk != null && oldOk.fileVersion < kSidecarVersion) {
        await SidecarEnvelope.backupOnce(path, oldOk.fileVersion);
      }

      // Clean up unused asset files only after the JSON was written.
      final bytes = utf8.encode(jsonEncode(json));
      await AtomicFile.writeBytes(path, bytes);
      try {
        await store.cleanup({
          for (final e in assetTable.entries)
            if (e.value is Map && (e.value as Map).containsKey('file')) e.key,
        });
      } catch (e) {
        debugPrint('[Sidecar] cannot clean up the assets of ${logName(path)}: $e');
      }
      return SidecarWritten(
        SidecarFingerprint.ofBytes(bytes),
        quarantinedTo: quarantinedTo,
      );
    } on FileSystemException catch (e) {
      return _fsFailure(e);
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

class SidecarData {
  final AdjustmentParams params;
  final int rating;
  final ShotFlag flag;

  /// Fingerprint of the file as read. After a failure it is set only when the content is
  /// unreadable.
  final SidecarFingerprint? fingerprint;

  /// Set when the whole file is unreadable. The other values are then defaults, and the file is not
  /// overwritten.
  final SidecarReadFailure? failure;
  final String? failureDetail;

  const SidecarData({
    required this.params,
    required this.rating,
    required this.flag,
    this.fingerprint,
  }) : failure = null,
       failureDetail = null;

  const SidecarData.failed(
    SidecarReadFailure this.failure,
    this.failureDetail, {
    this.fingerprint,
  }) : params = AdjustmentParams.neutral,
       rating = 0,
       flag = ShotFlag.none;

  bool get readFailed => failure != null;

  /// Whether the unreadable file can be discarded ([SidecarService.discardUnreadable]).
  bool get canDiscard => (failure?.canDiscard ?? false) && fingerprint != null;
}

/// A problem with a sidecar that the user should know.
sealed class SidecarNotice {
  final String rawPath;
  const SidecarNotice(this.rawPath);
}

class SidecarReadFailedNotice extends SidecarNotice {
  final SidecarReadFailure failure;
  final String detail;

  /// Whether to offer to discard the damaged file and start over.
  final bool canDiscard;
  const SidecarReadFailedNotice(
    super.rawPath,
    this.failure,
    this.detail, {
    this.canDiscard = false,
  });
}

class SidecarWriteFailedNotice extends SidecarNotice {
  final SidecarWriteFailed result;

  /// Number of other photos that failed at the same time.
  final int more;
  const SidecarWriteFailedNotice(super.rawPath, this.result, {this.more = 0});
}

class SidecarQuarantinedNotice extends SidecarNotice {
  final String movedTo;
  const SidecarQuarantinedNotice(super.rawPath, this.movedTo);
}

/// Why a photo is not written: its sidecar differs from what was read.
enum SidecarConflictKind {
  /// Created or changed by another program since the read.
  changedOnDisk,

  /// Deleted since the read.
  removedOnDisk,

  /// Edited while saving was off, and the disk holds edits too.
  editedWhileOff,
}

class SidecarConflictNotice extends SidecarNotice {
  final SidecarConflictKind kind;
  const SidecarConflictNotice(super.rawPath, this.kind);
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
