import '../document/raw_json.dart';
import '../geometry/vec.dart';

/// 读一个 JSON 对象（编解码器用）：取过的键记下来，没取的就是这一层的 extras（T3 规则 1）。
///
/// 必需字段缺失、类型不对、数不是有限值时抛 [FormatException]，由外层把这一项变成 `Unknown*`
/// 占位、原样保留。值类型的子对象用 [child] 读，它们读不懂的键记进本层 extras 的 `nested`
final class JsonReader {
  final Map<String, Object?> json;
  final String _path;
  final _used = <String>{};
  final _children = <String, JsonReader>{};

  JsonReader._(this.json, this._path);

  factory JsonReader(Object? value, [String path = '']) {
    if (value is! Map) {
      throw FormatException('$path 应为对象：${value.runtimeType}');
    }
    return JsonReader._(value.cast<String, Object?>(), path);
  }

  String _p(String key) => _path.isEmpty ? key : '$_path.$key';

  bool has(String key) => json.containsKey(key);

  /// 原样取值（标记为已读）
  Object? raw(String key) {
    _used.add(key);
    return json[key];
  }

  Object? _req(String key) {
    _used.add(key);
    if (!json.containsKey(key)) throw FormatException('缺少字段 ${_p(key)}');
    return json[key];
  }

  static double _toDouble(Object? v, String path) {
    if (v is! num) throw FormatException('$path 应为数：$v');
    final d = v.toDouble();
    if (!d.isFinite) throw FormatException('$path 不是有限数：$v');
    return d;
  }

  static int _toInt(Object? v, String path) {
    if (v is int) return v;
    if (v is double && v.isFinite && v == v.roundToDouble()) return v.toInt();
    throw FormatException('$path 应为整数：$v');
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
    if (v is! bool) throw FormatException('${_p(key)} 应为布尔值：$v');
    return v;
  }

  bool boolOr(String key, bool fallback) => has(key) ? boolean(key) : fallback;

  String str(String key) {
    final v = _req(key);
    if (v is! String) throw FormatException('${_p(key)} 应为字符串：$v');
    return v;
  }

  String strOr(String key, String fallback) => has(key) ? str(key) : fallback;

  String? strOrNull(String key) {
    if (!has(key)) return null;
    final v = raw(key);
    if (v == null) return null;
    if (v is! String) throw FormatException('${_p(key)} 应为字符串：$v');
    return v;
  }

  /// 按名字取枚举值；不认识的名字抛 [FormatException]（较新版本加的值）
  T enumOf<T extends Enum>(String key, List<T> values) {
    final name = str(key);
    for (final v in values) {
      if (v.name == name) return v;
    }
    throw FormatException('${_p(key)} 是未知的值：$name');
  }

  T enumOr<T extends Enum>(String key, List<T> values, T fallback) =>
      has(key) ? enumOf(key, values) : fallback;

  /// `[x, y]`
  Vec2 vec2(String key) => vec2Of(_req(key), _p(key));

  static Vec2 vec2Of(Object? v, String path) {
    if (v is! List || v.length != 2) throw FormatException('$path 应为 [x, y]：$v');
    return Vec2(_toDouble(v[0], '$path[0]'), _toDouble(v[1], '$path[1]'));
  }

  List<Object?> list(String key) {
    final v = _req(key);
    if (v is! List) throw FormatException('${_p(key)} 应为列表：${v.runtimeType}');
    return v;
  }

  List<double> doubles(String key, {int? length}) {
    final l = list(key);
    if (length != null && l.length != length) {
      throw FormatException('${_p(key)} 应有 $length 项：${l.length}');
    }
    return [for (var i = 0; i < l.length; i++) _toDouble(l[i], '${_p(key)}[$i]')];
  }

  /// 值类型的子对象：它读不懂的键记进本层 extras 的 `nested[key]`
  JsonReader child(String key) {
    final r = JsonReader(_req(key), _p(key));
    _children[key] = r;
    return r;
  }

  JsonReader? childOrNull(String key) {
    _used.add(key);
    return json[key] != null ? child(key) : null;
  }

  /// 本层（含值类型子对象）没读过的键
  JsonExtras extras() => JsonExtras(
    {
      for (final e in json.entries)
        if (!_used.contains(e.key)) e.key: e.value,
    },
    {for (final e in _children.entries) e.key: e.value.extras()},
  );
}

/// 编码时把 [extras] 里的键放回（已知键之后，按原顺序）。[extras] 的 `nested` 由调用方在
/// 编码对应的子对象时用 [JsonExtras.nestedOf] 取
Map<String, Object?> withExtras(Map<String, Object?> known, JsonExtras extras) {
  if (extras.keys.isEmpty) return known;
  for (final e in extras.keys.entries) {
    if (!known.containsKey(e.key)) known[e.key] = e.value;
  }
  return known;
}

List<double> vec2Json(Vec2 v) => [v.x, v.y];
