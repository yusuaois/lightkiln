// 在 Lensfun 的数据库里找照片用的机身和镜头。
// 找镜头的规则移植自 Lensfun（LGPL-3.0，https://lensfun.github.io）
//
// 宁可说没有，也不配一支别的：照片里镜头名的每一个词都要在库的名字里，写着的焦距、光圈也要对得上。

import 'package:flutter/foundation.dart';

import 'lens_fit.dart';

/// 名字里写着的最短、最长焦距和最大光圈，没有写的是 0
typedef LensNumbers = ({double minFocal, double maxFocal, double aperture});

const LensNumbers _noNumbers = (minFocal: 0, maxFocal: 0, aperture: 0);

/// 库里的一台机身
@immutable
final class LensfunCamera {
  /// 厂名、型号的几种写法
  final List<String> makers, models;
  final String mount;

  /// 裁切系数
  final double crop;

  const LensfunCamera({required this.makers, required this.models, required this.mount, required this.crop});

  /// 镜头固定在机身上：库里这种卡口的名字用小写字母开头
  bool get hasFixedLens => mount.isNotEmpty && mount[0] != mount[0].toUpperCase();
}

/// 库里的一支镜头。同一支镜头在几种传感器上标定过的，库里有几条
@immutable
final class LensfunLens {
  /// 厂名、镜头名的几种写法，第一个是正名
  final List<String> makers, models;

  /// 能装的卡口，小写
  final List<String> mounts;

  /// 标定用的机身的裁切系数、长边 ÷ 短边
  final double crop, aspect;

  /// 焦距、光圈：库里写着的，没有写就从名字里读
  final LensNumbers numbers;

  /// 这一条管得到的焦距。没有写，或者标定过的焦距不在里面（带增距镜的）时用标定过的
  final double minFocal, maxFocal;

  /// [models] 分成的词
  final List<List<String>> words;

  final List<FocalCalibration> distortion, tca;
  final List<VignettingCalibration> vignetting;

  const LensfunLens._({
    required this.makers,
    required this.models,
    required this.mounts,
    required this.crop,
    required this.aspect,
    required this.numbers,
    required this.minFocal,
    required this.maxFocal,
    required this.words,
    required this.distortion,
    required this.tca,
    required this.vignetting,
  });

  /// [written]：库里另外写着的焦距、光圈（没有写的是 0）
  factory LensfunLens({
    required List<String> makers,
    required List<String> models,
    required List<String> mounts,
    required double crop,
    required double aspect,
    LensNumbers written = _noNumbers,
    List<FocalCalibration> distortion = const [],
    List<FocalCalibration> tca = const [],
    List<VignettingCalibration> vignetting = const [],
  }) {
    double or(double a, double b) => a > 0 ? a : b;
    final named = lensNumbers(models.first);
    final minFocal = or(written.minFocal, named.minFocal);
    final numbers = (
      minFocal: minFocal,
      maxFocal: or(written.maxFocal, or(named.maxFocal, minFocal)),
      aperture: or(written.aperture, named.aperture),
    );
    final focals = [
      for (final e in distortion) e.focal,
      for (final e in tca) e.focal,
      for (final e in vignetting) e.focal,
    ]..sort();
    final calibrated =
        focals.isNotEmpty &&
        (minFocal == 0 || focals.first < minFocal * 0.97 || focals.last > numbers.maxFocal * 1.03);
    return LensfunLens._(
      makers: makers,
      models: models,
      mounts: [for (final m in mounts) m.toLowerCase()],
      crop: crop,
      aspect: aspect,
      numbers: numbers,
      minFocal: calibrated ? focals.first : numbers.minFocal,
      maxFocal: calibrated ? focals.last : numbers.maxFocal,
      words: [for (final m in models) lensWords(m)],
      distortion: distortion,
      tca: tca,
      vignetting: vignetting,
    );
  }

  /// 就叫 [pattern] 这个名字：一字不差，或者只多出厂名。[pattern] 只有数字时厂名也不能多
  bool isNamed(List<String> pattern) {
    final extra = _numbersOnly(pattern) ? const <String>{} : {for (final m in makers) ...lensWords(m)};
    return words.any((w) {
      final left = [...w];
      return pattern.every(left.remove) && left.every(extra.contains);
    });
  }

