import '../document/raw_json.dart';
import '../geometry/vec.dart';

/// Reads a JSON object and remembers which keys were read. The rest become the extras of that
/// level.
///
/// Throws [FormatException] for missing fields, wrong types and numbers that are not finite; the
/// caller then keeps the item verbatim as an `Unknown*` placeholder. Read value-type children with
/// [child]: their unknown keys go to `nested` of these extras.
final class JsonReader {
  final Map<String, Object?> json;
  final String _path;
  final _used = <String>{};
  final _children = <String, JsonReader>{};

  JsonReader._(this.json, this._path);

  factory JsonReader(Object? value, [String path = '']) {
    if (value is! Map) {
      throw FormatException('$path should be an object: ${value.runtimeType}');
    }
    return JsonReader._(value.cast<String, Object?>(), path);
  }

  String _p(String key) => _path.isEmpty ? key : '$_path.$key';

  bool has(String key) => json.containsKey(key);

  /// Returns the value as it is and marks it as read.
  Object? raw(String key) {
    _used.add(key);
    return json[key];
  }

  Object? _req(String key) {
    _used.add(key);
    if (!json.containsKey(key)) throw FormatException('missing field ${_p(key)}');
    return json[key];
  }

  static double _toDouble(Object? v, String path) {
    if (v is! num) throw FormatException('$path should be a number: $v');
    final d = v.toDouble();
    if (!d.isFinite) throw FormatException('$path is not a finite number: $v');
    return d;
  }

  static int _toInt(Object? v, String path) {
    if (v is int) return v;
    if (v is double && v.isFinite && v == v.roundToDouble()) return v.toInt();
    throw FormatException('$path should be an integer: $v');
  }

  double dbl(String key) => _toDouble(_req(key), _p(key));

  double dblOr(String key, double fallback) {
    _used.add(key);
    return has(key) ? _toDouble(json[key], _p(key)) : fallback;
  }

  int integer(String key) => _toInt(_req(key), _p(key));

  int intOr(String key, int fallback) {
    _used.add(key);
    return has(key) ? _toInt(json[key], _p(key)) : fallback;
  }

  bool boolean(String key) {
    final v = _req(key);
    if (v is! bool) throw FormatException('${_p(key)} should be a boolean: $v');
    return v;
  }

  bool boolOr(String key, bool fallback) => has(key) ? boolean(key) : fallback;

  String str(String key) {
    final v = _req(key);
    if (v is! String) throw FormatException('${_p(key)} should be a string: $v');
    return v;
  }

  String strOr(String key, String fallback) => has(key) ? str(key) : fallback;

  String? strOrNull(String key) {
    if (!has(key)) return null;
    final v = raw(key);
    if (v == null) return null;
    if (v is! String) throw FormatException('${_p(key)} should be a string: $v');
    return v;
  }

  /// Looks up an enum value by name. Throws [FormatException] for unknown names (added by a newer
  /// version).
  T enumOf<T extends Enum>(String key, List<T> values) {
    final name = str(key);
    for (final v in values) {
      if (v.name == name) return v;
    }
    throw FormatException('${_p(key)} has an unknown value: $name');
  }

  T enumOr<T extends Enum>(String key, List<T> values, T fallback) =>
      has(key) ? enumOf(key, values) : fallback;

  /// `[x, y]`
  Vec2 vec2(String key) => vec2Of(_req(key), _p(key));

  static Vec2 vec2Of(Object? v, String path) {
    if (v is! List || v.length != 2) throw FormatException('$path should be [x, y]: $v');
    return Vec2(_toDouble(v[0], '$path[0]'), _toDouble(v[1], '$path[1]'));
  }

  List<Object?> list(String key) {
    final v = _req(key);
    if (v is! List) throw FormatException('${_p(key)} should be a list: ${v.runtimeType}');
    return v;
  }

  List<double> doubles(String key, {int? length}) {
    final l = list(key);
    if (length != null && l.length != length) {
      throw FormatException('${_p(key)} should have $length items: ${l.length}');
    }
    return [for (var i = 0; i < l.length; i++) _toDouble(l[i], '${_p(key)}[$i]')];
  }

  /// Reads a value-type child. Its unknown keys go to `nested[key]` of these extras.
  JsonReader child(String key) {
    final r = JsonReader(_req(key), _p(key));
    _children[key] = r;
    return r;
  }

  JsonReader? childOrNull(String key) {
    _used.add(key);
    return json[key] != null ? child(key) : null;
  }

  /// Keys of this level, value-type children included, that were not read.
  JsonExtras extras() => JsonExtras(
    {
      for (final e in json.entries)
        if (!_used.contains(e.key)) e.key: e.value,
    },
    {for (final e in _children.entries) e.key: e.value.extras()},
  );
}

/// Puts the keys of [extras] back after the known ones, in their original order.
///
/// The caller handles `nested` when it encodes the child, with [JsonExtras.nestedOf].
Map<String, Object?> withExtras(Map<String, Object?> known, JsonExtras extras) {
  if (extras.keys.isEmpty) return known;
  for (final e in extras.keys.entries) {
    if (!known.containsKey(e.key)) known[e.key] = e.value;
  }
  return known;
}

List<double> vec2Json(Vec2 v) => [v.x, v.y];
