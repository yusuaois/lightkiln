import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Deletes the temporary directory [dir] from **inside** the body of a `testWidgets` test and
/// returns whether it is gone.
///
/// File reads that the app started in the fake-clock zone without awaiting them, such as reading
/// the bytes of an opened photo, only advance while `runAsync` and `pump` alternate. Until they
/// finish the file stays open and Windows cannot delete it, and after the test (`addTearDown` runs
/// outside the fake-clock zone) they never finish. This alternates and retries for up to [ms]
/// milliseconds of real time.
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

/// Deletes the temporary directory [dir] of an ordinary `test`; await it in `addTearDown`. Windows
/// cannot delete it while an unawaited read of the app holds a file open, so this retries for up to
/// [ms] milliseconds.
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
