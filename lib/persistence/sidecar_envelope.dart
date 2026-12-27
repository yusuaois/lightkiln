import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals;

import '../core/geometry/source_info.dart';
import 'asset_store.dart';
import 'atomic_file.dart';

/// Schema version of the sidecars written by v1.
const kSidecarVersion = 1;

/// Input of a migration. Migrations are pure and run in isolates, so the caller reads the files
/// first.
class MigrationContext {
  /// The source image. The step from v1 to v2 needs its size to convert normalized coordinates.
  final SourceInfo? source;

  /// Rasters of the old asset table that could be read, asset id → pixels.
  ///
  /// The step from v1 to v2 resamples those with `guideSpace = lensCorrected`.
  final Map<String, Uint8List> assetPixels;

  const MigrationContext({this.source, this.assetPixels = const {}});
}

/// One step of the migration chain: converts JSON of [fromVersion] to `fromVersion + 1`.
///
/// Must be pure, without file access, because it runs in an isolate.
abstract class SidecarMigration {
  const SidecarMigration();
  int get fromVersion;
  Map<String, dynamic> migrate(Map<String, dynamic> json, MigrationContext ctx);
}

/// Migration steps to the v1 schema. The step to v2 is in `sidecarV2Migrations`.
const List<SidecarMigration> sidecarMigrations = [];

/// Result of decoding the envelope of a sidecar.
sealed class EnvelopeDecodeResult {
  const EnvelopeDecodeResult();
}

/// Decoded. [json] is migrated to the current version.
class EnvelopeOk extends EnvelopeDecodeResult {
  final Map<String, dynamic> json;

  /// Version in the file, 1 when missing. Below the current one the file was migrated and needs a
  /// backup before the first write.
  final int fileVersion;
  const EnvelopeOk(this.json, this.fileVersion);
}

/// The JSON cannot be parsed, is not an object, has an invalid `version`, or a migration step is
/// missing.
class EnvelopeCorrupt extends EnvelopeDecodeResult {
  final String message;
  const EnvelopeCorrupt(this.message);
}

/// Written by a newer version: unreadable here and must not be overwritten.
class EnvelopeTooNew extends EnvelopeDecodeResult {
  final int version;
  const EnvelopeTooNew(this.version);
}

/// Envelope of a sidecar: version check, migration chain, `.bak` backups and `.corrupt-*` files.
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
      if (step == null) return EnvelopeCorrupt('no migration from v$v to v${v + 1}');
      try {
        json = step.migrate(json, context);
      } catch (e) {
        return EnvelopeCorrupt('migration from v$v to v${v + 1} failed: $e');
      }
    }
    return EnvelopeOk(json, version);
  }

  /// Parses only the envelope: JSON, top-level object and `version` (1 when missing). Does not
  /// migrate.
  ///
  /// Returns [EnvelopeOk] with the JSON as it is in the file, or [EnvelopeCorrupt].
  static EnvelopeDecodeResult parseRoot(List<int> bytes) {
    final Object? root;
    try {
      var text = utf8.decode(bytes);
      // The file was saved again by Notepad as "UTF-8 with BOM".
      if (text.startsWith('\uFEFF')) text = text.substring(1);
      root = jsonDecode(text);
    } on FormatException catch (e) {
      return EnvelopeCorrupt('JSON: ${e.message}');
    }
    if (root is! Map<String, dynamic>) {
      return EnvelopeCorrupt('top level is not an object: ${root.runtimeType}');
    }
    final rawVersion = root['version'];
    final int version;
    if (rawVersion == null) {
      version = 1;
    } else if (rawVersion is int && rawVersion >= 1) {
      version = rawVersion;
    } else {
      return EnvelopeCorrupt('invalid version: $rawVersion');
    }
    return EnvelopeOk(root, version);
  }

  /// Backup of the file before its migration: `<sidecar>.v<N>.bak`, then `<sidecar>.v<N>-<n>.bak`
  /// from n = 2.
  static String backupPath(String sidecarPath, int version, [int n = 1]) =>
      '$sidecarPath.v$version${n == 1 ? '' : '-$n'}.bak';

  /// New name of an unreadable file: `<sidecar>.corrupt-<yyyyMMdd-HHmmss>`.
  static String corruptPath(String sidecarPath, DateTime now) {
    String two(int n) => n.toString().padLeft(2, '0');
    final ts =
        '${now.year}${two(now.month)}${two(now.day)}-'
        '${two(now.hour)}${two(now.minute)}${two(now.second)}';
    return '$sidecarPath.corrupt-$ts';
  }

  /// Copies the file to `.v<N>.bak` before a migrated file is overwritten or deleted.
  ///
  /// Existing backups are never overwritten. One with the same content is enough; when it differs
  /// or cannot be read, the next name is used.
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

  /// Like [quarantine], and also gives the asset folder the same suffix. Returns the new path of
  /// the JSON.
  ///
  /// Otherwise the next save would delete the assets as unused.
  static Future<String> quarantineWithAssets(String sidecarPath, DateTime now) async {
    final movedTo = await quarantine(sidecarPath, now);
    final assets = Directory(AssetStore(sidecarPath).dirPath);
    if (await assets.exists()) {
      await assets.rename('${assets.path}${movedTo.substring(sidecarPath.length)}');
    }
    return movedTo;
  }

  /// Renames an unreadable file to `.corrupt-<timestamp>` and returns the new path. Adds a number
  /// when the name exists.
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
