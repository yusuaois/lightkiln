// Error messages for the user. Known error types give a translation key with arguments; every key
// exists in en-US and zh-CN with a matching number of placeholders. Unknown errors are shown as
// they are.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/registry/display_names.dart';
import 'package:e4pix/native/raw_bridge.dart';
import 'package:e4pix/native/raw_merge.dart';
import 'package:e4pix/services/app/user_error.dart';
import 'package:e4pix/services/hdr/hdr_merge_job.dart';
import 'package:e4pix/services/hdr/raw_merge_job.dart';
import 'package:e4pix/services/sr/sr_service.dart';

Map<String, Object?> _translations(String locale) =>
    jsonDecode(File('assets/translations/$locale.json').readAsStringSync()) as Map<String, Object?>;

/// Both languages have the translation key, with [args] placeholders `{}`.
void expectTranslated(String key, int args) {
  for (final locale in ['en-US', 'zh-CN']) {
    final text = _translations(locale)[key];
    expect(text, isA<String>(), reason: '$locale 缺少 $key');
    expect('{}'.allMatches(text! as String).length, args, reason: '$locale 的 $key：$text');
  }
}

void main() {
  test('超分的内存不够：说明里是「要有多少可用内存」和「现在有多少」', () {
    const gb = 1 << 30;
    final e = SrInsufficientMemoryException(requiredBytes: 3 * gb, availableBytes: 4 * gb + gb ~/ 2, reserveBytes: 2 * gb);
    expect(userErrorMessage(e), const DisplayName.key(kSuperResNotEnoughMemoryKey, ['5.0', '4.5']));
    expectTranslated(kSuperResNotEnoughMemoryKey, 2);
    // Without loaded translations tr returns the key, so only check that it is translated and not
    // toString.
    expect(userErrorText(e), isNot(contains('Super resolution failed')));
  });

  test('不支持的压缩格式：说明是「文件名 + 不支持此压缩格式 + 格式的名字」，不是笼统的解码失败', () {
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

  test('几张合不成一张：每一种原因一句话，是哪一张的带文件名；认不出的不说', () {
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

  test('合成的结果写不进去：有这一句，参数是文件夹', () {
    // Without loaded translations tr returns the key.
    expect(mergeErrorText(const FileSystemException('denied', '/a/b/x.dng')), kMergeFolderUnwritableKey);
    expectTranslated(kMergeFolderUnwritableKey, 1);
  });

  test('别的解码错误原样显示', () {
    final e = RawDecodeException(-2, 'Unsupported file format or not RAW file');
    expect(userErrorMessage(e, path: '/a/b.NEF'), DisplayName.literal(e.toString()));
  });

  test('不认识的错误原样显示', () {
    expect(userErrorMessage(StateError('boom'), path: '/a/b.NEF'), DisplayName.literal(StateError('boom').toString()));
    expect(userErrorText(const SrFailedException('model not loaded')), 'Super resolution failed: model not loaded');
  });
}
