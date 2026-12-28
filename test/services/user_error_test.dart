// Error messages for the user. Known error types give a translation key with arguments; every key
// exists in en-US and zh-CN with a matching number of placeholders. Unknown errors are shown as
// they are.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/registry/display_names.dart';
import 'package:lightkiln/native/raw_bridge.dart';
import 'package:lightkiln/native/raw_merge.dart';
import 'package:lightkiln/services/app/user_error.dart';
import 'package:lightkiln/services/hdr/hdr_merge_job.dart';
import 'package:lightkiln/services/hdr/raw_merge_job.dart';
import 'package:lightkiln/services/sr/sr_service.dart';

Map<String, Object?> _translations(String locale) =>
    jsonDecode(File('assets/translations/$locale.json').readAsStringSync()) as Map<String, Object?>;

/// Both languages have the translation key, with [args] placeholders `{}`.
void expectTranslated(String key, int args) {
  for (final locale in ['en-US', 'zh-CN']) {
    final text = _translations(locale)[key];
    expect(text, isA<String>(), reason: '$locale lacks $key');
    expect('{}'.allMatches(text! as String).length, args, reason: '$locale, $key: $text');
  }
}

void main() {
  test('not enough memory for super-resolution: the message says how much is needed and how much is free', () {
    const gb = 1 << 30;
    final e = SrInsufficientMemoryException(requiredBytes: 3 * gb, availableBytes: 4 * gb + gb ~/ 2, reserveBytes: 2 * gb);
    expect(userErrorMessage(e), const DisplayName.key(kSuperResNotEnoughMemoryKey, ['5.0', '4.5']));
    expectTranslated(kSuperResNotEnoughMemoryKey, 2);
    // Without loaded translations tr returns the key, so only check that it is translated and not
    // toString.
    expect(userErrorText(e), isNot(contains('Super resolution failed')));
  });

  test('unsupported compression: the message has the file name, that the compression is unsupported and its name, not a general decode failure', () {
    final e = RawUnsupportedCompressionException('JPEG XL mosaic DNG');
    const args = ['DSC_0001.DNG', 'JPEG XL mosaic DNG'];
    // Only the file name remains, for both path separators.
    expect(userErrorMessage(e, path: '/sdcard/Download/DSC_0001.DNG'), const DisplayName.key(kRawUnsupportedCompressionKey, args));
    expect(
      userErrorMessage(e, path: r'C:\Users\someone\Pictures\DSC_0001.DNG'),
      const DisplayName.key(kRawUnsupportedCompressionKey, args),
    );
    expectTranslated(kRawUnsupportedCompressionKey, 2);
    // The text after filling in the arguments as easy_localization does, replacing each {} in turn.
    String filled(String locale) =>
        args.fold(_translations(locale)[kRawUnsupportedCompressionKey]! as String, (t, a) => t.replaceFirst('{}', a));
    expect(filled('zh-CN'), 'DSC_0001.DNG：不支持此压缩格式（JPEG XL mosaic DNG）');
    expect(filled('en-US'), 'DSC_0001.DNG: unsupported compression format (JPEG XL mosaic DNG)');
    // Without a file name, show the exception's own message instead of half a sentence.
    expect(userErrorMessage(e), const DisplayName.literal('Unsupported RAW compression: JPEG XL mosaic DNG'));
  });

  test('photos that cannot be merged: one sentence per reason, with the file name when it is about one photo; nothing for unknown errors', () {
    const gb = 1 << 30;
    const path = r'C:\照片\DSC_0002.NEF', name = 'DSC_0002.NEF';
    for (final (error, key, args) in <(Exception, String, List<String>)>[
      (const HdrSizeMismatchException(), kHdrSizeMismatchKey, []),
      (
        const HdrNotEnoughMemoryException(requiredBytes: 3 * gb, availableBytes: 2 * gb, reserveBytes: gb),
        kHdrNotEnoughMemoryKey,
        ['4.0', '2.0'],
      ),
      (HdrDecodeException(path, RawDecodeException(-2, 'broken')), kHdrDecodeFailedKey, [name]),
      (HdrDecodeException(path, RawUnsupportedCompressionException('HE')), kRawUnsupportedCompressionKey, [name, 'HE']),
      (const RawMergeMismatchException(), kRawMergeMismatchKey, []),
      (const RawMergeUnsupportedException(RawMergeKind.downsized, '', path: path), kRawMergeUnsupportedKey, [name]),
      (const RawMergeUnsupportedException(RawMergeKind.float, '', path: path), kRawMergeAlreadyHdrKey, [name]),
      (
        const RawMergeNotEnoughDiskException(dir: '/data/cache', requiredBytes: gb * 3 ~/ 2, availableBytes: gb ~/ 2),
        kRawMergeDiskFullKey,
        ['1.5 GB', '512 MB'],
      ),
      (
        const RawMergeNotEnoughDiskException(dir: r'd:\Temp', requiredBytes: gb * 3 ~/ 2, availableBytes: gb ~/ 2),
        kRawMergeDriveFullKey,
        ['D', '1.5 GB', '512 MB'],
      ),
    ]) {
      expect(mergeErrorMessage(error), DisplayName.key(key, args), reason: '$error');
      expect(userErrorMessage(error), DisplayName.key(key, args), reason: '$error');
      expectTranslated(key, args.length);
    }
    expect(mergeErrorMessage(StateError('boom')), isNull);
    expect(mergeErrorText(StateError('boom')), isNull);
  });

  test('the result of a merge cannot be written: there is a message, with the folder as argument', () {
    // Without loaded translations tr returns the key.
    expect(mergeErrorText(const FileSystemException('denied', '/a/b/x.dng')), kMergeFolderUnwritableKey);
    expectTranslated(kMergeFolderUnwritableKey, 1);
  });

  test('a missing or damaged photo and one in an unknown format: the message has the file name', () {
    const path = r'C:\照片\DSC_0003.JPG', message = DisplayName.key(kPhotoUnreadableKey, ['DSC_0003.JPG']);
    for (final error in <Object>[
      Exception('Invalid image data'),
      Exception('Codec failed to produce an image, possibly due to invalid image data.'),
      const FormatException('Invalid image data (TIFF)'),
      const PathNotFoundException(path, OSError('gone', 2)),
      RawDecodeException(-2, 'Unsupported file format or not RAW file'),
      RawDecodeException(-100008, 'Data error or unsupported file format'),
      RawDecodeException(-100009, 'Input/output error'),
    ]) {
      expect(userErrorMessage(error, path: path), message, reason: '$error');
    }
    expectTranslated(kPhotoUnreadableKey, 1);
  });

  test('errors that say nothing about the photo itself are shown as they are', () {
    for (final error in <Object>[
      RawDecodeException(-100007, 'Out of memory'),
      const FileSystemException('denied', '/a/b_edited.jpg'),
    ]) {
      expect(userErrorMessage(error, path: '/a/b.NEF'), DisplayName.literal('$error'));
    }
  });

  test('of an error of the system only the message is shown', () {
    final error = PlatformException(code: 'photos', message: 'The operation couldn’t be completed.', stacktrace: '#0');
    expect(userErrorMessage(error), DisplayName.literal(error.message!));
    final silent = PlatformException(code: 'photos');
    expect(userErrorMessage(silent), DisplayName.literal('$silent'));
  });

  test('unknown errors are shown as they are', () {
    expect(userErrorMessage(StateError('boom'), path: '/a/b.NEF'), DisplayName.literal(StateError('boom').toString()));
    expect(userErrorText(const SrFailedException('model not loaded')), 'Super resolution failed: model not loaded');
  });
}
