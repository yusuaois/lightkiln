import 'dart:io';

import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'package:e4pix/render/cache/lut_texture_cache.dart';

/// 放在 LUT 库目录里的一个 `.cube` 文件，测试结束时删掉、清空 [LutTextureCache]。
///
/// 主机上没有 path_provider 的实现，指到临时目录；设备上替身不起作用，用它自己的目录
class TestLut {
  TestLut._(this.name, this._file);

  /// 写进 `DevelopParams.lutNameA` / `lutNameB` 的名字
  final String name;
  final File _file;

  static Future<TestLut> create({(double, double, double) gains = (0.9, 0.8, 0.7)}) async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final temp = await Directory.systemTemp.createTemp('e4pix_lut_');
    messenger.setMockMethodCallHandler(channel, (_) async => temp.path);
    final name = 'e4pix_test_${DateTime.now().microsecondsSinceEpoch}';
    final luts = Directory(p.join((await getApplicationSupportDirectory()).path, 'luts'));
    final made = !luts.existsSync();
    final lut = TestLut._(name, File(p.join(luts.path, '$name.cube')));
    addTearDown(() async {
      LutTextureCache.instance.clear();
      messenger.setMockMethodCallHandler(channel, null);
      if (lut._file.existsSync()) lut._file.deleteSync();
      if (made && luts.existsSync() && luts.listSync().isEmpty) luts.deleteSync();
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });
    luts.createSync(recursive: true);
    lut._write(gains);
    return lut;
  }

  /// 装上了（有一次渲染用过它）
  bool get loaded => LutTextureCache.instance.peek(name) != null;

  /// 同一个名字换成别的内容，下一次用到时重新装载
  void replace((double, double, double) gains) {
    _write(gains);
    LutTextureCache.instance.invalidate(name);
  }

  /// 红、蓝对调，再乘上各通道的系数
  void _write((double, double, double) gains) => _file.writeAsStringSync(
    [
      'LUT_3D_SIZE 2',
      for (var b = 0; b < 2; b++)
        for (var g = 0; g < 2; g++)
          for (var r = 0; r < 2; r++) '${b * gains.$1} ${g * gains.$2} ${r * gains.$3}',
    ].join('\n'),
  );
}
