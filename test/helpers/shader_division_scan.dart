// Finds divisions in a .frag whose two operands both come only from uniforms, constants and loop
// indices.
//
// GPUs do not round `a / b` correctly; many compute a·rcp(b), which is off by one float ulp. The
// software rasterizer of host tests is exact, so host tests cannot catch this. A quotient of
// uniforms is constant for the draw: compute it in Dart with `f32Div` (round to float32, then
// divide) and pass it as a uniform, so that every backend gets the same number.
//
// This is a small data-flow analysis, not a GLSL compiler:
// - Every quantity has one of three taints: constant (literals, const, loop indices) < uniform only
//   < per pixel (FlutterFragCoord, texture results and what is derived from them). An expression
//   takes the highest taint of its identifiers.
// - Local variables are told apart by declaration, so equal names in different blocks are different
//   variables. A variable takes the highest taint of all its assignments, in any order. An argument
//   passed to an out or inout parameter becomes per pixel.
// - A parameter takes the highest taint of its arguments over all calls. The return value takes the
//   highest taint of all return expressions, regardless of the call.
// - The left operand of `/` and `/=` is the chain of multiplications and divisions to its left, the
//   right operand is one factor. The division is reported when the highest taint of both is exactly
//   uniform only. Constants alone are folded at compile time and not reported.
//
// Control flow is ignored: a value assigned under a per-pixel condition takes the taint of the
// assigned expression, so there may be false positives, which show up in the test. Unknown
// identifiers count as per pixel.
import 'dart:io';

/// A division that depends only on uniforms.
class UniformDivision {
  final String asset;
  final int line;
  final String code;
  const UniformDivision(this.asset, this.line, this.code);

  @override
  String toString() => '$asset:$line: $code';
}

enum _Taint { constant, uniform, pixel }

_Taint _join(_Taint a, _Taint b) => a.index >= b.index ? a : b;

final _identRe = RegExp(r'^[A-Za-z_]\w*$');

class _Tok {
  final String text;
  final int line;
  final bool isIdent;
  _Tok(this.text, this.line) : isIdent = _identRe.hasMatch(text);

  @override
  String toString() => text;
}

class _Fn {
  final String name;
  final List<String> params;
  final Set<String> outParams;
  final List<_Tok> body;

  /// The variable each identifier in the body refers to (`name#index of its declaration`, `name#p`
  /// for parameters), or null when it is neither a local variable nor a parameter.
  late final List<String?> vars = _resolve();

  /// Variable → taint.
  final Map<String, _Taint> taint = {};
  _Taint returns = _Taint.constant;
  _Fn(this.name, this.params, this.outParams, this.body);

  List<String?> _resolve() {
    final b = body;
    final out = List<String?>.filled(b.length, null);
    final scopes = <Map<String, String>>[
      {for (final p in params) p: '$p#p'},
    ];
    // Number of extra scopes to leave after token k: the scopes of for loops.
    final popAfter = <int, int>{};
    for (var k = 0; k < b.length; k++) {
      final x = b[k].text;
      if (x == '{') scopes.add({});
      if (x == 'for' && k + 1 < b.length && b[k + 1].text == '(') {
        scopes.add({});
        final close = _matching(b, k + 1);
        var end = close + 1;
        if (end < b.length && b[end].text == '{') {
          end = _matching(b, end);
        } else {
          while (end < b.length && b[end].text != ';') {
            end++;
          }
        }
        popAfter[end] = (popAfter[end] ?? 0) + 1;
      }
      if (b[k].isIdent && (k == 0 || b[k - 1].text != '.')) {
        final declared =
            k > 0 && _typeNames.contains(b[k - 1].text) && (k + 1 >= b.length || b[k + 1].text != '(') ||
            _isLaterDeclarator(b, k);
        if (declared && !_typeNames.contains(x) && !_keywords.contains(x)) {
          scopes.last[x] = '$x#$k';
        }
        for (var s = scopes.length - 1; s >= 0; s--) {
          final id = scopes[s][x];
          if (id != null) {
            out[k] = id;
            break;
          }
        }
      }
      if (x == '}' && scopes.length > 1) scopes.removeLast();
      for (var n = popAfter[k] ?? 0; n > 0 && scopes.length > 1; n--) {
        scopes.removeLast();
      }
    }
    return out;
  }

  /// Whether token [k] is a later declarator, such as s in `float h = 0.0, s = 0.0;`. Walks back to
  /// the type name at the start of the statement.
  static bool _isLaterDeclarator(List<_Tok> b, int k) {
    if (k == 0 || b[k - 1].text != ',') return false;
    var depth = 0;
    for (var i = k - 1; i >= 0; i--) {
      final x = b[i].text;
      if (x == ')' || x == ']') depth++;
      if (x == '(' || x == '[') {
        if (depth == 0) return false;
        depth--;
      }
      if (depth > 0) continue;
      if (x == ';' || x == '{' || x == '}') {
        return i + 2 < b.length && _typeNames.contains(b[i + 1].text) && b[i + 2].isIdent;
      }
    }
    return b.length > 1 && _typeNames.contains(b[0].text) && b[1].isIdent;
  }
}