  /// 拍摄焦距在这支镜头的范围里（±3 %）。焦距不知道时只有定焦算
  bool covers(double focal) {
    if (minFocal <= 0) return false;
    if (focal <= 0) return minFocal == maxFocal;
    return minFocal * 0.97 <= focal && focal <= maxFocal * 1.03;
  }
}

/// 读进来的数据库
@immutable
final class LensfunData {
  final List<LensfunCamera> cameras;
  final List<LensfunLens> lenses;

  /// 卡口（小写）→ 转接之后还能用哪些卡口的镜头（小写）
  final Map<String, List<String>> compatibleMounts;

  /// 读不了、跳过的文件
  final List<String> skipped;

  const LensfunData({
    required this.cameras,
    required this.lenses,
    required this.compatibleMounts,
    this.skipped = const [],
  });

  List<String> _compatible(LensfunCamera c) => compatibleMounts[c.mount.toLowerCase()] ?? const [];
}

// ── 名字 ──

const _number = r'(\d+(?:\.\d+)?)';
const _range = '$_number(?:\\s*-\\s*$_number)?';

/// 光圈在前：1:2.8/24-70、1:4-5.6 50-200mm
final _ratioFirst = RegExp('1:$_range(?:\\s+|/)$_range');

/// 24-70mm f/2.8、35mmF1.4、70-210mm 1:3.5
final _withMm = RegExp('$_range\\s*mm\\s*[,/]?\\s*(?:f\\s*/?\\s*|1:|/f)?\\s*$_number?', caseSensitive: false);

/// 20-60/F3.5-5.6。没有 f、后一个更大的是光圈在前：2/35
final _slash = RegExp('$_range\\s*/\\s*(f?)$_range', caseSensitive: false);

/// 24-70 f2.8
final _plain = RegExp('$_range\\s*f/?$_number', caseSensitive: false);
final _aperture = RegExp('(?:f\\s*/?\\s*|1:)$_number', caseSensitive: false);

/// 名字里写着的焦距和最大光圈
LensNumbers lensNumbers(String name) {
  final n = name.replaceAll('\u2013', '-');
  LensNumbers of(String min, String? max, String? aperture) => (
    minFocal: double.parse(min),
    maxFocal: double.parse(max ?? min),
    aperture: aperture == null ? 0 : double.parse(aperture),
  );
  final r = _ratioFirst.firstMatch(n);
  if (r != null && !_withMm.hasMatch(n.substring(0, r.start))) return of(r[3]!, r[4], r[1]);
  final m = _withMm.firstMatch(n);
  if (m != null) return of(m[1]!, m[2], m[3] ?? _aperture.firstMatch(n)?[1]);
  final s = _slash.firstMatch(n);
  if (s != null) {
    return s[3]!.isEmpty && double.parse(s[4]!) > double.parse(s[1]!) ? of(s[4]!, s[5], s[1]) : of(s[1]!, s[2], s[4]);
  }
  final p = _plain.firstMatch(n);
  return p == null ? _noNumbers : of(p[1]!, p[2], p[3]);
}

final _word = RegExp(r'\d[\d.]*|\p{L}+|[*+]', unicode: true);
final _wholeNumber = RegExp(r'^\d+\.0$');

/// 名字分成词，照 Lensfun 的 Split：数字（带小数点）、字母各成一段，标点只留 + 和 *；去掉末尾的 .0、单独的 f。排好序。
/// 比它多一条：mmf 当 mm（XF18-55mmF2.8-4 里两个词连着写）
List<String> lensWords(String name) {
  final out = <String>[];
  for (final m in _word.allMatches(name.toLowerCase())) {
    var w = m[0]!;
    if (_startsWithDigit(w)) {
      w = w.replaceFirst(RegExp(r'\.+$'), '');
      if (_wholeNumber.hasMatch(w)) w = w.substring(0, w.length - 2);
    } else if (w == 'f') {
      continue;
    } else if (w == 'mmf') {
      w = 'mm';
    }
    out.add(w);
  }
  return out..sort();
}

