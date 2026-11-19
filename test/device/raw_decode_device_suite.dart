// RAW 解码错误的设备检查：真实文件走编译好的原生库（LibRaw）。主机的 `flutter test` 里没有原生库，所以放在
// 这里，用 flutter run 跑；文件名故意不以 _test.dart 结尾。
//
//   fvm flutter run test/device/raw_decode_device_suite.dart -d windows \
//     --dart-define=RAW_UNSUPPORTED=<高效压缩的 NEF>[;<…>] --dart-define=RAW_SUPPORTED=<能解的 RAW>[;<…>]
//
// 样张不入库（docs/plan/E4PIX_EXAMPLE/45MP/ 里有 Nikon Z 8 / Z 9 的高效压缩和无损压缩）；手机上先把文件推到
// /sdcard/Download/ 下。不给路径时对应的用例跳过。
//
// 查的是：解码器不支持的压缩格式（LibRaw 0.22：Nikon Z 8 / Z 9 / Z f / Z6III 的 HE / HE*）报
// RawUnsupportedCompressionException、带格式的名字，而不是笼统的「Unsupported file format or not RAW file」；
// 这类文件的缩略图和元数据照常读得出；能解的文件不受影响。LibRaw 升级后如果支持了 HE，第一组会失败：
// 那时把样张移到 RAW_SUPPORTED 里，并更新 CHANGELOG。

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/native/raw_bridge.dart';
import 'package:e4pix/services/app/user_error.dart';

const _unsupported = String.fromEnvironment('RAW_UNSUPPORTED');
const _supported = String.fromEnvironment('RAW_SUPPORTED');

List<String> _paths(String s) => [
  for (final p in s.split(';'))
    if (p.trim().isNotEmpty) p.trim(),
];

String _name(String path) => path.split(RegExp(r'[\\/]')).last;

void main() {
  final unsupported = _paths(_unsupported), supported = _paths(_supported);

  test('LibRaw 版本', () {
    // ignore: avoid_print
    print('LibRaw ${RawBridge.libRawVersion()}');
  });

  group('不支持的压缩格式', skip: unsupported.isEmpty ? '没有给 RAW_UNSUPPORTED' : false, () {
    for (final path in unsupported) {
      test('${_name(path)}：三种解码都报 RawUnsupportedCompressionException；缩略图、元数据读得出', () async {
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
          expect(e.compression, isNot('unknown'), reason: '已知的格式应当有名字');
          // 给用户看的说明带文件名（没有加载翻译时 tr 返回键：这里只看键和参数）
          final message = userErrorMessage(e, path: path);
          expect(message.key, kRawUnsupportedCompressionKey);
          expect(message.args, [_name(path), e.compression]);
          // ignore: avoid_print
          print('${_name(path)} → $e');
        }
        final meta = await RawBridge.readMetadata(path);
        expect(meta.cameraModel, isNotEmpty);
        expect(meta.s0Width, greaterThan(0));
        // 内嵌缩略图一般是 JPEG：原生侧只给数据，不给宽高
        final thumb = await RawBridge.extractThumbnail(path);
        expect(thumb.pixels.lengthInBytes, greaterThan(1000));
        // ignore: avoid_print
        print(
          '${_name(path)}：${meta.cameraModel} ${meta.s0Width}×${meta.s0Height}，'
          '缩略图 ${thumb.pixels.lengthInBytes} 字节${thumb.isJpegEncoded ? '（JPEG）' : ''}',
        );
      });
    }
  });

  group('能解的文件不受影响', skip: supported.isEmpty ? '没有给 RAW_SUPPORTED' : false, () {
    for (final path in supported) {
      test(_name(path), () async {
        final image = await RawBridge.decodePreviewFast(path);
        expect(image.width > 0 && image.height > 0, isTrue);
        expect(image.bitsPerChannel, 16);
        // ignore: avoid_print
        print('${_name(path)}：${image.width}×${image.height}（half size）');
      });
    }
  });

  test('打不开的文件：仍是 RawDecodeException，不说成不支持的压缩格式', () async {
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
