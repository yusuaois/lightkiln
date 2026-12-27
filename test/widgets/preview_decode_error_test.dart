// Decode error message in the preview area. For a RAW whose compression the decoder does not
// support, it shows the file name and that the compression is not supported (translation key
// rawUnsupportedCompression, with the file name and the name of the format as arguments), not the
// toString of the exception. A damaged photo has a message too. Other errors are shown as they are.
//
// The test loads no translations, so tr returns the key. It checks that the preview area uses
// userErrorText and passes the path of the current file. The text and arguments of the key are
// checked in test/services/user_error_test.dart.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/native/raw_bridge.dart';
import 'package:lightkiln/services/app/user_error.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/preview/preview_area.dart';

class _Failing extends ImageNotifier {
  _Failing(this.error);
  final Object error;

  @override
  Future<DecodedImageState?> build() async => throw error;
}

class _Path extends ActiveFilePathNotifier {
  _Path(this.path);
  final String path;

  @override
  String? build() => path;
}

Future<void> _pump(WidgetTester tester, Object error, String path) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        imageNotifierProvider.overrideWith(() => _Failing(error)),
        activeFilePathProvider.overrideWith(() => _Path(path)),
      ],
      child: const MaterialApp(home: Scaffold(body: PreviewArea())),
    ),
  );
  await tester.pump();
  await tester.pump();
}

void main() {
  const path = '/sdcard/Download/DSC_0001.DNG';

  testWidgets('unsupported compression: shows an explanation with the file name and not the toString of the exception', (tester) async {
    final error = RawUnsupportedCompressionException('JPEG XL mosaic DNG');
    await _pump(tester, error, path);
    // The title is still that decoding failed.
    expect(find.text('decodeFailed'), findsOneWidget);
    // The body is userErrorText(error, current file), which is the key when no translations are
    // loaded.
    expect(userErrorMessage(error, path: path).args, ['DSC_0001.DNG', 'JPEG XL mosaic DNG']);
    expect(find.text(userErrorText(error, path: path)), findsOneWidget);
    expect(find.text(kRawUnsupportedCompressionKey), findsOneWidget);
    expect(find.textContaining('RawDecodeException'), findsNothing);
    expect(find.text(error.toString()), findsNothing);
  });

  testWidgets('damaged photo: shows an explanation', (tester) async {
    await _pump(tester, Exception('Invalid image data'), path);
    expect(find.text('decodeFailed'), findsOneWidget);
    expect(find.text(kPhotoUnreadableKey), findsOneWidget);
  });

  testWidgets('other decode errors: shown as they are', (tester) async {
    final error = RawDecodeException(-100007, 'Out of memory');
    await _pump(tester, error, path);
    expect(find.text('decodeFailed'), findsOneWidget);
    expect(find.text(error.toString()), findsOneWidget);
    expect(find.text(kRawUnsupportedCompressionKey), findsNothing);
  });
}
