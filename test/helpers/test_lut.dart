import 'dart:io';

import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'package:lightkiln/render/cache/lut_texture_cache.dart';

/// A `.cube` file in the LUT library folder. It is deleted at the end of the test, and
/// [LutTextureCache] is cleared.
///
/// The host has no path_provider implementation, so the folder is a temporary one. On a device the
/// mock has no effect and the real folder is used.
class TestLut {
  TestLut._(this.name, this._file);

  /// Name for `DevelopParams.lutNameA` and `lutNameB`.
  final String name;
  final File _file;

  static Future<TestLut> create({(double, double, double) gains = (0.9, 0.8, 0.7)}) async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final temp = await Directory.systemTemp.createTemp('lightkiln_lut_');
    messenger.setMockMethodCallHandler(channel, (_) async => temp.path);
    final name = 'lightkiln_test_${DateTime.now().microsecondsSinceEpoch}';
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

  /// Whether a render has loaded it.
  bool get loaded => LutTextureCache.instance.peek(name) != null;

  /// Replaces the content under the same name. The next use loads it again.
  void replace((double, double, double) gains) {
    _write(gains);
    LutTextureCache.instance.invalidate(name);
  }

  /// Swaps red and blue, then multiplies each channel by its gain.
  void _write((double, double, double) gains) => _file.writeAsStringSync(
    [
      'LUT_3D_SIZE 2',
      for (var b = 0; b < 2; b++)
        for (var g = 0; g < 2; g++)
          for (var r = 0; r < 2; r++) '${b * gains.$1} ${g * gains.$2} ${r * gains.$3}',
    ].join('\n'),
  );
}
