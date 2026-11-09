import '../../core/document/document.dart';

/// 历史条目的标签：比较提交前后的文档，列出改了什么（翻译键，显示时翻译）。
/// 以前由 `HistoryNotifier._diffLabel` 按 v1 参数列出英文名；这里按文档各部分给翻译键
List<String> describeChange(EditDocument before, EditDocument after) {
  final keys = <String>[];
  final a = before.develop, b = after.develop;
  void add(bool changed, String key) {
    if (changed && !keys.contains(key)) keys.add(key);
  }

  if (!identical(a, b)) {
    add(a.exposure != b.exposure, 'exposure');
    add(a.contrast != b.contrast, 'contrast');
    add(a.highlights != b.highlights, 'highlight');
    add(a.shadows != b.shadows, 'shadow');
    add(a.whites != b.whites, 'white');
    add(a.blacks != b.blacks, 'black');
    add(a.temperature != b.temperature, 'whiteBalance');
    add(a.tint != b.tint, 'tint');
    add(a.saturation != b.saturation, 'saturation');
    add(a.vibrance != b.vibrance, 'vibrance');
    add(
      a.sharpenAmount != b.sharpenAmount ||
          a.sharpenRadius != b.sharpenRadius ||
          a.sharpenMasking != b.sharpenMasking,
      'sharpenAmount',
    );
    add(a.denoiseLuma != b.denoiseLuma, 'denoiseLuma');
    add(a.denoiseColor != b.denoiseColor, 'denoiseColor');
    add(
      a.lutNameA != b.lutNameA ||
          a.lutNameB != b.lutNameB ||
          a.lutIntensityA != b.lutIntensityA ||
          a.lutIntensityB != b.lutIntensityB,
      'LUT',
    );
    add(a.curves != b.curves, 'curve');
    add(a.hsl != b.hsl, 'hsl');
    add(a.grain != b.grain, 'grain');
  }
  final g = before.geometry, h = after.geometry;
  if (!identical(g, h)) {
    add(g.orient != h.orient || g.crop != h.crop, 'crop');
    add(g.lens != h.lens, 'lens');
    add(g.perspective != h.perspective, 'perspective');
  }
  if (!identical(before.output, after.output) && before.output != after.output) {
    add(true, 'superResolution');
  }
  if (!identical(before.locals, after.locals)) add(true, 'local');
  if (!identical(before.retouch, after.retouch)) {
    final tools = <String>{
      for (final s in after.retouchStrokes) s.toolId,
      for (final s in before.retouchStrokes) s.toolId,
    };
    final changed = [
      for (final t in tools)
        if (!_sameStrokesOf(before, after, t)) t,
    ];
    for (final t in changed) {
      add(true, _retouchToolTitle(t));
    }
  }
  return keys;
}

bool _sameStrokesOf(EditDocument a, EditDocument b, String toolId) {
  final x = [for (final s in a.retouchStrokes) if (s.toolId == toolId) s];
  final y = [for (final s in b.retouchStrokes) if (s.toolId == toolId) s];
  if (x.length != y.length) return false;
  for (var i = 0; i < x.length; i++) {
    if (!identical(x[i], y[i]) && x[i] != y[i]) return false;
  }
  return true;
}

String _retouchToolTitle(String toolId) => switch (toolId) {
  'clone' => 'spotRemoveTitle',
  'heal' => 'healingTitle',
  'spotHeal' => 'spotHealTitle',
  'history' => 'historyBrushTitle',
  _ => 'history',
};
