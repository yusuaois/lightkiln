import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 在 `testWidgets` 的测试体**里面**删掉测试建的临时目录 [dir]，返回删掉了没有。
///
/// 产品在假时钟区里开始、没有 await 的文件读写（例如打开图之后读图的字节）只有在 `runAsync` 与 `pump` 交替时才往下
/// 走，走完之前文件一直开着，Windows 上删不掉；测试结束之后（`addTearDown` 在假时钟区外面跑）它再也走不完。这里
/// 交替着试删，最多 [ms] 毫秒（真实时间）
Future<bool> deleteTempDirIn(WidgetTester tester, Directory dir, {int ms = 3000}) async {
  final sw = Stopwatch()..start();
  while (true) {
    try {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
      return true;
    } on FileSystemException catch (_) {
      if (sw.elapsedMilliseconds > ms) return false;
    }
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await tester.pump();
  }
}

/// 普通的 `test` 里删掉临时目录 [dir]（在 `addTearDown` 里等它）：产品开始了、没有 await 的读还开着文件时，Windows 上
/// 删不掉，等一下再试，最多 [ms] 毫秒
Future<void> deleteTempDir(Directory dir, {int ms = 3000}) async {
  final sw = Stopwatch()..start();
  while (true) {
    try {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
      return;
    } on FileSystemException catch (_) {
      if (sw.elapsedMilliseconds > ms) rethrow;
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}