bool _startsWithDigit(String w) => w.codeUnitAt(0) >= 0x30 && w.codeUnitAt(0) <= 0x39;

/// 只有数字：尼康单反只记「24.0-70.0 mm f/2.8」
bool _numbersOnly(List<String> pattern) => pattern.every((w) => w == 'mm' || _startsWithDigit(w));

/// [pattern] 的每个词都要在 [words] 里（次数也够），否则是 0；一字不差是 100
int _similarity(List<String> pattern, List<String> words) {
  if (pattern.isEmpty) return 0;
  final left = [...words];
  if (!pattern.every(left.remove)) return 0;
  return 200 * pattern.length ~/ (pattern.length + words.length);
}

final _series = RegExp(r'\s*\|\s*(Art|Contemporary|Sports)\b.*$', caseSensitive: false);
final _modelCode = RegExp(r'\s+[A-Z]\d{3}[A-Z]?$');

/// 同一个名字依次试的写法。适马的系列要留着：同样的焦距、光圈，Contemporary 和 Sports 是两支，库里写成「| Art 017」
/// 「Art」「| A」三种。腾龙末尾的型号（A007）库里没有
List<String> lensSpellings(String name) {
  final m = _series.firstMatch(name);
  if (m != null) {
    final head = name.substring(0, m.start), series = m[1]!;
    return [name, '$head $series', '$head ${series[0]}'];
  }
  final bare = name.replaceFirst(_modelCode, '');
  return [name, if (bare != name) bare];
}

// ── 找 ──

String _firstWord(String s) => s.trim().toLowerCase().split(_space).first;
String _squeeze(String s) => s.toLowerCase().replaceAll(_space, '');
final _space = RegExp(r'\s+');

/// 照片的机身在库里是哪一台：厂名只比第一个词；型号去掉空格、不分大小写，带不带厂名都认
LensfunCamera? findLensfunCamera(LensfunData data, String make, String model) {
  final mk = _firstWord(make), n = _squeeze(model);
  final forms = {n, '$mk$n', if (mk.isNotEmpty && n.startsWith(mk)) n.substring(mk.length)};
  for (final c in data.cameras) {
    if (mk.isNotEmpty && !c.makers.any((x) => _firstWord(x) == mk)) continue;
    if (c.models.any((x) => forms.contains(_squeeze(x)))) return c;
  }
  return null;
}

/// 照片的镜头在库里是哪一支。[names]：依次试的名字；[focal]：拍摄的焦距，不知道是 0
LensfunLens? findLensfunLens(LensfunData data, LensfunCamera camera, List<String> names, double focal) {
  if (camera.hasFixedLens) return _fixedLens(data, camera, focal);
  final mounts = {camera.mount.toLowerCase(), ...data._compatible(camera)};
  final lenses = [
    for (final l in data.lenses)
      if (l.covers(focal) && l.mounts.any(mounts.contains)) l,
  ];
  for (final name in names) {
    for (final n in lensSpellings(name)) {
      final pattern = lensWords(n);
      // 库里有就叫这个名字的，只能是它：没有管得到这台机身的标定时，也不拿名字更长的另一支顶
      final named = [...lenses.where((l) => l.isNamed(pattern))];
      if (named.isNotEmpty) return _best(data, camera, n, named, exact: true);
      final lens = _best(data, camera, n, lenses, exact: false);
      if (lens != null) return lens;
    }
  }
  return null;
}

/// 镜头固定的机身不看名字：取名字最短的那一条，长的是加了转接镜的
LensfunLens? _fixedLens(LensfunData data, LensfunCamera camera, double focal) {
  final mount = camera.mount.toLowerCase();
  LensfunLens? best;
  int shorter(String a, String b) => a.length != b.length ? a.length - b.length : a.compareTo(b);
  for (final l in data.lenses) {
    if (!l.mounts.contains(mount) || !_fitsSensor(camera, l)) continue;
    if (best == null || shorter(l.models.first, best.models.first) < 0) best = l;
  }
  return best != null && best.covers(focal) ? best : null;
}

