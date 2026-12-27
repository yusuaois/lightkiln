// Finds the camera and lens of a photo in the Lensfun database. Lens matching ported from Lensfun
// (LGPL-3.0, https://lensfun.github.io).
//
// Prefers no match over a wrong one: every word of the lens name in the photo must occur in the
// name in the database, and the focal lengths and aperture in it must agree.

import 'package:flutter/foundation.dart';

import 'lens_fit.dart';

/// Shortest and longest focal length and maximum aperture in a name, 0 when missing.
typedef LensNumbers = ({double minFocal, double maxFocal, double aperture});

const LensNumbers _noNumbers = (minFocal: 0, maxFocal: 0, aperture: 0);

/// A camera in the database.
@immutable
final class LensfunCamera {
  /// Spellings of the maker and the model.
  final List<String> makers, models;
  final String mount;

  /// Crop factor.
  final double crop;

  const LensfunCamera({required this.makers, required this.models, required this.mount, required this.crop});

  /// Whether the lens is fixed: the database starts such mount names with a lowercase letter.
  bool get hasFixedLens => mount.isNotEmpty && mount[0] != mount[0].toUpperCase();
}

/// A lens in the database. One calibrated on several sensor sizes has several entries.
@immutable
final class LensfunLens {
  /// Spellings of the maker and the lens name, the official one first.
  final List<String> makers, models;

  /// Mounts it fits, in lowercase.
  final List<String> mounts;

  /// Crop factor and long side ÷ short side of the camera used for calibration.
  final double crop, aspect;

  /// Focal lengths and aperture from the database, or read from the name when it has none.
  final LensNumbers numbers;

  /// Focal lengths this entry covers. Taken from the calibrations when none are given or the
  /// calibrated ones lie outside, as with teleconverters.
  final double minFocal, maxFocal;

  /// [models] split into words.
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

  /// [written]: focal lengths and aperture given separately in the database, 0 when missing.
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

  /// Whether the lens is called exactly [pattern]: the same words, or only the maker's name more.
  ///
  /// When [pattern] has only numbers, the maker's name may not be extra either.
  bool isNamed(List<String> pattern) {
    final extra = _numbersOnly(pattern) ? const <String>{} : {for (final m in makers) ...lensWords(m)};
    return words.any((w) {
      final left = [...w];
      return pattern.every(left.remove) && left.every(extra.contains);
    });
  }

  /// Whether [focal] is in the range of this lens (±3 %). When unknown, only for a prime lens.
  bool covers(double focal) {
    if (minFocal <= 0) return false;
    if (focal <= 0) return minFocal == maxFocal;
    return minFocal * 0.97 <= focal && focal <= maxFocal * 1.03;
  }
}

/// The loaded database.
@immutable
final class LensfunData {
  final List<LensfunCamera> cameras;
  final List<LensfunLens> lenses;

  /// Mount → other mounts whose lenses fit with an adapter, in lowercase.
  final Map<String, List<String>> compatibleMounts;

  /// Files skipped as unreadable.
  final List<String> skipped;

  const LensfunData({
    required this.cameras,
    required this.lenses,
    required this.compatibleMounts,
    this.skipped = const [],
  });

  List<String> _compatible(LensfunCamera c) => compatibleMounts[c.mount.toLowerCase()] ?? const [];
}

// ---- Names ----

const _number = r'(\d+(?:\.\d+)?)';
const _range = '$_number(?:\\s*-\\s*$_number)?';

/// Aperture first: 1:2.8/24-70, 1:4-5.6 50-200mm.
final _ratioFirst = RegExp('1:$_range(?:\\s+|/)$_range');

/// 24-70mm f/2.8, 35mmF1.4, 70-210mm 1:3.5.
final _withMm = RegExp('$_range\\s*mm\\s*[,/]?\\s*(?:f\\s*/?\\s*|1:|/f)?\\s*$_number?', caseSensitive: false);

/// 20-60/F3.5-5.6. Without an f and with a larger second number the aperture comes first: 2/35.
final _slash = RegExp('$_range\\s*/\\s*(f?)$_range', caseSensitive: false);

/// 24-70 f2.8
final _plain = RegExp('$_range\\s*f/?$_number', caseSensitive: false);
final _aperture = RegExp('(?:f\\s*/?\\s*|1:)$_number', caseSensitive: false);

/// Focal lengths and maximum aperture written in a name.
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

