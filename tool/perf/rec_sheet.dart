// Contact sheet of a recorded scene, run on the host: fvm dart run tool/perf/rec_sheet.dart <scene
// folder> [folder of the same scene in the baseline]
//
// Reads `<scene>/timeline.json` and the `frames/*.png` with the pointer marker, and puts them
// together as `sheet.png`. The line above each frame has its index, the label of the grab, the
// milliseconds since the start and the state. With a baseline folder it also writes
// `sheet_vs_base.png`, paired by label, with the baseline on the left.
import 'dart:convert';
import 'dart:io';

import 'package:image/image.dart' as img;

const _thumbW = 320;
const _cols = 4;
const _strip = 18;

List<Map<String, dynamic>> _shots(String dir) {
  final t = jsonDecode(File('$dir/timeline.json').readAsStringSync()) as Map<String, dynamic>;
  return [for (final s in t['shots'] as List) s as Map<String, dynamic>];
}

img.Image? _thumb(String dir, Map<String, dynamic> s) {
  final f = File('$dir/frames/${s['file']}.png');
  if (!f.existsSync()) return null;
  final im = img.decodePng(f.readAsBytesSync());
  return im == null ? null : img.copyResize(im, width: _thumbW);
}

img.Image _cell(img.Image? t, String label, int h) {
  final c = img.Image(width: _thumbW, height: h + _strip);
  img.fill(c, color: img.ColorRgb8(24, 24, 24));
  if (t != null) img.compositeImage(c, t, dstY: _strip);
  img.drawString(c, label, font: img.arial14, x: 3, y: 2, color: img.ColorRgb8(255, 255, 255));
  return c;
}

void main(List<String> args) {
  final dir = args[0];
  final shots = _shots(dir);
  final thumbs = [for (final s in shots) _thumb(dir, s)];
  final h = thumbs.whereType<img.Image>().fold<int>(0, (m, t) => t.height > m ? t.height : m);
  final rows = (shots.length + _cols - 1) ~/ _cols;
  final sheet = img.Image(width: _cols * _thumbW, height: rows * (h + _strip));
  img.fill(sheet, color: img.ColorRgb8(0, 0, 0));
  for (var i = 0; i < shots.length; i++) {
    final s = shots[i];
    final cell = _cell(thumbs[i], '$i ${s['label']} ${s['t']}ms ${s['state']}', h);
    img.compositeImage(sheet, cell, dstX: (i % _cols) * _thumbW, dstY: (i ~/ _cols) * (h + _strip));
  }
  File('$dir/sheet.png').writeAsBytesSync(img.encodePng(sheet));
  if (args.length < 2) return;
  final base = args[1];
  final bs = _shots(base);
  final pairs = <(Map<String, dynamic>, Map<String, dynamic>)>[];
  final used = <int>{};
  for (final s in shots) {
    final j = bs.indexWhere((b) => b['label'] == s['label']);
    if (j < 0 || !used.add(j)) continue;
    pairs.add((bs[j], s));
  }
  final out = img.Image(width: 2 * _thumbW, height: pairs.length * (h + _strip));
  img.fill(out, color: img.ColorRgb8(0, 0, 0));
  for (final (k, (b, s)) in pairs.indexed) {
    img.compositeImage(out, _cell(_thumb(base, b), 'base ${b['label']} ${b['t']}ms ${b['state']}', h), dstY: k * (h + _strip));
    img.compositeImage(out, _cell(_thumb(dir, s), 'new ${s['label']} ${s['t']}ms ${s['state']}', h),
        dstX: _thumbW, dstY: k * (h + _strip));
  }
  File('$dir/sheet_vs_base.png').writeAsBytesSync(img.encodePng(out));
}
