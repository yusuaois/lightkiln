import 'dart:io';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:path/path.dart' as p;

import '../../core/models/export_errors.dart';
import '../../core/registry/display_names.dart';
import '../../native/raw_bridge.dart';
import '../../native/raw_merge.dart';
import '../hdr/hdr_merge_job.dart';
import '../hdr/raw_merge_job.dart';
import '../photos/photo_kit.dart';
import '../sr/sr_service.dart';

/// The compression of a RAW is not supported ([RawUnsupportedCompressionException]). Arguments:
/// file name, name of the compression.
const kRawUnsupportedCompressionKey = 'rawUnsupportedCompression';

/// A photo cannot be read. Argument: file name.
const kPhotoUnreadableKey = 'photoUnreadable';

/// Not enough memory for super-resolution of the whole photo ([SrInsufficientMemoryException]).
/// Arguments: needed and available memory in GB.
const kSuperResNotEnoughMemoryKey = 'superResNotEnoughMemory';

/// Not enough memory for an HDR merge ([HdrNotEnoughMemoryException]). Arguments as in
/// [kSuperResNotEnoughMemoryKey].
const kHdrNotEnoughMemoryKey = 'hdrNotEnoughMemory';

/// The photos to merge differ in size ([HdrSizeMismatchException]).
const kHdrSizeMismatchKey = 'hdrMergeSizeMismatch';

/// A photo to merge cannot be opened or decoded ([HdrDecodeException]). Argument: file name.
const kHdrDecodeFailedKey = 'hdrMergeDecodeFailed';

/// The RAW files to merge differ in camera or size ([RawMergeMismatchException]).
const kRawMergeMismatchKey = 'rawMergeMismatch';

/// A RAW cannot be merged to a DNG ([RawMergeUnsupportedException]). Argument: file name.
///
/// The second key is for floating-point DNG files, which are merged HDR photos already.
const kRawMergeUnsupportedKey = 'rawMergeUnsupported', kRawMergeAlreadyHdrKey = 'rawMergeAlreadyHdr';

/// Not enough disk space ([RawMergeNotEnoughDiskException], [PhotosDiskFullException]). Arguments: needed and available
/// space.
///
/// The second key has the drive letter before them.
const kRawMergeDiskFullKey = 'rawMergeDiskFull', kRawMergeDriveFullKey = 'rawMergeDriveFull';

/// The merged file cannot be written ([FileSystemException]). Argument: folder.
const kMergeFolderUnwritableKey = 'mergeFolderUnwritable';

/// The saved edits of an exported photo cannot be read ([ExportEditsUnreadableException]).
const kExportEditsUnreadableKey = 'exportEditsUnreadable';

/// A LUT used by an export is missing or unreadable ([LutMissingException]). Argument: its name.
const kExportLutMissingKey = 'exportLutMissing';

/// Message for the user: a translation key with arguments for known errors, `toString()` for the
/// others.
///
/// [path] is the file that failed, for messages that name it.
DisplayName userErrorMessage(Object error, {String? path}) {
  if (error is RawUnsupportedCompressionException && path != null) {
    return DisplayName.key(kRawUnsupportedCompressionKey, [_fileName(path), error.compression]);
  }
  if (error is SrInsufficientMemoryException) {
    return DisplayName.key(kSuperResNotEnoughMemoryKey, [
      _gb(error.requiredBytes + error.reserveBytes),
      _gb(error.availableBytes),
    ]);
  }
  if (mergeErrorMessage(error) case final message?) return message;
  if (error is ExportEditsUnreadableException) return const DisplayName.key(kExportEditsUnreadableKey);
  if (error is PhotosDiskFullException) {
    return DisplayName.key(kRawMergeDiskFullKey, [_size(error.needed), _size(error.free)]);
  }
  if (error is LutMissingException) return DisplayName.key(kExportLutMissingKey, [error.name]);
  if (path != null && _unreadable(error, path)) return DisplayName.key(kPhotoUnreadableKey, [_fileName(path)]);
  // The system writes it for the user. The rest is for the log.
  if (error case PlatformException(:final message?)) return DisplayName.literal(message);
  return DisplayName.literal(error.toString());
}

/// Whether [error] means that the photo at [path] is missing, damaged or in an unknown format.
bool _unreadable(Object error, String path) => switch (error) {
  // LibRaw: unsupported file, data error, input/output error.
  RawDecodeException(:final code) => const {-2, -100008, -100009}.contains(code),
  FileSystemException() => error.path == path,
  // The engine has no type of its own for damaged images.
  _ => '$error'.contains(RegExp('invalid image data', caseSensitive: false)),
};

/// Why a [MergeJob] is impossible, null for unknown errors.
DisplayName? mergeErrorMessage(Object error) {
  switch (error) {
    case HdrNotEnoughMemoryException():
      return DisplayName.key(kHdrNotEnoughMemoryKey, [
        _gb(error.requiredBytes + error.reserveBytes),
        _gb(error.availableBytes),
      ]);
    case HdrSizeMismatchException():
      return const DisplayName.key(kHdrSizeMismatchKey);
    // Unsupported compression: name the photo and the format.
    case HdrDecodeException(:final path, cause: final RawUnsupportedCompressionException cause):
      return userErrorMessage(cause, path: path);
    case HdrDecodeException(:final path):
      return DisplayName.key(kHdrDecodeFailedKey, [_fileName(path)]);
    case RawMergeMismatchException():
      return const DisplayName.key(kRawMergeMismatchKey);
    case RawMergeUnsupportedException(:final kind, :final path?):
      return DisplayName.key(kind == RawMergeKind.float ? kRawMergeAlreadyHdrKey : kRawMergeUnsupportedKey, [
        _fileName(path),
      ]);
    case RawMergeNotEnoughDiskException(:final dir, :final requiredBytes, :final availableBytes):
      final drive = RegExp('^([A-Za-z]):').firstMatch(dir)?[1];
      final sizes = [_size(requiredBytes), _size(availableBytes)];
      return drive == null
          ? DisplayName.key(kRawMergeDiskFullKey, sizes)
          : DisplayName.key(kRawMergeDriveFullKey, [drive.toUpperCase(), ...sizes]);
  }
  return null;
}

String _gb(int bytes) => (bytes / (1 << 30)).toStringAsFixed(1);

/// Size with a unit, in MB below 1 GB.
String _size(int bytes) => bytes < 1 << 30 ? '${bytes >> 20} MB' : '${_gb(bytes)} GB';

/// File name of a path with either separator: Windows paths have backslashes, Android ones do not.
String _fileName(String path) => p.basename(path.replaceAll('\\', '/'));

/// [userErrorMessage] in the current language.
String userErrorText(Object error, {String? path}) =>
    userErrorMessage(error, path: path).resolve((key, args) => tr(key, args: args));

/// [mergeErrorMessage] in the current language, plus write errors.
///
/// Errors from reading photos are already wrapped in [HdrDecodeException], so any
/// [FileSystemException] here comes from writing.
String? mergeErrorText(Object error) => switch (error) {
  FileSystemException(:final path?) => tr(kMergeFolderUnwritableKey, args: [p.dirname(path)]),
  _ => mergeErrorMessage(error)?.resolve((key, args) => tr(key, args: args)),
};
