// 扫描 .frag 里「两个操作数都只来自 uniform（和常量、循环下标）」的除法（architecture test 用）。
//
// 为什么要扫：GPU 上的 `a / b` 不是精确舍入的除法（手机的 Adreno、开发机的 Windows GPU 上都像 a·rcp(b)，差一个
// float 的末位），主机测试的软件光栅化器是精确的，所以主机上测不到。只依赖 uniform 的商是这次绘制的常数：在 Dart 里
// 算（先舍入成 float32 再除，`f32Div`）当 uniform 传进去，各个后端拿到的就是同一个数（阶段 6 审查的收尾，第 13 项：
// geometry_warp.frag 的 `texels / size` 差一个末位，没编辑过的照片在约 15% 的层宽上不再逐位等于源图）。
//
// 做法是一个很小的数据流分析，不是 GLSL 的编译器：
//   - 每个量分三档：常量（字面量、const、循环下标）< 只依赖 uniform < 逐像素（FlutterFragCoord、texture 的结果，以及
//     由它们算出来的量）；一个表达式取它用到的标识符里最高的一档；
//   - 局部变量按声明分（不同的块里同名的是不同的变量），取它所有赋值的最高一档（不分先后）；传给 out / inout 参数的
//     算逐像素；
//   - 函数的参数取所有调用处实参的最高一档，函数的返回值取它所有 return 表达式的最高一档（不分调用处）；
//   - 除法（`/`、`/=`）的左操作数是它左边连乘 / 连除的那一串，右操作数是右边的一个因子。两边的最高一档正好是
//     「只依赖 uniform」的就报出来；全是常量的不报（编译期就算掉了）。
// 不管控制流：在逐像素的条件下才赋的值仍按赋的那个表达式分档，所以只会多报（把逐像素的量当成只依赖 uniform），
// 多报的在测试里看得到；不认识的标识符当逐像素。
import 'dart:io';

/// 一处只依赖 uniform 的除法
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

  /// body 里每个标识符指的变量（`名字#声明处的下标`，参数是 `名字#p`）；不是局部变量 / 参数的为 null
  late final List<String?> vars = _resolve();

  /// 变量 → 档
  final Map<String, _Taint> taint = {};
  _Taint returns = _Taint.constant;
  _Fn(this.name, this.params, this.outParams, this.body);

  List<String?> _resolve() {
    final b = body;
    final out = List<String?>.filled(b.length, null);
    final scopes = <Map<String, String>>[
      {for (final p in params) p: '$p#p'},
    ];
    // 在下标 k 处（处理完这个记号之后）要多退几层作用域：for 的作用域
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

  /// `float h = 0.0, s = 0.0;` 里的 s：往回找到这条语句开头的类型名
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

/// 逐像素的来源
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

/// 语句（或实参、for 头里的一段）的结尾：深度 0 的 `;` / `,`，或者括号提前合上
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

/// [src]（一个 .frag 的全文）里只依赖 uniform 的除法
List<UniformDivision> scanUniformDivisions(String asset, String src) {
  final t = _tokenize(src);
  final uniforms = <String>{};
  final consts = <String>{};
  final fns = <String, _Fn>{};

  // 顶层：uniform、const、函数
  var i = 0;
  while (i < t.length) {
    final s = t[i].text;
    if ((s == 'uniform' || s == 'const') && i + 2 < t.length) {
      // uniform / const <类型> <名字> … ;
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
    if (k > 0 && b[k - 1].text == '.') return _Taint.constant; // 分量 / 字段
    if (_pixelSources.contains(x)) return _Taint.pixel;
    final v = f.vars[k];
    if (v != null) return f.taint[v] ?? _Taint.constant;
    if (k + 1 < b.length && b[k + 1].text == '(') return fns[x]?.returns ?? _Taint.constant; // 内建函数、构造：看实参
    if (uniforms.contains(x)) return _Taint.uniform;
    if (consts.contains(x) || _keywords.contains(x) || _typeNames.contains(x)) return _Taint.constant;
    return _Taint.pixel; // 不认识的：当逐像素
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

  // 不动点：局部变量、参数、返回值（只升不降，三档，必然停）
  const assignOps = {'=', '+=', '-=', '*=', '/='};
  while (changed) {
    changed = false;
    for (final f in fns.values) {
      final b = f.body;
      for (var k = 0; k < b.length; k++) {
        final x = b[k].text;
        if (assignOps.contains(x) && k > 0) {
          // 赋值的目标：a、a.xy、a[i]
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
          // 调用：实参 → 被调函数的参数；传给 out 参数的变量算逐像素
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

  // 除法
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
      // 右操作数：`/` 是一个因子（可带一元正负号）及其后缀；`/=` 是整个右边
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
      // 左操作数：左边连乘 / 连除的一串（`/=` 时就是被赋值的变量）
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

/// 文件 [asset] 里的
List<UniformDivision> scanUniformDivisionsIn(String asset) =>
    scanUniformDivisions(asset, File(asset).readAsStringSync().replaceAll('\r\n', '\n'));
