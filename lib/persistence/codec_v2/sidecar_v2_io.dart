import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import '../../core/document/document.dart';
import '../asset_store.dart';
import '../atomic_file.dart';
import '../migrations/v1_to_v2.dart';
import '../sidecar_envelope.dart';
import '../sidecar_io_types.dart';
import '../sidecar_names.dart';
import 'sidecar_v2.dart';

/// Migrations to v2.
const List<SidecarMigration> sidecarV2Migrations = [V1ToV2()];

/// Result of reading a v2 sidecar.
sealed class SidecarV2Read {
  const SidecarV2Read();
}

/// There is no sidecar ([SidecarFingerprint.absent]).
final class SidecarV2Absent extends SidecarV2Read {
  const SidecarV2Absent();
}

final class SidecarV2Loaded extends SidecarV2Read {
  final SidecarV2 file;

  /// Fingerprint of the bytes read, which later writes must pass. [SidecarFingerprint.absent] for an
  /// old file ([kOldSidecarSuffix]), because the one to be written does not exist yet.
  final SidecarFingerprint fingerprint;

  /// Version in the file. Below 2 it was migrated in memory, and the first write backs it up as
  /// `.v<N>.bak`.
  final int fileVersion;

  /// Whether the source size in the sidecar differs from the decoded photo.
  final bool sourceMismatch;

  /// Items that became placeholders, with path and reason.
  final List<String> unknowns;

  const SidecarV2Loaded(
    this.file,
    this.fingerprint,
    this.fileVersion, {
    this.sourceMismatch = false,
    this.unknowns = const [],
  });

  bool get migrated => fileVersion < kSidecarV2Version;

  SidecarV2Loaded _forNewFile() => SidecarV2Loaded(
    file,
    SidecarFingerprint.absent,
    fileVersion,
    sourceMismatch: sourceMismatch,
    unknowns: unknowns,
  );
}

/// The file cannot be read. It is neither overwritten nor deleted.
final class SidecarV2Failed extends SidecarV2Read {
  final SidecarReadFailure failure;
  final String detail;

  /// Set only when bytes were read but not understood; discarding renames exactly this content.
  final SidecarFingerprint? fingerprint;

  const SidecarV2Failed(this.failure, this.detail, {this.fingerprint});

  bool get canDiscard => failure.canDiscard && fingerprint != null;
}

/// Reads and writes v2 sidecars without losing data.
///
/// - Reading returns a fingerprint, the sha256 of the bytes. A failure without one is temporary;
///   with one the content is unreadable and can be discarded.
/// - Before a write the file is read again. When it differs from the fingerprint the caller holds,
///   nothing is written or deleted ([SidecarWriteConflict]).
/// - An unreadable file is never overwritten or deleted. Without edits the write is skipped; with
///   edits the file is first renamed to `.corrupt-<timestamp>`, together with its asset folder.
///   Files of a newer version are refused.
/// - A sidecar is deleted only when there is nothing to save.
/// - A migrated file is backed up as `.v<N>.bak` before it is first overwritten or deleted.
///   Existing backups are never overwritten.
/// - Without a sidecar, the one of version 2.x ([kOldSidecarSuffix]) is read. It is never written or
///   deleted, and renamed only when it is unreadable and the user discards it.
/// - Coding and migration run in an isolate. Assets are written before the JSON and cleaned up
///   after it.
abstract final class SidecarV2Io {
  static String sidecarPath(String rawPath) => '$rawPath$kSidecarSuffix';

  /// Path of the sidecar of version 2.x.
  static String oldSidecarPath(String rawPath) => '$rawPath$kOldSidecarSuffix';

  /// Whether there are edits for the photo, also when the photo itself is missing.
  static Future<bool> exists(String rawPath) async =>
      await File(sidecarPath(rawPath)).exists() || await File(oldSidecarPath(rawPath)).exists();

  /// Reads the sidecar, or without one that of version 2.x.
  ///
  /// [source] is the decoded photo, whose size the v1 migration and the size check need.
  static Future<SidecarV2Read> read(
    String rawPath, {
    required SourceInfo source,
  }) async {
    final current = await _read(sidecarPath(rawPath), source);
    if (current is! SidecarV2Absent) return current;
    final old = await _read(oldSidecarPath(rawPath), source);
    return old is SidecarV2Loaded ? old._forNewFile() : old;
  }

