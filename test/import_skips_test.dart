// How many chosen photos were not imported. Must agree with the function that filters them; edit
// files and photos already listed do not count.
import 'dart:math' as math;

import 'package:lightkiln/core/constants/raw_formats.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('reason for each import mode', () {
    const paths = [
      ...['/p/a.arw', '/p/a.jpg', '/p/A.png', '/p/b.jpg', '/p/c.heic'],
      ...['/p/a.arw.lightkiln.json', '/p/a.arw.e4pix.json', '/p/a.xmp'],
    ];
    expect(importSkips(paths, ImportMode.rawPriority), {ImportSkip.rawTwin: 2, ImportSkip.unsupported: 1});
    expect(importSkips(paths, ImportMode.rawOnly), {ImportSkip.notRaw: 3, ImportSkip.unsupported: 1});
    expect(importSkips(paths, ImportMode.all), {ImportSkip.unsupported: 1});
    expect(importSkips(paths, ImportMode.rawPriority, listed: {'/p/a.jpg'}), {
      ImportSkip.rawTwin: 1,
      ImportSkip.unsupported: 1,
    });
  });

  test('the same name in another folder is another photo', () {
    const paths = ['/raw/a.arw', '/raw/a.jpg', '/edited/A.jpg', r'C:\raw\b.nef', r'C:\raw\B.JPG', r'C:\edited\b.jpg'];
    const kept = ['/raw/a.arw', '/edited/A.jpg', r'C:\raw\b.nef', r'C:\edited\b.jpg'];
    expect(filterByImportMode(paths, ImportMode.rawPriority), kept);
    expect(importSkips(paths, ImportMode.rawPriority), {ImportSkip.rawTwin: 2});
  });

  test('for any choice, imported plus skipped equals chosen', () {
    final rng = math.Random(7);
    const names = ['a', 'b', 'C', 'c'];
    const exts = [
      ...['.arw', '.ARW', '.jpg', '.JPEG', '.png', '.heic', '.mp4', '.xmp'],
      ...['.arw.lightkiln.json', '.arw.e4pix.json'],
    ];
    for (var i = 0; i < 500; i++) {
      final paths = {
        for (var k = rng.nextInt(12); k > 0; k--)
          '/p${rng.nextInt(2)}/${names[rng.nextInt(4)]}${exts[rng.nextInt(exts.length)]}',
      }.toList();
      final listed = {for (final path in paths) if (rng.nextInt(4) == 0) path};
      for (final mode in ImportMode.values) {
        final kept = filterByImportMode(paths, mode);
        final skips = importSkips(paths, mode, listed: listed);
        final quiet = paths.where(
          (path) => !kept.contains(path) && (listed.contains(path) || path.endsWith('.xmp') || path.endsWith('.json')),
        );
        final counted = skips.values.fold(0, (a, b) => a + b);
        expect(kept.length + quiet.length + counted, paths.length, reason: '$mode $paths');
        if (mode != ImportMode.rawPriority) expect(skips, isNot(contains(ImportSkip.rawTwin)));
        if (mode != ImportMode.rawOnly) expect(skips, isNot(contains(ImportSkip.notRaw)));
        if (!kept.any(RawFormats.isRaw)) expect(skips, isNot(contains(ImportSkip.rawTwin)));
      }
    }
  });
}