/// [lenses] 里最像 [name] 的一支。[exact]：它们就叫这个名字
LensfunLens? _best(
  LensfunData data,
  LensfunCamera camera,
  String name,
  List<LensfunLens> lenses, {
  required bool exact,
}) {
  final pattern = lensWords(name);
  final numbers = lensNumbers(name);
  // 没有同时写着焦距和光圈的名字（「24-70mm」）说不清是哪一支
  if (!exact && (numbers.minFocal == 0 || numbers.aperture == 0)) return null;
  final compatible = data._compatible(camera);
  final found = <({LensfunLens lens, int score, int order})>[];
  for (final (i, l) in lenses.indexed) {
    final score = _score(l, camera, compatible, pattern, numbers, exact);
    if (score > 0) found.add((lens: l, score: score, order: i));
  }
  if (found.isEmpty) return null;
  found.sort((a, b) {
    if (a.score != b.score) return b.score - a.score;
    final byName = a.lens.models.first.compareTo(b.lens.models.first);
    return byName != 0 ? byName : a.order - b.order;
  });
  // 只有数字的名字，同厂常有两三代一样数字的：只剩一支才用
  if (!exact && _numbersOnly(pattern) && {for (final f in found) f.lens.models.first}.length > 1) return null;
  return found.first.lens;
}

/// 标定用的传感器不比机身的小：机身大出 4 % 以上时，画面的角上没有标定过
bool _fitsSensor(LensfunCamera camera, LensfunLens lens) => camera.crop >= lens.crop * 0.96;

/// 照 Lensfun 的 MatchScore：裁切系数、写着的焦距两头和最大光圈、卡口、名字有多像，厂名不算。0 是不是这一支。
/// 就叫这个名字的（[exact]）不比写着的数：库里有几条的光圈写错了
int _score(
  LensfunLens lens,
  LensfunCamera camera,
  List<String> compatible,
  List<String> pattern,
  LensNumbers numbers,
  bool exact,
) {
  if (!_fitsSensor(camera, lens)) return 0;
  final r = camera.crop / lens.crop;
  var score = switch (r) {
    >= 1.41 => 2,
    >= 1.31 => 4,
    >= 1.21 => 6,
    >= 1.11 => 8,
    >= 1.01 => 10,
    >= 1 => 5,
    _ => 3,
  };
  if (!exact) {
    final have = lens.numbers;
    for (final (a, b) in [
      (numbers.minFocal, have.minFocal),
      (numbers.maxFocal, have.maxFocal),
      (numbers.aperture, have.aperture),
    ]) {
      if (a == 0 || b == 0) continue;
      if (!(a / b > 0.99 && a / b < 1.01)) return 0;
      score += 10;
    }
  }
  if (lens.mounts.contains(camera.mount.toLowerCase())) {
    score += 10;
  } else if (compatible.any(lens.mounts.contains)) {
    score += 9;
  } else {
    return 0;
  }
  var like = 0;
  for (final w in lens.words) {
    final s = _similarity(pattern, w);
    if (s > like) like = s;
  }
  if (like == 0) return 0;
  final byName = like * 4 ~/ 10;
  return score + (byName > 1 ? byName : 1);
}

/// 同一支镜头的几条里，有这一种标定（[has]）、传感器和机身最接近的那条：小传感器的那条往往缺色差或者暗角
LensfunLens? closestCalibrated(
  LensfunData data,
  LensfunCamera camera,
  LensfunLens lens,
  double focal,
  bool Function(LensfunLens) has,
) {
  final mounts = {camera.mount.toLowerCase(), ...data._compatible(camera)};
  LensfunLens? best;
  for (final l in data.lenses) {
    if (l.models.first != lens.models.first || l.makers.firstOrNull != lens.makers.firstOrNull) continue;
    if (!has(l) || !_fitsSensor(camera, l) || !l.mounts.any(mounts.contains) || !l.covers(focal)) continue;
    if (best == null || l.crop > best.crop) best = l;
  }
  return best;
}
