import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// Loads the real Roboto to measure text widths, because every glyph of the test font is a much
/// wider square. Skips the test and returns false when the font files are missing.
Future<bool> loadRoboto(WidgetTester tester) async {
  final root = Platform.environment['FLUTTER_ROOT'];
  final dir = Directory(p.join('$root', 'bin', 'cache', 'artifacts', 'material_fonts'));
  // The case of the file names differs between SDK versions.
  final fonts = {
    if (dir.existsSync())
      for (final f in dir.listSync().whereType<File>()) p.basename(f.path).toLowerCase(): f,
  };
  final weights = [for (final weight in ['regular', 'medium', 'bold']) fonts['roboto-$weight.ttf']];
  if (weights.contains(null)) {
    markTestSkipped('Roboto font files not found');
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