/// Splits a name into sorted words, as Split in Lensfun: numbers (with decimals) and letters form
/// separate words, of punctuation only + and * stay, a trailing .0 and a lone f are dropped.
///
/// In addition mmf counts as mm, because XF18-55mmF2.8-4 joins the two.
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

/// Only numbers: Nikon DSLRs record no more than "24.0-70.0 mm f/2.8".
bool _numbersOnly(List<String> pattern) => pattern.every((w) => w == 'mm' || _startsWithDigit(w));

/// 0 unless every word of [pattern] occurs in [words] at least as often, 100 for the same words.
int _similarity(List<String> pattern, List<String> words) {
  if (pattern.isEmpty) return 0;
  final left = [...words];
  if (!pattern.every(left.remove)) return 0;
  return 200 * pattern.length ~/ (pattern.length + words.length);
}

final _series = RegExp(r'\s*\|\s*(Art|Contemporary|Sports)\b.*$', caseSensitive: false);
final _modelCode = RegExp(r'\s+[A-Z]\d{3}[A-Z]?$');

/// Spellings of a name to try in order.
///
/// The series of a Sigma lens must stay, because Contemporary and Sports are two lenses with the
/// same focal lengths and aperture; the database writes "| Art 017", "Art" or "| A". The model
/// number at the end of a Tamron name (A007) is missing in the database.
List<String> lensSpellings(String name) {
  final m = _series.firstMatch(name);
  if (m != null) {
    final head = name.substring(0, m.start), series = m[1]!;
    return [name, '$head $series', '$head ${series[0]}'];
  }
  final bare = name.replaceFirst(_modelCode, '');
  return [name, if (bare != name) bare];
}

// ---- Lookup ----

String _firstWord(String s) => s.trim().toLowerCase().split(_space).first;
String _squeeze(String s) => s.toLowerCase().replaceAll(_space, '');
final _space = RegExp(r'\s+');

/// The camera of the photo in the database.
///
/// Compares only the first word of the maker, and the model without spaces and case, with or
/// without the maker's name.
LensfunCamera? findLensfunCamera(LensfunData data, String make, String model) {
  final mk = _firstWord(make), n = _squeeze(model);
  final forms = {n, '$mk$n', if (mk.isNotEmpty && n.startsWith(mk)) n.substring(mk.length)};
  for (final c in data.cameras) {
    if (mk.isNotEmpty && !c.makers.any((x) => _firstWord(x) == mk)) continue;
    if (c.models.any((x) => forms.contains(_squeeze(x)))) return c;
  }
  return null;
}

/// The lens of the photo in the database. [names] are tried in order, [focal] is the focal length
/// used, 0 when unknown.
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
      // When a lens with exactly this name exists, it can only be that one. Even without a
      // calibration for this camera, do not replace it by one with a longer name.
      final named = [...lenses.where((l) => l.isNamed(pattern))];
      if (named.isNotEmpty) return _best(data, camera, n, named, exact: true);
      final lens = _best(data, camera, n, lenses, exact: false);
      if (lens != null) return lens;
    }
  }
  return null;
}

/// Ignores the name for cameras with a fixed lens: takes the entry with the shortest name, since
/// longer ones have a converter.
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

/// The one of [lenses] most similar to [name]. [exact]: they have exactly this name.
LensfunLens? _best(
  LensfunData data,
  LensfunCamera camera,
  String name,
  List<LensfunLens> lenses, {
  required bool exact,
}) {
  final pattern = lensWords(name);
  final numbers = lensNumbers(name);
  // A name without both focal length and aperture ("24-70mm") does not identify a lens.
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
  // For a name of only numbers a maker often has two or three generations: use it only when one
  // remains.
  if (!exact && _numbersOnly(pattern) && {for (final f in found) f.lens.models.first}.length > 1) return null;
  return found.first.lens;
}

/// Whether the calibration sensor is not smaller than that of the camera. With a camera sensor more
/// than 4 % larger the corners were never calibrated.
bool _fitsSensor(LensfunCamera camera, LensfunLens lens) => camera.crop >= lens.crop * 0.96;

/// Similarity as MatchScore in Lensfun: crop factor, written focal lengths and maximum aperture,
/// mount and name, but not the maker. 0 means a different lens.
///
/// With an [exact] name the written numbers are not compared, because a few in the database have a
/// wrong aperture.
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

/// Of the entries of one lens, the one that has this calibration ([has]) on the sensor closest to
/// the camera. Entries for small sensors often lack lateral CA or vignetting.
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