const _typeNames = {
  'void', 'bool', 'int', 'float', 'vec2', 'vec3', 'vec4', 'ivec2', 'ivec3', 'ivec4', 'bvec2', 'bvec3', 'bvec4', //
  'mat2', 'mat3', 'mat4', 'sampler2D',
};
const _keywords = {
  'if', 'else', 'for', 'while', 'do', 'return', 'break', 'continue', 'discard', 'const', 'in', 'out', 'inout', //
  'uniform', 'precision', 'highp', 'mediump', 'lowp', 'true', 'false', 'struct',
};

/// Sources of per-pixel values.
const _pixelSources = {'FlutterFragCoord', 'gl_FragCoord', 'texture'};

final _tokenRe = RegExp(
  r'[A-Za-z_]\w*|\d+\.?\d*(?:[eE][+-]?\d+)?|\.\d+(?:[eE][+-]?\d+)?|[+\-*/]=|&&|\|\||[<>=!]=|\+\+|--|\S',
);

List<_Tok> _tokenize(String src) {
  final out = <_Tok>[];
  final lines = src.split('\n');
  var inBlock = false;
  for (var i = 0; i < lines.length; i++) {
    var line = lines[i];
    if (inBlock) {
      final end = line.indexOf('*/');
      if (end < 0) continue;
      line = line.substring(end + 2);
      inBlock = false;
    }
    final start = line.indexOf('/*');
    if (start >= 0 && !line.contains('*/', start)) {
      line = line.substring(0, start);
      inBlock = true;
    }
    final c = line.indexOf('//');
    if (c >= 0) line = line.substring(0, c);
    if (line.trimLeft().startsWith('#')) continue;
    for (final m in _tokenRe.allMatches(line)) {
      out.add(_Tok(m.group(0)!, i + 1));
    }
  }
  return out;
}

int _matching(List<_Tok> t, int open) {
  final o = t[open].text;
  final c = o == '(' ? ')' : (o == '[' ? ']' : '}');
  var depth = 0;
  for (var i = open; i < t.length; i++) {
    if (t[i].text == o) depth++;
    if (t[i].text == c && --depth == 0) return i;
  }
  return t.length - 1;
}

int _matchingBack(List<_Tok> t, int close) {
  final c = t[close].text;
  final o = c == ')' ? '(' : '[';
  var depth = 0;
  for (var i = close; i >= 0; i--) {
    if (t[i].text == c) depth++;
    if (t[i].text == o && --depth == 0) return i;
  }
  return 0;
}

/// End of a statement, argument or part of a for header: a `;` or `,` at depth 0, or an unmatched
/// closing bracket.
int _exprEnd(List<_Tok> b, int from) {
  var depth = 0;
  for (var k = from; k < b.length; k++) {
    final x = b[k].text;
    if (x == '(' || x == '[') depth++;
    if (x == ')' || x == ']') {
      if (depth == 0) return k;
      depth--;
    }
    if (depth == 0 && (x == ';' || x == ',')) return k;
  }
  return b.length;
}

