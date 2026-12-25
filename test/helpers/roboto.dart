import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 用真的 Roboto 量字宽（测试字体的每个字都是方的，宽得多）；找不到字体文件时跳过这一条，回 false
Future<bool> loadRoboto(WidgetTester tester) async {
  final root = Platform.environment['FLUTTER_ROOT'];
  final dir = Directory(p.join('$root', 'bin', 'cache', 'artifacts', 'material_fonts'));
  // 不同版本的 SDK 里文件名的大小写不一样
  final fonts = {
    if (dir.existsSync())
      for (final f in dir.listSync().whereType<File>()) p.basename(f.path).toLowerCase(): f,
  };
  final weights = [for (final weight in ['regular', 'medium', 'bold']) fonts['roboto-$weight.ttf']];
  if (weights.contains(null)) {
    markTestSkipped('没有 Roboto 的字体文件');
    return false;
  }
  await tester.runAsync(() {
    final loader = FontLoader('Roboto');
    for (final font in weights) {
      loader.addFont(Future.value(ByteData.sublistView(font!.readAsBytesSync())));
    }
    return loader.load();
  });
  return true;
}
