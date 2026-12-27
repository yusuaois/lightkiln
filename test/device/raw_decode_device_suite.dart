// RAW decoding errors on real files, through the built native library. `flutter test` on the host
// has no native library, so run this file with flutter run. Its name does not end in _test.dart on
// purpose.
//
//   fvm flutter run test/device/raw_decode_device_suite.dart -d windows \
//     --dart-define=RAW_UNSUPPORTED=<GoPro VC-5 DNG>[;<…>] --dart-define=RAW_SUPPORTED=<decodable
//     RAW>[;<…>]
//
// The sample files are not in the repository. On a phone, push them to /sdcard/Download/ first.
// Tests without a path are skipped.
//
// A compression the decoder does not support must be reported as RawUnsupportedCompressionException
// with the name of the format. Thumbnail and metadata of such a file stay readable, and decodable
// files are unaffected. When a LibRaw update adds support for a format, the first group fails: move
// that sample to RAW_SUPPORTED.

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/native/raw_bridge.dart';
import 'package:lightkiln/services/app/user_error.dart';

const _unsupported = String.fromEnvironment('RAW_UNSUPPORTED');
const _supported = String.fromEnvironment('RAW_SUPPORTED');

List<String> _paths(String s) => [
  for (final p in s.split(';'))
    if (p.trim().isNotEmpty) p.trim(),
];

String _name(String path) => path.split(RegExp(r'[\\/]')).last;

void main() {
  final unsupported = _paths(_unsupported), supported = _paths(_supported);

  test('LibRaw version', () {
    // ignore: avoid_print
    print('LibRaw ${RawBridge.libRawVersion()}');
  });

  group('unsupported compression', skip: unsupported.isEmpty ? 'RAW_UNSUPPORTED not given' : false, () {
    for (final path in unsupported) {
      test('${_name(path)}: all three decoders throw RawUnsupportedCompressionException; thumbnail and metadata are readable', () async {
        for (final decode in [RawBridge.decodePreviewFast, RawBridge.decodePreview, RawBridge.decodeFull]) {
          Object? error;
          try {
            await decode(path);
          } catch (e) {
            error = e;
          }
          expect(error, isA<RawUnsupportedCompressionException>(), reason: '$error');
          final e = error! as RawUnsupportedCompressionException;
          expect(e.compression, isNotEmpty);
          expect(e.compression, isNot('unknown'), reason: 'a known format should have a name');
          // The message for the user contains the file name. Translations are not loaded, so tr
          // returns the key and only the key and arguments are checked.
          final message = userErrorMessage(e, path: path);
          expect(message.key, kRawUnsupportedCompressionKey);
          expect(message.args, [_name(path), e.compression]);
          // ignore: avoid_print
          print('${_name(path)} → $e');
        }
        final meta = await RawBridge.readMetadata(path);
        expect(meta.cameraModel, isNotEmpty);
        expect(meta.s0Width, greaterThan(0));
        // Embedded thumbnails are usually JPEG. The native side returns the data without a size.
        final thumb = await RawBridge.extractThumbnail(path);
        expect(thumb.pixels.lengthInBytes, greaterThan(1000));
        // ignore: avoid_print
        print(
          '${_name(path)}: ${meta.cameraModel} ${meta.s0Width}×${meta.s0Height}, '
          ' thumbnail ${thumb.pixels.lengthInBytes} bytes${thumb.isJpegEncoded ? ' (JPEG)' : ''}',
        );
      });
    }
  });

  group('decodable files are unaffected', skip: supported.isEmpty ? 'RAW_SUPPORTED not given' : false, () {
    for (final path in supported) {
      test(_name(path), () async {
        final image = await RawBridge.decodePreviewFast(path);
        expect(image.width > 0 && image.height > 0, isTrue);
        expect(image.bitsPerChannel, 16);
        // ignore: avoid_print
        print('${_name(path)}: ${image.width}×${image.height} (half size)');
      });
    }
  });

  test('a file that cannot be opened still throws RawDecodeException, not unsupported compression', () async {
    Object? error;
    try {
      await RawBridge.decodePreviewFast('does_not_exist.NEF');
    } catch (e) {
      error = e;
    }
    expect(error, isA<RawDecodeException>());
    expect(error, isNot(isA<RawUnsupportedCompressionException>()));
  });
}