/// Returns the divisions in [src], the full text of a .frag, that depend only on uniforms.
List<UniformDivision> scanUniformDivisions(String asset, String src) {
  final t = _tokenize(src);
  final uniforms = <String>{};
  final consts = <String>{};
  final fns = <String, _Fn>{};

  // Top level: uniforms, consts, functions.
  var i = 0;
  while (i < t.length) {
    final s = t[i].text;
    if ((s == 'uniform' || s == 'const') && i + 2 < t.length) {
      // uniform / const <type> <name> … ;
      (s == 'uniform' ? uniforms : consts).add(t[i + 2].text);
      while (i < t.length && t[i].text != ';') {
        i++;
      }
      i++;
    } else if (_typeNames.contains(s) && i + 2 < t.length && t[i + 1].isIdent && t[i + 2].text == '(') {
      final close = _matching(t, i + 2);
      if (close + 1 < t.length && t[close + 1].text == '{') {
        final params = <String>[];
        final outs = <String>{};
        var isOut = false;
        for (var k = i + 3; k < close; k++) {
          final x = t[k].text;
          if (x == 'out' || x == 'inout') isOut = true;
          if (t[k].isIdent && (t[k + 1].text == ',' || k + 1 == close)) {
            params.add(x);
            if (isOut) outs.add(x);
            isOut = false;
          }
        }
        final end = _matching(t, close + 1);
        fns[t[i + 1].text] = _Fn(t[i + 1].text, params, outs, t.sublist(close + 2, end));
        i = end + 1;
      } else {
        i++;
      }
    } else {
      i++;
    }
  }

  _Taint identTaint(_Fn f, int k) {
    final b = f.body;
    final x = b[k].text;
    if (k > 0 && b[k - 1].text == '.') return _Taint.constant; // Component or field.
    if (_pixelSources.contains(x)) return _Taint.pixel;
    final v = f.vars[k];
    if (v != null) return f.taint[v] ?? _Taint.constant;
    if (k + 1 < b.length && b[k + 1].text == '(') return fns[x]?.returns ?? _Taint.constant; // Built-in functions and constructors: only their arguments matter.
    if (uniforms.contains(x)) return _Taint.uniform;
    if (consts.contains(x) || _keywords.contains(x) || _typeNames.contains(x)) return _Taint.constant;
    return _Taint.pixel; // Unknown: treat as per pixel.
  }

  _Taint rangeTaint(_Fn f, int from, int to) {
    var r = _Taint.constant;
    for (var k = from; k < to && k < f.body.length; k++) {
      if (f.body[k].isIdent) r = _join(r, identTaint(f, k));
    }
    return r;
  }

  var changed = true;
  void raise(_Fn f, String v, _Taint to) {
    final old = f.taint[v] ?? _Taint.constant;
    if (_join(old, to) != old) {
      f.taint[v] = _join(old, to);
      changed = true;
    }
  }

  for (final f in fns.values) {
    for (final p in f.outParams) {
      f.taint['$p#p'] = _Taint.pixel;
    }
  }

  // Fixed point over local variables, parameters and return values. Taints only rise and there are
  // three of them, so this terminates.
  const assignOps = {'=', '+=', '-=', '*=', '/='};
  while (changed) {
    changed = false;
    for (final f in fns.values) {
      final b = f.body;
      for (var k = 0; k < b.length; k++) {
        final x = b[k].text;
        if (assignOps.contains(x) && k > 0) {
          // Assignment target: a, a.xy, a[i].
          var l = k - 1;
          while (l > 0 && (b[l].text == ']' || b[l - 1].text == '.')) {
            l = b[l].text == ']' ? _matchingBack(b, l) - 1 : l - 2;
          }
          final v = l >= 0 ? f.vars[l] : null;
          if (v != null) raise(f, v, rangeTaint(f, k + 1, _exprEnd(b, k + 1)));
        } else if (x == 'return') {
          final v = rangeTaint(f, k + 1, _exprEnd(b, k + 1));
          if (_join(f.returns, v) != f.returns) {
            f.returns = _join(f.returns, v);
            changed = true;
          }
        } else if (b[k].isIdent && fns.containsKey(x) && k + 1 < b.length && b[k + 1].text == '(') {
          // Call: arguments flow into the callee's parameters, and variables passed to out
          // parameters become per pixel.
          final g = fns[x]!;
          final close = _matching(b, k + 1);
          var a = k + 2;
          for (var idx = 0; a < close && idx < g.params.length; idx++) {
            final end = _exprEnd(b, a);
            final p = g.params[idx];
            if (g.outParams.contains(p)) {
              for (var q = a; q < end; q++) {
                if (f.vars[q] case final v?) raise(f, v, _Taint.pixel);
              }
            } else {
              raise(g, '$p#p', rangeTaint(f, a, end));
            }
            a = end + 1;
          }
        }
      }
    }
  }

  // Divisions.
  const stopLeft = {
    '+', '-', ',', ';', '=', '+=', '-=', '*=', '/=', '(', '[', '{', '}', '?', ':', '<', '>', '<=', '>=', '==', '!=', //
    '&&', '||', 'return', '!',
  };
  final found = <UniformDivision>[];
  final lines = src.split('\n');
  for (final f in fns.values) {
    final b = f.body;
    for (var k = 0; k < b.length; k++) {
      final x = b[k].text;
      if (x != '/' && x != '/=') continue;
      // Right operand: for `/` one factor with an optional sign and its postfixes, for `/=` the
      // whole right-hand side.
      var r = k + 1;
      while (r < b.length && (b[r].text == '-' || b[r].text == '+')) {
        r++;
      }
      var rEnd = r + 1;
      if (x == '/=') {
        rEnd = _exprEnd(b, r);
      } else {
        if (r < b.length && b[r].text == '(') rEnd = _matching(b, r) + 1;
        while (rEnd < b.length && (b[rEnd].text == '(' || b[rEnd].text == '[' || b[rEnd].text == '.')) {
          rEnd = b[rEnd].text == '.' ? rEnd + 2 : _matching(b, rEnd) + 1;
        }
      }
      // Left operand: the chain of multiplications and divisions to the left (for `/=`, the
      // assigned variable).
      var l = k - 1;
      while (l >= 0) {
        final y = b[l].text;
        if (y == ')' || y == ']') {
          l = _matchingBack(b, l) - 1;
          continue;
        }
        if (stopLeft.contains(y)) break;
        l--;
      }
      if (_join(rangeTaint(f, l + 1, k), rangeTaint(f, r, rEnd)) == _Taint.uniform) {
        found.add(UniformDivision(asset, b[k].line, lines[b[k].line - 1].trim()));
      }
    }
  }
  found.sort((a, b) => a.line.compareTo(b.line));
  return found;
}

/// Same for the file [asset].
List<UniformDivision> scanUniformDivisionsIn(String asset) =>
    scanUniformDivisions(asset, File(asset).readAsStringSync().replaceAll('\r\n', '\n'));
