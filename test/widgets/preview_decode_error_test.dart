// 预览区的解码失败提示：RAW 用的是解码器不支持的压缩格式时，显示的是「文件名 + 不支持这种压缩格式」
// （翻译键 rawUnsupportedCompression，参数是文件名和格式的名字），不是异常的 toString；别的解码错误照旧原样显示。
//
// 测试里没有加载翻译，tr 返回键本身：这里确认预览区走的是 userErrorText、把当前文件的路径交给了它；键对应的
// 文字和参数在 test/services/user_error_test.dart 里查。

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/native/raw_bridge.dart';
import 'package:e4pix/services/app/user_error.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/preview/preview_area.dart';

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
  const path = '/sdcard/Download/DSC_0001.NEF';

  testWidgets('不支持的压缩格式：显示的是带文件名的说明，不是异常的 toString', (tester) async {
    final error = RawUnsupportedCompressionException('Nikon High Efficiency (HE / HE*)');
    await _pump(tester, error, path);
    // 标题仍是「解码失败」
    expect(find.text('decodeFailed'), findsOneWidget);
    // 正文 = userErrorText(错误, 当前文件)：没有加载翻译时就是键
    expect(userErrorMessage(error, path: path).args, ['DSC_0001.NEF', 'Nikon High Efficiency (HE / HE*)']);
    expect(find.text(userErrorText(error, path: path)), findsOneWidget);
    expect(find.text(kRawUnsupportedCompressionKey), findsOneWidget);
    expect(find.textContaining('RawDecodeException'), findsNothing);
    expect(find.text(error.toString()), findsNothing);
  });

  testWidgets('别的解码错误：原样显示', (tester) async {
    final error = RawDecodeException(-2, 'Unsupported file format or not RAW file');
    await _pump(tester, error, path);
    expect(find.text('decodeFailed'), findsOneWidget);
    expect(find.text(error.toString()), findsOneWidget);
    expect(find.text(kRawUnsupportedCompressionKey), findsNothing);
  });
}
