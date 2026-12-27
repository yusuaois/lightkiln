import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/services/debug/save_log.dart';
import 'package:lightkiln/utils/monotonic.dart';

import '../helpers/log_lines.dart';

void main() {
  late SaveLog log;
  var now = Duration.zero;

  setUp(() {
    log = SaveLog();
    debugMonotonicNow = () => now += const Duration(milliseconds: 500);
    addTearDown(() => debugMonotonicNow = null);
  });

  EditDocument exposed(double exposure) => EditDocument(
    source: const SourceInfo(600, 400),
    develop: DevelopParams(exposure: exposure),
  );

  test('while a photo is edited: the first save, then a line every 30 seconds with the number of saves', () async {
    final lines = await logLines(() {
      for (var i = 1; i <= 150; i++) {
        log
          ..add('/a/x.nef', exposed(i / 100))
          ..report();
      }
      log.report(now: true);
    });
    expect(lines, [
      '[Sidecar] saved "x.nef": exposure 0.01',
      '[Sidecar] saved "x.nef" 60 times: exposure 0.61',
      '[Sidecar] saved "x.nef" 60 times: exposure 1.21',
      '[Sidecar] saved "x.nef" 29 times: exposure 1.50',
    ]);
  });

  test('up to three photos by name, more as a number', () async {
    final lines = await logLines(() {
      log
        ..add('a.nef', exposed(1))
        ..add('b.nef', null)
        ..report(now: true)
        ..report(now: true);
      for (var i = 0; i < 500; i++) {
        log.add('$i.nef', exposed(1));
      }
      log.report();
    });
    expect(lines, [
      '[Sidecar] saved "a.nef": exposure 1.00',
      '[Sidecar] saved "b.nef": nothing left, file deleted',
      '[Sidecar] saved 500 photos',
    ]);
  });
}
