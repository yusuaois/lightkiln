import 'dart:math';

/// Stable id of an object in a document: `<prefix>_<base36>`, unique in the document and never
/// reused.
///
/// New ids are `<prefix>_<milliseconds in base36><4 random base36 digits>`. The v1 migration
/// derives ids from the old data, so the same file always gets the same ids. Prefixes: l = local
/// adjustment, c = mask component, s = stroke, r = retouch layer, h = history snapshot, a = asset
/// (see `MaskAsset`).
extension type const NodeId(String value) {
  static const local = 'l';
  static const component = 'c';
  static const stroke = 's';
  static const retouchLayer = 'r';
  static const snapshot = 'h';
  static const asset = 'a';

  static final _pattern = RegExp(r'^[a-z]_[0-9a-z]+$');
  static final _random = Random();

  /// Creates the id of a new object.
  static NodeId generate(String prefix, {DateTime? now, Random? random}) {
    final ms = (now ?? DateTime.now()).millisecondsSinceEpoch;
    final r = (random ?? _random).nextInt(36 * 36 * 36 * 36);
    return NodeId('${prefix}_${ms.toRadixString(36)}${r.toRadixString(36).padLeft(4, '0')}');
  }

  /// Whether the format is valid. An item with an invalid id in a file becomes a placeholder.
  bool get isValid => _pattern.hasMatch(value);

  /// Prefix letter, or an empty string when the id is invalid.
  String get prefix => isValid ? value.substring(0, 1) : '';
}