  static Future<SidecarV2Read> _read(String path, SourceInfo source) async {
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

  /// The bytes on disk, or null when there is no file.
  ///
  /// A missing drive or network path also reports "not found". The file counts as missing only when
  /// its folder exists both before and after the read, otherwise the error is thrown: the drive may
  /// come back between the read and a single check.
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

  /// Decodes bytes, including migration and assets. [path] is that of the sidecar, which the asset
  /// folder is relative to.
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
            'the file has version v$fileVersion, this app supports up to v$kSidecarV2Version',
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

  /// Writes the sidecar, or deletes it when there is nothing to save. Next to a file of version 2.x
  /// it is written even then, or the old edits would come back.
  ///
  /// The file on disk must match [expected], the fingerprint from reading or from the last write;
  /// otherwise returns [SidecarWriteConflict] and changes nothing. Make [file] with `copyWith` from
  /// what was read, so that unknown keys and carried assets stay.
  static Future<SidecarWriteResult> write(
    String rawPath,
    SidecarV2 file, {
    required SidecarFingerprint expected,
    RawJson? writer,
  }) async {
    final path = sidecarPath(rawPath), oldPath = oldSidecarPath(rawPath);
    final w = writer ?? sidecarWriter();
    try {
      return await Isolate.run(() => _writeInIsolate(path, oldPath, file, expected, w));
    } catch (e) {
      return SidecarWriteFailed('$e');
    }
  }

  static Future<SidecarWriteResult> _writeInIsolate(
    String path,
    String oldPath,
    SidecarV2 file,
    SidecarFingerprint expected,
    RawJson writer,
  ) async {
    try {
      // The file must still be the one the caller read or last wrote.
      final oldBytes = await _readFile(path);
      final found = oldBytes == null
          ? SidecarFingerprint.absent
          : SidecarFingerprint.ofBytes(oldBytes);
      if (found != expected) return SidecarWriteConflict(found);

      // An unreadable file is neither overwritten nor deleted.
      final old = oldBytes == null
          ? null
          : await decodeBytes(path, oldBytes, file.document.source);
      String? quarantinedTo;
      var oldVersion = kSidecarV2Version;
      switch (old) {
        case SidecarV2Failed(:final failure, :final detail):
          if (file.isDefault) {
            return SidecarWriteSkipped('the file is unreadable (${failure.name}) and there is nothing to save, so it is kept');
          }
          if (failure == SidecarReadFailure.newerVersion) {
            return SidecarWriteFailed('the sidecar was written by a newer version ($detail) and is not overwritten');
          }
          quarantinedTo = await SidecarEnvelope.quarantineWithAssets(path, DateTime.now());
        case SidecarV2Loaded(:final fileVersion):
          oldVersion = fileVersion;
        case SidecarV2Absent() || null:
          break;
      }

      final store = AssetStore(path);

      // Back up a migrated file before it is first overwritten or deleted.
      if (old is SidecarV2Loaded && oldVersion < kSidecarV2Version) {
        await SidecarEnvelope.backupOnce(path, oldVersion);
      }

      // Nothing to save: delete the sidecar and its assets. Without a sidecar, do nothing.
      if (file.isDefault && quarantinedTo == null && !await File(oldPath).exists()) {
        if (oldBytes == null) return const SidecarDeleted();
        await File(path).delete();
        await _cleanup(store, const {});
        return const SidecarDeleted();
      }

      // Asset files are written before the JSON.
      final (docJson, assets) = SidecarV2Codec.encodeDocument(file);
      final table = await store.store(assets, carried: file.carriedAssets.cast());
      final json = SidecarV2Codec.assemble(file, docJson, table, writer: writer);

      // Clean up unused asset files only after the JSON was written.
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

  /// Deletes the asset files not in [keep].
  ///
  /// A failure leaves harmless orphans and must not fail the write, which is already done.
  static Future<void> _cleanup(AssetStore store, Set<String> keep) async {
    try {
      await store.cleanup(keep);
    } catch (_) {}
  }

  /// Discards an unreadable sidecar ([SidecarV2Failed.canDiscard]), the one that [read] takes.
  ///
  /// Renames it and its asset folder to `.corrupt-<timestamp>`; the photo then counts as having no
  /// sidecar. The file must still be the one that failed to read ([expected]), otherwise returns
  /// [SidecarWriteConflict] and changes nothing.
  static Future<SidecarWriteResult> discardUnreadable(
    String rawPath, {
    required SidecarFingerprint expected,
  }) async {
    var path = sidecarPath(rawPath);
    try {
      var bytes = await _readFile(path);
      if (bytes == null) {
        path = oldSidecarPath(rawPath);
        bytes = await _readFile(path);
      }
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

  /// Encodes [file] in memory with embedded assets, for tests.
  static Uint8List encodeEmbeddedBytes(SidecarV2 file, {RawJson? writer}) =>
      SidecarV2Codec.toBytes(SidecarV2Codec.encodeEmbedded(file, writer: writer));
}
